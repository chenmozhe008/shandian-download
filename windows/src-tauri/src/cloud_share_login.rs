//! Provider sign-in in an isolated, app-owned WebView2 profile.
use serde_json::{json, Value};
use std::time::{Duration, Instant};
use tauri::{webview::NewWindowResponse, Manager, WebviewUrl, WebviewWindow, WebviewWindowBuilder};
use url::Url;
use webview2_com::{CoTaskMemPWSTR, ExecuteScriptCompletedHandler};

const QUARK_HOME: &str = "https://pan.quark.cn/";
const ALI_HOME: &str = "https://www.alipan.com/drive/file/all";
const ALI_SESSION_SCRIPT: &str = r#"(() => {
    if (location.origin !== "https://www.alipan.com" && location.origin !== "https://www.aliyundrive.com") return null;
    try {
        const value = JSON.parse(localStorage.getItem("token") || "null");
        if (!value || typeof value.access_token !== "string") return null;
        const raw = value.expire_time;
        const expiry = typeof raw === "number" ? raw * (raw < 1e12 ? 1000 : 1) : Date.parse(raw || "");
        if (Number.isFinite(expiry) && expiry <= Date.now()) return null;
        return {
            access_token: value.access_token,
            refresh_token: typeof value.refresh_token === "string" ? value.refresh_token : "",
            expires_at: Number.isFinite(expiry) ? String(Math.floor(expiry / 1000)) : ""
        };
    } catch (_) { return null; }
})()"#;

fn allowed_navigation(url: &Url, provider: &str) -> bool {
    let Some(host) = url.host_str() else {
        return false;
    };
    let domains: &[&str] = if provider == "quark" {
        &["quark.cn", "uc.cn"]
    } else {
        &["alipan.com", "aliyundrive.com", "aliyun.com"]
    };
    url.scheme() == "https"
        && url.port().is_none()
        && url.username().is_empty()
        && url.password().is_none()
        && domains
            .iter()
            .any(|domain| host == *domain || host.ends_with(&format!(".{domain}")))
}

fn quark_cookie(window: &WebviewWindow) -> Option<String> {
    let domain = Url::parse("https://drive-pc.quark.cn/").ok()?;
    let cookies = window.cookies_for_url(domain).ok()?;
    if !cookies
        .iter()
        .any(|cookie| cookie.name() == "__pus" && !cookie.value().is_empty())
    {
        return None;
    }
    Some(
        cookies
            .iter()
            .filter(|cookie| {
                !cookie.value().contains(['\r', '\n', ';'])
                    && !cookie.name().contains(['\r', '\n', ';', '='])
            })
            .map(|cookie| format!("{}={}", cookie.name(), cookie.value()))
            .collect::<Vec<_>>()
            .join("; "),
    )
}

async fn ali_fields(window: &WebviewWindow) -> Option<Value> {
    let (send, receive) = tokio::sync::oneshot::channel();
    window
        .with_webview(move |webview| unsafe {
            let Ok(core) = webview.controller().CoreWebView2() else {
                return;
            };
            let script = CoTaskMemPWSTR::from(ALI_SESSION_SCRIPT);
            let handler = ExecuteScriptCompletedHandler::create(Box::new(move |status, raw| {
                let result = status
                    .ok()
                    .and_then(|_| serde_json::from_str::<Value>(&raw).ok())
                    .filter(Value::is_object);
                let _ = send.send(result);
                Ok(())
            }));
            let _ = core.ExecuteScript(*script.as_ref().as_pcwstr(), &handler);
        })
        .ok()?;
    tokio::time::timeout(Duration::from_secs(2), receive)
        .await
        .ok()?
        .ok()?
}

pub(crate) async fn login(
    owner: &WebviewWindow,
    provider: &str,
    change_account: bool,
) -> Result<Value, String> {
    let app = owner.app_handle();
    static QUARK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
    static ALI: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
    let (provider, label, profile, home, title, gate) = match provider {
        "quark" => (
            "quark",
            "cloud-login-quark",
            "quark-webview",
            QUARK_HOME,
            "登录夸克网盘",
            &QUARK,
        ),
        "ali" => (
            "ali",
            "cloud-login-alipan",
            "alipan-webview",
            ALI_HOME,
            "登录阿里云盘",
            &ALI,
        ),
        _ => return Err("不支持在应用内登录此网盘".into()),
    };
    let Ok(_guard) = gate.try_lock() else {
        if let Some(window) = app.get_webview_window(label) {
            let _ = window.unminimize();
            let _ = window.show();
            let _ = window.set_focus();
        }
        return Err("此网盘的登录窗口已打开".into());
    };
    let state = app.state::<crate::AppState>();
    let switching = change_account;
    let window =
        WebviewWindowBuilder::new(app, label, WebviewUrl::External(Url::parse(home).unwrap()))
            .owner(owner)
            .map_err(|_| "无法连接到打开登录的窗口")?
            .title(match (switching, provider) {
                (true, "quark") => "切换夸克网盘账号",
                (true, _) => "切换阿里云盘账号",
                (false, _) => title,
            })
            .inner_size(920.0, 680.0)
            .center()
            .always_on_top(owner.is_always_on_top().unwrap_or(false))
            .visible(true)
            .focused(true)
            .data_directory(state.local.join("auth").join(profile))
            .incognito(switching)
            .on_navigation(move |url| allowed_navigation(url, provider))
            .on_new_window(|_, _| NewWindowResponse::Deny)
            .build()
            .map_err(|_| "无法打开官方网盘登录窗口")?;
    let _ = window.set_focus();
    let deadline = Instant::now() + Duration::from_secs(300);
    while app.get_webview_window(label).is_some() && Instant::now() < deadline {
        let result = if provider == "quark" {
            if let Some(cookie) = quark_cookie(&window) {
                Some(crate::cloud::associate_local_quark(&state, cookie).await)
            } else {
                None
            }
        } else if let Some(fields) = ali_fields(&window).await {
            Some(crate::alipan_share::associate_embedded(&state, &fields).await)
        } else {
            None
        };
        if let Some(result) = result {
            let _ = window.close();
            result?;
            return Ok(json!({"ok":true,"state":"ready","provider":provider,"target":"local"}));
        }
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
    if app.get_webview_window(label).is_some() {
        let _ = window.close();
        return Err("网盘登录等待超时，请重新打开登录窗口".into());
    }
    Ok(
        json!({"ok":false,"state":"cancelled","provider":provider,"target":"local","message":"已取消网盘登录"}),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn official_sign_in_does_not_load_unrelated_pages() {
        assert!(allowed_navigation(
            &Url::parse(QUARK_HOME).unwrap(),
            "quark"
        ));
        assert!(allowed_navigation(&Url::parse(ALI_HOME).unwrap(), "ali"));
        assert!(!allowed_navigation(
            &Url::parse("https://pan.quark.cn.example/").unwrap(),
            "quark"
        ));
        assert!(!allowed_navigation(
            &Url::parse("http://www.alipan.com/").unwrap(),
            "ali"
        ));
    }
}
