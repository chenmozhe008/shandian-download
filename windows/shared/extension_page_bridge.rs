use serde_json::Value;
use std::{
    io::{BufRead, BufReader, Read, Write},
    net::{TcpListener, TcpStream},
    time::{Duration, Instant},
};
use windows::Win32::System::Com::CoCreateGuid;

pub(crate) const EXTENSION_ORIGIN: &str = "chrome-extension://pggchniffhkcgigajlapkboikmgdipel";
const INSTALLER_BRIDGE: &str = "127.0.0.1:16748";

pub(crate) fn extension_id() -> &'static str {
    EXTENSION_ORIGIN.trim_start_matches("chrome-extension://")
}

// Both Windows entry points use the URL already recognized by the released extension.
// The launcher only opens a normal loopback page. A browser process or claim alone
// is not proof that the extension has opened the privileged management tab.
pub(crate) fn open(launch: impl FnOnce(&str) -> Result<(), String>) -> Result<bool, String> {
    let Ok(listener) = TcpListener::bind(INSTALLER_BRIDGE) else {
        return Ok(false);
    };
    listener.set_nonblocking(true).map_err(|e| e.to_string())?;
    let nonce = unsafe { CoCreateGuid() }.map_err(|e| e.to_string())?;
    let nonce = format!("{:032x}", nonce.to_u128());
    let page = format!("http://{INSTALLER_BRIDGE}/installer-extensions#nonce={nonce}");
    launch(&page)?;
    wait_for_confirmation(&listener, &nonce, Duration::from_secs(6), Duration::from_secs(4))
}

fn wait_for_confirmation(listener: &TcpListener, nonce: &str, claim_timeout: Duration, result_timeout: Duration) -> Result<bool, String> {
    let mut deadline = Instant::now() + claim_timeout;
    let mut challenge_claimed = false;
    while Instant::now() < deadline {
        match listener.accept() {
            Ok((stream, _)) => {
                let waiting_for_claim = !challenge_claimed;
                if let Ok(Some(opened)) = serve(stream, nonce, &mut challenge_claimed) {
                    return Ok(opened);
                }
                if waiting_for_claim && challenge_claimed {
                    // A cold browser may claim late. Give the page time to commit
                    // before copying a fallback address.
                    deadline = Instant::now() + result_timeout;
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                std::thread::sleep(Duration::from_millis(30));
            }
            Err(e) => return Err(e.to_string()),
        }
    }
    Ok(false)
}

fn serve(mut stream: TcpStream, nonce: &str, challenge_claimed: &mut bool) -> std::io::Result<Option<bool>> {
    // Windows accepted sockets can inherit the nonblocking listener mode.
    // Wait briefly for the request bytes rather than treating WouldBlock as a failed handoff.
    stream.set_nonblocking(false)?;
    stream.set_read_timeout(Some(Duration::from_millis(500)))?;
    stream.set_write_timeout(Some(Duration::from_millis(500)))?;
    let mut request = BufReader::new((&stream).take(8192));
    let mut line = String::new();
    request.read_line(&mut line)?;
    let landing = line.starts_with("GET /installer-extensions HTTP/");
    let post = line.starts_with("POST /installer-extensions/claim HTTP/");
    let result = line.starts_with("POST /installer-extensions/result HTTP/");
    let options = line.starts_with("OPTIONS /installer-extensions/claim HTTP/")
        || line.starts_with("OPTIONS /installer-extensions/result HTTP/");
    let mut allowed = false;
    let mut length = 0;
    loop {
        line.clear();
        if request.read_line(&mut line)? == 0 || line.trim().is_empty() {
            break;
        }
        if let Some((key, value)) = line.split_once(':') {
            if key.eq_ignore_ascii_case("origin") {
                allowed = value.trim() == EXTENSION_ORIGIN;
            } else if key.eq_ignore_ascii_case("content-length") {
                length = value.trim().parse::<usize>().unwrap_or(0);
            }
        }
    }
    let data = if (post || result) && allowed && (1..=1024).contains(&length) {
        let mut bytes = vec![0; length];
        request.read_exact(&mut bytes)?;
        serde_json::from_slice::<Value>(&bytes).ok().filter(|v| v["token"].as_str() == Some(nonce))
    } else { None };
    let claimed = post && data.is_some() && !*challenge_claimed;
    let outcome = if result && *challenge_claimed {
        data.and_then(|v| v["opened"].as_bool())
    } else { None };
    if claimed { *challenge_claimed = true; }
    let (kind, body): (&str, &[u8]) = if landing {
        ("text/html; charset=utf-8", include_bytes!("extension_page.html"))
    } else if claimed || outcome.is_some() {
        ("application/json", br#"{"ok":true}"#)
    } else {
        ("application/json", br#"{"ok":false}"#)
    };
    let code = if landing || ((post || result || options) && allowed) { "200 OK" } else { "404 Not Found" };
    write!(stream, "HTTP/1.1 {code}\r\nContent-Type: {kind}\r\nContent-Length: {}\r\nConnection: close\r\n", body.len())?;
    if allowed {
        write!(stream, "Access-Control-Allow-Origin: {EXTENSION_ORIGIN}\r\nAccess-Control-Allow-Headers: Content-Type\r\nAccess-Control-Allow-Methods: POST, OPTIONS\r\nAccess-Control-Allow-Private-Network: true\r\n")?;
    }
    stream.write_all(b"\r\n")?;
    stream.write_all(body)?;
    Ok(outcome)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extension_bridge_distinguishes_claim_from_opened_and_requires_own_extension() {
        fn post(path: &str, body: &str, origin: &str, claimed: &mut bool) -> (Option<bool>, String) {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let mut browser = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
            let (stream, _) = listener.accept().unwrap();
            write!(browser, "POST {path} HTTP/1.1\r\nOrigin: {origin}\r\nContent-Length: {}\r\n\r\n{body}", body.len()).unwrap();
            let opened = serve(stream, "secret", claimed).unwrap();
            let mut response = String::new();
            browser.read_to_string(&mut response).unwrap();
            (opened, response)
        }
        let claim = r#"{"token":"secret"}"#;
        let success = r#"{"token":"secret","opened":true}"#;
        let failure = r#"{"token":"secret","opened":false}"#;
        let mut claimed = false;
        for result in [success, failure] {
            assert_eq!(post("/installer-extensions/result", result, EXTENSION_ORIGIN, &mut claimed).0, None);
        }
        assert_eq!(post("/installer-extensions/claim", claim, "http://127.0.0.1:16748", &mut claimed).0, None);
        assert!(!claimed);
        let (outcome, response) = post("/installer-extensions/claim", claim, EXTENSION_ORIGIN, &mut claimed);
        assert!(outcome.is_none() && claimed && response.contains(r#"{"ok":true}"#));
        assert!(post("/installer-extensions/claim", claim, EXTENSION_ORIGIN, &mut claimed).1.contains(r#"{"ok":false}"#));
        let wrong = r#"{"token":"another-request","opened":true}"#;
        assert_eq!(post("/installer-extensions/result", wrong, EXTENSION_ORIGIN, &mut claimed).0, None);
        for (result, expected) in [(success, true), (failure, false)] {
            let (outcome, response) = post("/installer-extensions/result", result, EXTENSION_ORIGIN, &mut claimed);
            assert_eq!(outcome, Some(expected));
            assert!(response.contains(r#"{"ok":true}"#));
        }
    }

    #[test]
    fn open_only_succeeds_after_explicit_confirmation() {
        fn attempt(result: Option<bool>) -> bool {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            listener.set_nonblocking(true).unwrap();
            let addr = listener.local_addr().unwrap();
            let launch = std::thread::spawn(move || {
                let send = |action: &str, body: &str| {
                    let mut browser = TcpStream::connect(addr).unwrap();
                    write!(browser, "POST /installer-extensions/{action} HTTP/1.1\r\nOrigin: {EXTENSION_ORIGIN}\r\nContent-Length: {}\r\n\r\n{body}", body.len()).unwrap();
                    let mut response = String::new();
                    browser.read_to_string(&mut response).unwrap();
                    assert!(response.contains(r#"{"ok":true}"#));
                };
                send("claim", r#"{"token":"test-request"}"#);
                if let Some(opened) = result {
                    send("result", &format!(r#"{{"token":"test-request","opened":{opened}}}"#));
                }
            });
            let confirmed = wait_for_confirmation(&listener, "test-request", Duration::from_secs(2), Duration::from_millis(500)).unwrap();
            launch.join().unwrap();
            confirmed
        }
        assert!(!attempt(None)); // Successful launch and claim; no navigation readback.
        assert!(!attempt(Some(false)));
        assert!(attempt(Some(true)));
    }

    #[test]
    fn accepts_extension_request_when_browser_bytes_arrive_after_connection() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let addr = listener.local_addr().unwrap();
        let nonce = "00000000000000000000000000000001";
        let mut browser = TcpStream::connect(addr).unwrap();
        let (stream, _) = listener.accept().unwrap();
        let server = std::thread::spawn(move || {
            let mut claimed = false;
            (serve(stream, nonce, &mut claimed).unwrap(), claimed)
        });
        std::thread::sleep(Duration::from_millis(50));
        let body = format!(r#"{{"token":"{nonce}"}}"#);
        write!(browser, "POST /installer-extensions/claim HTTP/1.1\r\nOrigin: {EXTENSION_ORIGIN}\r\nContent-Length: {}\r\n\r\n{body}", body.len()).unwrap();
        let mut response = String::new();
        browser.read_to_string(&mut response).unwrap();
        assert!(response.contains(r#"{"ok":true}"#));
        assert_eq!(server.join().unwrap(), (None, true));
    }
}
