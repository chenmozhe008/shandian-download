use serde_json::{json, Value};
use std::time::Duration;
use tauri::{AppHandle, Manager};
use url::Url;

const HOME: &str = "https://yuanbao.tencent.com/";
const API: &str = "https://yuanbao.tencent.com/api/weixin/get_parse_result";
const LOGIN: &str = "yuanbao-login";

pub(super) enum Resolve {
    Ready { playable: String, title: String },
    SignIn,
    Failed,
}

fn reply(status: u16, body: Value) -> Resolve {
    if matches!(status, 301 | 302 | 303 | 307 | 308 | 401 | 403)
        || ["code", "ret"].iter().any(|k| body[*k] == 401 || body[*k] == "401")
    {
        return Resolve::SignIn;
    }
    if !(200..300).contains(&status) {
        return Resolve::Failed;
    }
    let payload = &body["data"];
    let Some(playable) = payload["playable_url"].as_str().map(str::trim)
        .filter(|v| v.len() <= 16384 && super::is_playable(v))
    else {
        return Resolve::Failed;
    };
    let title = ["title", "desc", "description", "feed_desc", "nickname"].into_iter()
        .filter_map(|k| payload[k].as_str()).find(|t| !t.trim().is_empty()).unwrap_or_default();
    Resolve::Ready { playable: playable.into(), title: title.chars().take(100).collect() }
}

fn client() -> Result<reqwest::Client, String> {
    reqwest::Client::builder()
        .no_proxy()
        .connect_timeout(Duration::from_secs(4)).timeout(Duration::from_secs(9))
        .redirect(reqwest::redirect::Policy::none())
        .user_agent("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
        .build().map_err(|_| "无法连接腾讯元宝".into())
}

fn cookie_pair(name: &str, value: &str) -> Option<String> {
    (!name.is_empty() && !value.is_empty() && name.bytes().all(|n| n.is_ascii_alphanumeric() || b"_.-".contains(&n))
        && !value.bytes().any(|n| n < 32 || n == 127 || n == b';'))
        .then(|| format!("{name}={value}"))
}

async fn parse(client: &reqwest::Client, share: &str, cookies: &str) -> Resolve {
    let Ok(res) = client.post(API).header("Origin", "https://yuanbao.tencent.com")
        .header("Referer", HOME).header("Cookie", cookies)
        .json(&json!({"type":"video_channel_url","url":share,"scene":1})).send().await
    else { return Resolve::Failed };
    let status = res.status().as_u16();
    reply(status, res.json().await.unwrap_or_default())
}

fn webview(app: &AppHandle, folder: &std::path::Path, visible: bool) -> Result<tauri::WebviewWindow, String> {
    if let Some(window) = app.get_webview_window(LOGIN) {
        if visible { let _ = window.show(); let _ = window.set_focus(); }
        return Ok(window);
    }
    let handle = app.clone();
    tauri::WebviewWindowBuilder::new(app, LOGIN, tauri::WebviewUrl::External(Url::parse(HOME).unwrap()))
        .title("登录腾讯元宝 · 解析视频号").inner_size(920.0, 680.0).center().visible(visible).focused(visible)
        .data_directory(folder.to_path_buf())
        .on_new_window(move |_, _| {
            use tauri::webview::NewWindowResponse;
            if handle.get_webview_window(LOGIN).is_some_and(|window| window.is_visible().unwrap_or(false)) {
                NewWindowResponse::Allow
            } else {
                NewWindowResponse::Deny
            }
        })
        .on_navigation(|u| {
            let host = u.host_str().unwrap_or_default();
            u.scheme() == "https" && (host == "tencent.com" || host.ends_with(".tencent.com") ||
                host == "qq.com" || host.ends_with(".qq.com"))
        }).build().map_err(|_| "无法打开腾讯元宝登录窗口".into())
}

fn saved(window: &tauri::WebviewWindow) -> String {
    window.cookies_for_url(Url::parse(API).unwrap()).unwrap_or_default().iter()
        .filter_map(|item| cookie_pair(item.name(), item.value())).collect::<Vec<_>>().join("; ")
}

pub(super) async fn resolve(app: &AppHandle, folder: &std::path::Path, share: &str) -> Resolve {
    let Ok(client) = client() else { return Resolve::Failed };
    if folder.exists() {
        if let Ok(window) = webview(app, folder, false) {
            let cookies = saved(&window);
            if !cookies.is_empty() {
                if let result @ Resolve::Ready { .. } = parse(&client, share, &cookies).await { return result }
            }
        }
    }
    let Ok(response) = client.get(HOME).send().await else { return Resolve::Failed };
    let cookies = response.headers().get_all("set-cookie").iter().filter_map(|h| {
        let token = h.to_str().ok()?.split(';').next()?;
        let (name, value) = token.split_once('=')?;
        cookie_pair(name, value)
    }).collect::<Vec<_>>().join("; ");
    let result = parse(&client, share, &cookies).await;
    if matches!(result, Resolve::Ready { .. }) { return result }
    // The homepage can initialize the visitor session in the WebView after load.
    if cookies.is_empty() {
        if let Ok(window) = webview(app, folder, false) {
            for _ in 0..3 {
                tokio::time::sleep(Duration::from_millis(700)).await;
                let cookie = saved(&window);
                if !cookie.is_empty() {
                    if let result @ Resolve::Ready { .. } = parse(&client, share, &cookie).await {
                        return result;
                    }
                    break;
                }
            }
        }
        Resolve::SignIn
    } else {
        result
    }
}

pub(super) async fn login(app: &AppHandle, folder: &std::path::Path, share: &str) -> Result<Resolve, String> {
    let browser = webview(app, folder, true)?;
    let client = client()?;
    let mut previous = String::new();
    let end = std::time::Instant::now() + Duration::from_secs(300);
    while app.get_webview_window(LOGIN).is_some() && std::time::Instant::now() < end {
        let current = saved(&browser);
        if !current.is_empty() && current != previous {
            if let result @ Resolve::Ready { .. } = parse(&client, share, &current).await {
                if app.get_webview_window(LOGIN).is_none() {
                    return Ok(Resolve::SignIn);
                }
                let _ = browser.hide();
                return Ok(result);
            }
            previous = current;
        }
        tokio::time::sleep(Duration::from_secs(2)).await;
    }
    if let Some(window) = app.get_webview_window(LOGIN) { let _ = window.hide(); }
    Ok(Resolve::SignIn)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_recognizes_the_expected_playback_host() {
        let fixture = |domain: &str| json!({"data":{"playable_url":format!("https://{domain}/fixture?token=test&eid=test"),"title":"Fixture"}});
        assert!(matches!(reply(200, fixture("channels.weixin.qq.com")), Resolve::Ready { .. }));
        assert!(matches!(reply(200, fixture("channels.weixin.qq.com.example.invalid")), Resolve::Failed));
        assert!(matches!(reply(401, Value::Null), Resolve::SignIn));
        assert!(cookie_pair("test", "value\r\nx").is_none());
    }
}
