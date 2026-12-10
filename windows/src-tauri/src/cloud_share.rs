//! Native two-stage cloud-share downloads based on macOS CloudPanShare.
use crate::{
    api::{MultiFile, Task},
    cloud, engine, links, AppState,
};
use reqwest::{Client, StatusCode, Url};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, HashMap, HashSet, VecDeque},
    path::PathBuf,
    sync::{Mutex, OnceLock},
    time::{Duration, Instant},
};
use tauri::{AppHandle, Manager, State};

pub(crate) mod quark_resume;

const API: &str = "https://drive-pc.quark.cn/1/clouddrive";
/// 网页通道。站点自己和上游 LinkSwift 取链用它，部分分享文件只在这条通道返回地址。
const WEB_API: &str = "https://drive.quark.cn/1/clouddrive";
const REFERER: &str = "https://pan.quark.cn/";
const ORIGIN: &str = "https://pan.quark.cn";
/// 夸克 PC 客户端标识。请求不带它时服务端按游客通道处理，超过游客大小上限的文件
/// 一律回 23018（大文件分享取链失败的原因）。取值与上游 LinkSwift 的请求一致，
/// 见 browser-extension/linkswift-NOTICE.md。
const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch";
const TEMP_ROOT: &str = "Shandian_Temp";
const TTL: Duration = Duration::from_secs(600);
const LOGIN: &str = "夸克网盘登录已失效，请重新关联";
const PASSCODE: &str = "请填写正确的提取码";
const RATE_LIMIT: &str = "夸克请求过于频繁，请稍后重试";
const FILE_LIMIT: &str = "夸克限制了当前下载通道。";
const QUOTA: &str = "当前夸克网盘可用空间不足，无法转存所选文件。可查看网盘空间或减少勾选。";
const COPY_SIZE_LIMIT: &str = "所选文件超过夸克允许转存的单文件大小，可打开原分享查看限制。";

#[derive(Clone)]
struct File {
    id: String,
    parent: String,
    token: String,
    path: String,
    name: String,
    size: Option<u64>,
}

struct Preview {
    at: Instant,
    is_ali: bool,
    account: Option<[u8; 32]>,
    share: String,
    passcode: String,
    challenge: String,
    title: String,
    files: Vec<File>,
    browser_prepared: Option<(Instant, Value)>,
    ali_copies: HashMap<usize, crate::alipan_share::SavedCopy>,
}

#[derive(Clone)]
struct QuarkHandoff {
    at: Instant,
    share: String,
    ids: HashSet<String>,
    prepared: Value,
}

fn quark_handoffs() -> &'static Mutex<HashMap<String, QuarkHandoff>> {
    static HANDOFFS: OnceLock<Mutex<HashMap<String, QuarkHandoff>>> = OnceLock::new();
    HANDOFFS.get_or_init(Mutex::default)
}

pub(crate) fn prepare_quark_handoff(value: Value) -> Result<(Url, String), String> {
    let url = value["url"].as_str().and_then(links::cloud_share_url)
        .filter(|url| url.host_str() == Some("pan.quark.cn"))
        .ok_or("夸克分享地址无效")?;
    let ids = value["ids"].as_array().filter(|ids| !ids.is_empty() && ids.len() <= 1000)
        .ok_or("请选择要下载的夸克文件")?;
    let selected: HashSet<_> = ids.iter().filter_map(Value::as_str)
        .filter(|id| !id.is_empty() && id.len() <= 128 && id.bytes().all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b)))
        .map(str::to_owned).collect();
    if selected.len() != ids.len() { return Err("夸克所选文件信息无效".into()); }
    let ticket = format!("{:032x}", rand::random::<u128>());
    let mut jobs = quark_handoffs().lock().unwrap();
    jobs.retain(|_, request| request.at.elapsed() <= TTL);
    jobs.insert(ticket.clone(), QuarkHandoff { at: Instant::now(), share: links::cloud_share_key(&url), ids: selected, prepared: value });
    Ok((url, ticket))
}

fn prepared_quark_files(preview: &Preview, selected: &[usize], result: &Value) -> HashMap<usize, MultiFile> {
    let Some(rows) = result["files"].as_array().filter(|rows| rows.len() <= preview.files.len()) else {
        return HashMap::new();
    };
    let cookie = result["cookie"].as_str().filter(|s| !s.is_empty() && s.len() <= 16384 && !s.contains(['\r', '\n']));
    let ua = result["ua"].as_str().filter(|s| !s.is_empty() && s.len() <= 512 && !s.contains(['\r', '\n']));
    let mut out = HashMap::new();
    for &index in selected {
        let file = &preview.files[index];
        let mut matches = rows.iter().filter(|row| row["id"].as_str() == Some(file.id.as_str()));
        let (Some(row), None) = (matches.next(), matches.next()) else { continue; };
        if let Some(cookie) = cookie {
            // 网页取的地址沿用它自己的 User-Agent，其余用夸克客户端标识。
            if let Ok(item) = resolved_file(file, row, cookie, false, ua.unwrap_or(UA)) {
                out.insert(index, item);
            }
        }
    }
    out
}

#[derive(Deserialize, Serialize)]
struct Cleanup {
    account: [u8; 32],
    root: PathBuf,
    files: Vec<(String, Option<u64>)>,
    saved: CleanupCopies,
}

#[derive(Deserialize, Serialize)]
enum CleanupCopies {
    Quark(Vec<QuarkCopyBatch>),
    Ali(Vec<crate::alipan_share::SavedCopy>),
}

#[derive(Deserialize, Serialize)]
struct QuarkCopyBatch {
    parent: String,
    ids: Vec<String>,
}

fn previews() -> &'static Mutex<HashMap<String, Preview>> {
    static ITEMS: OnceLock<Mutex<HashMap<String, Preview>>> = OnceLock::new();
    ITEMS.get_or_init(Mutex::default)
}

fn cleanup_file(state: &AppState, id: &str) -> Option<PathBuf> {
    if id.is_empty()
        || id.len() > 128
        || !id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"-_".contains(&byte))
    {
        return None;
    }
    Some(
        state
            .local
            .join("state/cloud/share-cleanup")
            .join(format!("{id}.json")),
    )
}

fn record_cleanup(state: &AppState, id: &str, job: Cleanup) {
    if let Some(file) = cleanup_file(state, id) {
        let _ = cloud::write_private_state(&file, &job);
    }
}

fn string(value: &Value) -> &str {
    value.as_str().unwrap_or_default()
}

fn clean_name(name: &str) -> Result<String, String> {
    let safe = engine::safe_component(name);
    if safe.is_empty() || matches!(safe.as_str(), "." | "..") {
        return Err("分享包含无法保存的文件名".into());
    }
    let stem = safe
        .split('.')
        .next()
        .unwrap_or_default()
        .to_ascii_uppercase();
    let reserved = matches!(
        stem.as_str(),
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$"
    ) || (stem.starts_with("COM") || stem.starts_with("LPT"))
        && matches!(
            stem.get(3..),
            Some("1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9" | "¹" | "²" | "³")
        );
    Ok(if reserved { format!("_{safe}") } else { safe })
}

fn token<'a>(cookie: &'a str, name: &str) -> Option<&'a str> {
    cookie
        .split(';')
        .filter_map(|part| part.trim().split_once('='))
        .find(|(key, value)| *key == name && !value.is_empty())
        .map(|(_, value)| value)
}

/// 账号指纹只取长期令牌。夸克每一次响应都会换 `__puus`，整串 Cookie 的哈希
/// 会把同一个账号误判成「账号已变更」。
fn key(cookie: &str) -> [u8; 32] {
    Sha256::digest(token(cookie, "__pus").unwrap_or(cookie).as_bytes()).into()
}

fn live_cookie() -> &'static Mutex<Option<String>> {
    static LIVE: OnceLock<Mutex<Option<String>>> = OnceLock::new();
    LIVE.get_or_init(Mutex::default)
}

fn remember_cookie(cookie: String) {
    *live_cookie().lock().unwrap() = Some(cookie);
}

/// 同一个换发值只往关联记录里写一次；写不进去也不反复占用取链时间。
fn first_persist_attempt(cookie: &str) -> bool {
    static ATTEMPTED: OnceLock<Mutex<Option<String>>> = OnceLock::new();
    let mut attempted = ATTEMPTED.get_or_init(Mutex::default).lock().unwrap();
    if attempted.as_deref() == Some(cookie) {
        return false;
    }
    *attempted = Some(cookie.to_owned());
    true
}

/// 夸克会在响应里换发 `__puus`；照请求顺序更新本地 Cookie，后续请求和下载才
/// 继续算同一个登录账号。返回的值与传入相同时视为没有换发。
fn rotated_cookie(cookie: &str, headers: &reqwest::header::HeaderMap) -> Option<String> {
    let (name, value) = headers
        .get_all(reqwest::header::SET_COOKIE)
        .iter()
        .filter_map(|value| value.to_str().ok())
        .filter_map(|value| value.split(';').next()?.split_once('='))
        .find(|(name, value)| name.trim() == "__puus" && !value.trim().is_empty())?;
    let fresh = format!("{}={}", name.trim(), value.trim());
    let mut parts: Vec<&str> = cookie
        .split(';')
        .map(str::trim)
        .filter(|part| !part.is_empty())
        .collect();
    let replaced = match parts
        .iter()
        .position(|part| part.split('=').next().map(str::trim) == Some("__puus"))
    {
        Some(index) => {
            parts[index] = &fresh;
            true
        }
        None => false,
    };
    let updated = match (replaced, parts.is_empty()) {
        (true, _) => parts.join("; "),
        (false, true) => fresh,
        (false, false) => format!("{}; {fresh}", parts.join("; ")),
    };
    (updated != cookie).then_some(updated)
}

pub(crate) fn client() -> Result<Client, String> {
    Client::builder()
        .user_agent(UA)
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(14))
        .build()
        .map_err(|_| "无法连接夸克网盘".into())
}

async fn request(
    client: &Client,
    cookie: &str,
    endpoint: &str,
    query: &[(&str, &str)],
    body: Option<Value>,
) -> Result<Value, String> {
    request_at(client, API, cookie, endpoint, query, body).await
}

async fn request_at(
    client: &Client,
    api: &str,
    cookie: &str,
    endpoint: &str,
    query: &[(&str, &str)],
    body: Option<Value>,
) -> Result<Value, String> {
    let mut url = Url::parse(&format!("{api}/{endpoint}")).map_err(|_| "夸克网盘地址无效")?;
    url.query_pairs_mut()
        .extend_pairs([("pr", "ucpro"), ("fr", "pc")])
        .extend_pairs(query.iter().copied());
    let req = if let Some(body) = body {
        client.post(url).json(&body)
    } else {
        client.get(url)
    };
    let mut response = req
        .header("Cookie", cookie)
        .header("Referer", REFERER)
        .header("Origin", ORIGIN)
        .header("Accept", "application/json")
        .send()
        .await
        .map_err(|_| "暂时无法连接夸克网盘")?;
    if !cookie.is_empty() {
        if let Some(rotated) = rotated_cookie(cookie, response.headers()) {
            remember_cookie(rotated);
        }
    }
    let status = response.status();
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|_| "夸克网盘响应未读完")? {
        if bytes.len() + chunk.len() > 2 * 1024 * 1024 {
            return Err("文件列表太大，请分批下载".into());
        }
        bytes.extend_from_slice(&chunk);
    }
    parse_quark_reply(endpoint, status, &bytes)
}

fn parse_quark_reply(endpoint: &str, status: StatusCode, bytes: &[u8]) -> Result<Value, String> {
    if status == StatusCode::UNAUTHORIZED {
        return Err(LOGIN.into());
    }
    if status == StatusCode::TOO_MANY_REQUESTS {
        return Err(RATE_LIMIT.into());
    }
    let operation = match endpoint {
        "share/sharepage/token" | "share/sharepage/detail" => "读取分享目录",
        "share/sharepage/save" | "task" => "转存所选文件",
        "file/download" => "获取文件下载地址",
        _ => "准备夸克网盘目录",
    };
    let data: Value = serde_json::from_slice(bytes).map_err(|_| {
        if endpoint == "file/download" && status == StatusCode::FORBIDDEN {
            return "夸克未能获取文件下载地址（HTTP 403）".into();
        }
        format!(
            "夸克在{operation}时未返回可读取的结果（HTTP {}）",
            status.as_u16()
        )
    })?;
    let code = data["code"]
        .as_i64()
        .or_else(|| data["code"].as_str()?.parse().ok());
    let msg = data["message"]
        .as_str()
        .or_else(|| data["msg"].as_str())
        .or_else(|| data["data"]["message"].as_str())
        .unwrap_or_default()
        .to_ascii_lowercase();
    if matches!(code, Some(31001 | 401)) {
        return Err(LOGIN.into());
    }
    if !status.is_success() || code.is_some_and(|code| code != 0) {
        if msg.contains("提取码")
            || msg.contains("口令")
            || msg.contains("passcode")
            || msg.contains("password")
        {
            return Err(PASSCODE.into());
        }
        if code == Some(32003)
            || msg.contains("空间不足")
            || msg.contains("insufficient storage")
            || msg.contains("quota exceeded")
        {
            return Err(QUOTA.into());
        }
        if code == Some(32004) {
            return Err(COPY_SIZE_LIMIT.into());
        }
        if endpoint == "file/download" && (code == Some(23018) || msg.contains("file size limit")) {
            return Err(FILE_LIMIT.into());
        }
        if msg.contains("分享已失效")
            || msg.contains("分享已取消")
            || msg.contains("share has expired")
        {
            return Err("夸克提示分享已失效，可打开原分享确认".into());
        }
        let detail = code
            .filter(|code| *code != 0)
            .map(|code| format!("错误码 {code}"))
            .unwrap_or_else(|| format!("HTTP {}", status.as_u16()));
        return Err(format!("夸克未能{operation}（{detail}）"));
    }
    Ok(data["data"].clone())
}

/// 取下载地址。桌面通道拒绝时再走网页通道：两边对同一个登录账号的限制不同，
/// 分享里的大文件常常只有其中一条通道返回地址。
async fn download_links(client: &Client, cookie: &str, body: Value) -> Result<Value, String> {
    match request(client, cookie, "file/download", &[], Some(body.clone())).await {
        Ok(data) => Ok(data),
        Err(error) if error == FILE_LIMIT || error.starts_with("夸克未能获取文件下载地址") => {
            request_at(client, WEB_API, cookie, "file/download", &[], Some(body)).await
        }
        Err(error) => Err(error),
    }
}

async fn account(state: &AppState) -> Result<String, String> {
    let stored = cloud::quark_share_cookie(state).await.map_err(|error| {
        if error == "网盘关联失效，请重新关联" {
            LOGIN.into()
        } else {
            error
        }
    })?;
    let live = live_cookie().lock().unwrap().clone();
    let chosen = match live {
        // 同一个账号（长期令牌一致）时继续用换发过的 Cookie。
        Some(live) if token(&live, "__pus") == token(&stored, "__pus") => live,
        _ => {
            remember_cookie(stored.clone());
            stored.clone()
        }
    };
    if chosen != stored && first_persist_attempt(&chosen) {
        // 写回关联记录只在换发时发生；限时执行，网盘 SDK 忙时按本次会话继续用内存值。
        let _ = tokio::time::timeout(
            Duration::from_secs(3),
            cloud::quark_update_cookie(state, chosen.clone()),
        )
        .await;
    }
    Ok(chosen)
}

async fn read_preview(
    raw: &str,
    passcode: Option<String>,
    state: &AppState,
    browser_selection: Option<&QuarkHandoff>,
) -> Result<Value, String> {
    use crate::alipan_share as ali;
    let url = links::cloud_share_url(raw).ok_or("请粘贴夸克或阿里云盘分享链接")?;
    let is_ali = url.host_str() != Some("pan.quark.cn");
    let share = url.path().split('/').nth(2).unwrap_or_default().to_owned();
    let embedded = || {
        url.query_pairs()
            .find(|(key, _)| matches!(key.as_ref(), "pwd" | "passcode" | "code"))
            .map(|(_, value)| value.into_owned())
    };
    let pass = passcode.or_else(embedded).unwrap_or_default();
    let pass = pass.trim();
    if !pass.is_empty() && (pass.len() != 4 || !pass.bytes().all(|b| b.is_ascii_alphanumeric())) {
        return Err(if is_ali { ali::CODE } else { PASSCODE }.into());
    }

    let client = client()?;
    let (credentials, identity, challenge) = if is_ali {
        let response = ali::request(
            &client,
            "/v2/share_link/get_share_token",
            json!({"share_id":share,"share_pwd":pass}),
            None,
            None,
        )
        .await?;
        (
            String::new(),
            None,
            string(&response["share_token"]).to_owned(),
        )
    } else {
        let cookie = account(state).await.unwrap_or_default();
        let response = request(
            &client,
            &cookie,
            "share/sharepage/token",
            &[],
            Some(json!({"pwd_id":share,"passcode":pass})),
        )
        .await?;
        let identity = (!cookie.is_empty()).then(|| key(&cookie));
        (cookie, identity, string(&response["stoken"]).to_owned())
    };
    if challenge.is_empty() {
        return Err(if is_ali { ali::CODE } else { PASSCODE }.into());
    }
    let mut title = if is_ali {
        "阿里云盘分享"
    } else {
        "夸克网盘分享"
    }
    .to_owned();
    let mut files = Vec::new();
    let root = if is_ali { "root" } else { "0" };
    let mut next = VecDeque::from([(root.to_owned(), String::new(), 0)]);
    let mut walked = HashSet::new();
    let mut paths = HashSet::new();
    while let Some((parent, dir, depth)) = next.pop_front() {
        if depth > 12 {
            return Err("文件夹层级太深，请分批下载".into());
        }
        let mut marker = String::new();
        for page in 1..=20 {
            let listing = if is_ali {
                ali::request(
                    &client,
                    "/adrive/v2/file/list_by_share",
                    json!({
                        "share_id":share,"parent_file_id":parent,"limit":100,"marker":marker
                    }),
                    None,
                    Some(&challenge),
                )
                .await?
            } else {
                request(
                    &client,
                    &credentials,
                    "share/sharepage/detail",
                    &[
                        ("pwd_id", &share),
                        ("stoken", &challenge),
                        ("pdir_fid", &parent),
                        ("_page", &page.to_string()),
                        ("_size", "50"),
                        ("_fetch_total", "1"),
                    ],
                    None,
                )
                .await?
            };
            if depth == 0 && page == 1 && !string(&listing["share_name"]).is_empty() {
                title = clean_name(string(&listing["share_name"]))?;
            }
            let entries = listing[if is_ali { "items" } else { "list" }]
                .as_array()
                .ok_or("网盘未返回文件列表")?;
            for item in entries {
                let (id, name, directory) = if is_ali {
                    (
                        string(&item["file_id"]),
                        string(&item["name"]),
                        item["type"] == "folder",
                    )
                } else {
                    (
                        string(&item["fid"]),
                        string(&item["file_name"]),
                        item["dir"] == true || item["file_type"] == 0,
                    )
                };
                if id.is_empty() || !walked.insert(id.to_owned()) {
                    continue;
                }
                if walked.len() > 1000 {
                    return Err("分享文件太多，请分批下载".into());
                }
                let part = clean_name(name)?;
                let path = if dir.is_empty() {
                    part
                } else {
                    format!("{dir}/{part}")
                };
                if !paths.insert(path.to_lowercase()) {
                    return Err("分享存在无法区分的同名文件，请分批下载".into());
                }
                if directory {
                    next.push_back((id.to_owned(), path, depth + 1));
                } else {
                    files.push(File {
                        id: id.into(),
                        parent: parent.clone(),
                        token: string(&item["share_fid_token"]).into(),
                        path,
                        name: name.into(),
                        size: item["size"].as_u64(),
                    });
                }
            }
            if is_ali {
                let following = string(&listing["next_marker"]);
                if following.is_empty() {
                    break;
                }
                if following == marker {
                    return Err("网盘文件列表未能完整读取，请重试".into());
                }
                marker = following.into();
            } else if entries.len() < 50 {
                break;
            }
            if page == 20 {
                return Err("目录文件太多，请分批下载".into());
            }
        }
    }
    if files.is_empty() {
        return Err("分享里没有可下载的文件".into());
    }
    if is_ali && title == "阿里云盘分享" {
        if let Some((folder, _)) = files[0].path.split_once('/') {
            if files.iter().all(|file| {
                file.path
                    .split_once('/')
                    .is_some_and(|(value, _)| value == folder)
            }) {
                title = folder.to_owned();
                for file in &mut files {
                    file.path = file.path.split_once('/').unwrap().1.to_owned();
                }
            }
        }
    }
    let ticket = format!("{:032x}", rand::random::<u128>());
    if let Some(request) = browser_selection {
        let found = files.iter().filter(|file| request.ids.contains(&file.id)).count();
        if found != request.ids.len() { return Err("网页选中的文件已变化，请在原分享页重新勾选。".into()); }
    }
    let items: Vec<_> = files
        .iter()
        .enumerate()
        .map(|(i, file)| {
            json!({
                "name":file.path, "size":file.size, "selection":i,
                "selected":browser_selection.map(|request| request.ids.contains(&file.id)),
            })
        })
        .collect();
    let mut open = previews().lock().unwrap();
    open.retain(|_, item| item.at.elapsed() <= TTL);
    if open.len() >= 32 {
        return Err("打开的分享太多，请稍后再试".into());
    }
    open.insert(
        ticket.clone(),
        Preview {
            at: Instant::now(),
            is_ali,
            account: identity,
            share,
            passcode: pass.into(),
            challenge,
            title: title.clone(),
            files,
            browser_prepared: browser_selection.map(|request| (request.at, request.prepared.clone())),
            ali_copies: HashMap::new(),
        },
    );
    Ok(json!({"state":"ready","title":title,"ticket":ticket,"items":items}))
}

#[tauri::command]
pub async fn preview_cloud_share(
    link: String,
    passcode: Option<String>,
    browser_selection: Option<String>,
    state: State<'_, AppState>,
) -> Result<Value, String> {
    let selection = if let Some(ticket) = browser_selection {
        let url = links::cloud_share_url(&link).ok_or("分享地址无效")?;
        let key = links::cloud_share_key(&url);
        let request = quark_handoffs().lock().unwrap().get(&ticket)
            .filter(|request| request.share == key && request.at.elapsed() <= TTL).cloned()
            .ok_or("网页选择已过期，请回原分享重新点击闪电下载。")?;
        Some(request)
    } else { None };
    match tokio::time::timeout(
        Duration::from_secs(50),
        read_preview(&link, passcode, &state, selection.as_ref()),
    )
    .await
    {
        Ok(Err(error)) if error == LOGIN || error == crate::alipan_share::LOGIN => {
            Ok(json!({"state":"needsLogin", "message":error}))
        }
        Ok(Err(error)) if error == PASSCODE || error == crate::alipan_share::CODE => {
            Ok(json!({"state":"needsCode", "message":error}))
        }
        Ok(result) => result,
        Err(_) => Err("读取网盘分享超时，请重试".into()),
    }
}

async fn quark_available(client: &Client, cookie: &str) -> Result<Option<u64>, String> {
    match request(client, cookie, "member", &[("uc_param_str", "")], None).await {
        Ok(data) => Ok(quark_remaining_bytes(&data)),
        Err(error) if error == LOGIN => Err(error),
        Err(_) => Ok(None),
    }
}

fn quark_remaining_bytes(data: &Value) -> Option<u64> {
    let number = |key: &str| {
        data[key]
            .as_u64()
            .or_else(|| data[key].as_str()?.parse::<u64>().ok())
    };
    Some(number("total_capacity")?.saturating_sub(number("use_capacity")?))
}

#[tauri::command]
pub async fn cloud_share_space(
    ticket: String,
    state: State<'_, AppState>,
) -> Result<Option<u64>, String> {
    let (is_ali, identity) = previews()
        .lock()
        .unwrap()
        .get(&ticket)
        .filter(|preview| preview.at.elapsed() <= TTL)
        .map(|preview| (preview.is_ali, preview.account))
        .ok_or("文件列表已失效，请重新读取")?;
    let client = client()?;
    if is_ali {
        let session = crate::alipan_share::account(&state).await?;
        if identity.is_some_and(|account| session.fingerprint() != account) {
            return Err("阿里云盘账号已变更，请重新读取分享".into());
        }
        return Ok(crate::alipan_share::TransferSpace::load(&client, &session)
            .await?
            .available);
    }
    let cookie = account(&state).await?;
    if identity.is_some_and(|account| key(&cookie) != account) {
        return Err("夸克账号已变更，请重新读取分享".into());
    }
    quark_available(&client, &cookie).await
}

async fn create_dir(
    client: &Client,
    cookie: &str,
    parent: &str,
    name: &str,
) -> Result<String, String> {
    let data = request(
        client,
        cookie,
        "file",
        &[],
        Some(json!({
            "pdir_fid":parent,"file_name":name,"dir_path":"","dir_init_lock":false
        })),
    )
    .await?;
    let id = string(&data["fid"]);
    if id.is_empty() {
        Err("无法在夸克网盘创建临时文件夹".into())
    } else {
        Ok(id.into())
    }
}

async fn temp_root(client: &Client, cookie: &str) -> Result<String, String> {
    for page in 1..=10 {
        let listing = request(
            client,
            cookie,
            "file/sort",
            &[
                ("pdir_fid", "0"),
                ("_page", &page.to_string()),
                ("_size", "100"),
            ],
            None,
        )
        .await?;
        let entries = listing["list"].as_array().ok_or("无法读取夸克网盘目录")?;
        if let Some(folder) = entries
            .iter()
            .find(|item| item["dir"] == true && item["file_name"] == TEMP_ROOT)
        {
            let id = string(&folder["fid"]);
            if !id.is_empty() {
                return Ok(id.into());
            }
        }
        if entries.len() < 100 {
            return create_dir(client, cookie, "0", TEMP_ROOT).await;
        }
    }
    Err("夸克根目录文件太多，无法定位临时目录".into())
}

async fn save_batch(
    client: &Client,
    cookie: &str,
    preview: &Preview,
    parent: &str,
    target: &str,
    files: &[&File],
) -> Result<Vec<String>, String> {
    let ids: Vec<_> = files.iter().map(|file| &file.id).collect();
    let tokens: Vec<_> = files.iter().map(|file| &file.token).collect();
    if tokens.iter().any(|token| token.is_empty()) {
        return Err("分享授权已失效，请重新读取分享".into());
    }
    let saved = request(
        client,
        cookie,
        "share/sharepage/save",
        &[],
        Some(json!({
            "fid_list":ids, "fid_token_list":tokens, "to_pdir_fid":target,
            "pwd_id":preview.share, "stoken":preview.challenge, "pdir_fid":parent, "scene":"link"
        })),
    )
    .await?;
    let job = string(&saved["task_id"]);
    if job.is_empty() {
        return Err("夸克未创建转存任务".into());
    }
    for i in 0..25 {
        tokio::time::sleep(Duration::from_millis(400)).await;
        let report = request(
            client,
            cookie,
            "task",
            &[("task_id", job), ("retry_index", &i.to_string())],
            None,
        )
        .await?;
        match report["status"].as_u64() {
            Some(2) => {
                let fids: Vec<_> = report["save_as"]["save_as_top_fids"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(Value::as_str)
                    .filter(|id| !id.is_empty())
                    .map(str::to_owned)
                    .collect();
                if fids.len() != files.len()
                    || fids.iter().collect::<HashSet<_>>().len() != fids.len()
                {
                    return Err("夸克转存结果不完整，已保留临时文件".into());
                }
                return Ok(fids);
            }
            Some(3) => {
                let error = [
                    &report["err_code"],
                    &report["error_code"],
                    &report["save_as"]["code"],
                ]
                .iter()
                .find_map(|value| value.as_i64().or_else(|| value.as_str()?.parse().ok()));
                return Err(match error {
                    Some(32003) => QUOTA,
                    Some(32004) => COPY_SIZE_LIMIT,
                    _ => "夸克转存失败，请检查网盘空间和分享权限",
                }
                .into());
            }
            _ => {}
        }
    }
    Err("等待夸克转存超时，请在网盘检查临时文件".into())
}

fn trusted_url(raw: &str) -> bool {
    Url::parse(raw).is_ok_and(|url| {
        url.scheme() == "https"
            && url.port().is_none()
            && url.username().is_empty()
            && url.password().is_none()
            && url
                .host_str()
                .is_some_and(|host| host == "quark.cn" || host.ends_with(".quark.cn"))
    })
}

fn resolved_batch(
    fids: &[String],
    batch: &[&File],
    links: &Value,
    cookie: &str,
    transferred: bool,
) -> Result<Vec<MultiFile>, String> {
    let rows = links
        .as_array()
        .ok_or("夸克未返回下载地址，已保留临时文件")?;
    if fids.len() != batch.len() || rows.len() != batch.len() {
        return Err("夸克未返回全部下载地址".into());
    }
    fids.iter()
        .zip(batch)
        .map(|(fid, file)| {
            let row = rows
                .iter()
                .find(|link| link["fid"] == fid.as_str())
                .ok_or("夸克未返回全部下载地址")?;
            resolved_file(file, row, cookie, transferred, UA)
        })
        .collect()
}

fn resolved_file(
    file: &File,
    row: &Value,
    cookie: &str,
    transferred: bool,
    ua: &str,
) -> Result<MultiFile, String> {
    let url = string(&row["download_url"]);
    if !trusted_url(url)
        || row["file_name"]
            .as_str()
            .is_some_and(|name| name != file.name)
        || transferred && row["file_name"].as_str().is_none()
        || file
            .size
            .zip(row["size"].as_u64())
            .is_some_and(|(wanted, actual)| wanted != actual)
    {
        return Err(if transferred {
            "转存结果和原分享不一致，已保留临时文件"
        } else {
            "下载信息与所选分享文件不一致"
        }
        .into());
    }
    Ok(MultiFile {
        url: url.into(),
        name: file.path.clone(),
        headers: vec![
            ("Cookie".into(), cookie.to_owned()),
            ("Referer".into(), REFERER.into()),
            ("User-Agent".into(), ua.to_owned()),
        ],
    })
}

async fn resolve_quark_direct<'a, F>(
    group: &[&'a File],
    cookie: &str,
    mut fetch: impl FnMut(Vec<String>, Vec<String>) -> F,
) -> Result<(Vec<MultiFile>, Vec<&'a File>), String>
where
    F: std::future::Future<Output = Result<Value, String>>,
{
    let (eligible, mut pending): (Vec<_>, Vec<_>) = group.iter().copied().partition(|file| !file.token.is_empty());
    let mut batches: VecDeque<_> = eligible.chunks(15).collect();
    let mut downloads = Vec::new();
    while let Some(batch) = batches.pop_front() {
        let ids = batch.iter().map(|file| file.id.clone()).collect();
        let tokens = batch.iter().map(|file| file.token.clone()).collect();
        match fetch(ids, tokens).await {
            Ok(links) => {
                for &file in batch {
                    let url = links.as_array()
                        .and_then(|rows| rows.iter().find(|row| row["fid"] == file.id.as_str()))
                        .and_then(|row| resolved_file(file, row, cookie, false, UA).ok());
                    if let Some(url) = url {
                        downloads.push(url);
                    } else {
                        pending.push(file);
                    }
                }
            }
            Err(error) if error == FILE_LIMIT && batch.len() > 1 => {
                let (first, second) = batch.split_at(batch.len() / 2);
                batches.push_front(second);
                batches.push_front(first);
            }
            Err(error) if error == FILE_LIMIT || error.starts_with("夸克未能获取文件下载地址") => {
                pending.extend_from_slice(batch);
            }
            Err(error) => return Err(error),
        }
    }
    Ok((downloads, pending))
}

enum AliPrepared {
    Ready {
        files: Vec<MultiFile>,
        skipped: usize,
    },
    Blocked(Value),
}

async fn prepare_ali_downloads(
    client: &Client,
    state: &AppState,
    preview: &mut Preview,
    selected: &[usize],
    direct_only: bool,
) -> Result<AliPrepared, String> {
    use crate::alipan_share as ali;
    let mut session = ali::account(state).await.ok();
    if preview.account.zip(session.as_ref().map(ali::Session::fingerprint)).is_some_and(|(original, current)| original != current) {
        return Err("阿里云盘账号已变更，请重新读取分享".into());
    }
    let mut downloads = Vec::with_capacity(selected.len());
    let mut transfers = Vec::new();
    let mut refreshed = false;
    for &index in selected {
        if !direct_only && preview.ali_copies.contains_key(&index) {
            transfers.push(index);
            continue;
        }
        let file = &preview.files[index];
        loop {
            match ali::resolve(
                client,
                session.as_ref(),
                &preview.share,
                &preview.challenge,
                &file.id,
                &file.path,
            )
            .await
            {
                Err(error) if error == ali::LOGIN && session.is_some() && !refreshed => {
                    session = ali::refresh_account(state, session.as_ref().unwrap()).await.ok();
                    refreshed = true;
                }
                Err(error) if matches!(error.as_str(), ali::DOWNLOAD_DENIED | ali::LOGIN) => {
                    transfers.push(index);
                    break;
                }
                result => {
                    downloads.push(result?);
                    break;
                }
            }
        }
    }
    let direct_count = downloads.len();
    crate::app_log::record("cloud-share", &format!("provider=ali selected={} direct={direct_count} transfer_candidates={}", selected.len(), transfers.len()));
    if direct_only {
        if direct_count == 0 {
            return Ok(AliPrepared::Blocked(
                json!({"state":"noDirect","directCount":0,"transferCount":transfers.len()}),
            ));
        }
        return Ok(AliPrepared::Ready {
            files: downloads,
            skipped: transfers.len(),
        });
    }

    if transfers.is_empty() {
        return Ok(AliPrepared::Ready { files: downloads, skipped: 0 });
    }
    let Some(mut session) = session else {
        return Ok(AliPrepared::Blocked(json!({"state":"transferLogin","directCount":direct_count,"transferCount":transfers.len()})));
    };
    preview.account = Some(session.fingerprint());

    let waiting: Vec<_> = transfers
        .iter()
        .copied()
        .filter(|index| !preview.ali_copies.contains_key(index))
        .collect();
    let (target, quota) = if waiting.is_empty() {
        (None, None)
    } else {
        let space = match ali::TransferSpace::load(client, &session).await {
            Err(error) if error == ali::LOGIN && !refreshed => {
                session = ali::refresh_account(state, &session).await?;
                refreshed = true;
                ali::TransferSpace::load(client, &session).await?
            }
            result => result?,
        };
        let known_size = waiting
            .iter()
            .filter_map(|&index| preview.files[index].size)
            .fold(0_u64, u64::saturating_add);
        let transfer_bytes = waiting
            .iter()
            .all(|&index| preview.files[index].size.is_some())
            .then_some(known_size);
        let available = space.available;
        let quota = json!({"state":"quota","availableBytes":available,
            "transferBytes":transfer_bytes,"directCount":direct_count,"transferCount":waiting.len()});
        if available.is_some_and(|available| available < known_size) {
            return Ok(AliPrepared::Blocked(quota));
        }
        if Some(ali::account(state).await?.fingerprint()) != preview.account {
            return Err("阿里云盘账号已变更，请重新读取分享".into());
        }
        let target = match space.create(client, &session).await {
            Err(error) if error == ali::QUOTA => return Ok(AliPrepared::Blocked(quota)),
            result => result?,
        };
        (Some(target), Some(quota))
    };
    for index in transfers {
        let file = &preview.files[index];
        if !preview.ali_copies.contains_key(&index) {
            let target = target.as_ref().ok_or("阿里云盘未能准备转存目录")?;
            let copied = match target
                .copy(
                    client,
                    &session,
                    &preview.share,
                    &preview.challenge,
                    &file.id,
                )
                .await
            {
                Err(error) if error == ali::QUOTA => {
                    return Ok(AliPrepared::Blocked(quota.unwrap_or(Value::Null)))
                }
                result => result?,
            };
            preview.ali_copies.insert(index, copied);
        }
        let copied = preview
            .ali_copies
            .get(&index)
            .ok_or("阿里云盘未记录转存副本")?;
        let result = copied.resolve(client, &session, &file.path).await;
        let download = match result {
            Err(error) if error == ali::LOGIN && !refreshed => {
                session = ali::refresh_account(state, &session).await?;
                refreshed = true;
                copied.resolve(client, &session, &file.path).await?
            }
            result => result?,
        };
        downloads.push(download);
    }
    Ok(AliPrepared::Ready {
        files: downloads,
        skipped: 0,
    })
}

#[tauri::command]
pub async fn download_cloud_share(
    ticket: String,
    selected: Vec<usize>,
    dir: String,
    name: String,
    cleanup: bool,
    direct_only: Option<bool>,
    state: State<'_, AppState>,
) -> Result<Value, String> {
    let mut preview = {
        let mut map = previews().lock().unwrap();
        let candidate = map
            .get(&ticket)
            .filter(|preview| preview.at.elapsed() <= TTL)
            .ok_or("文件列表已失效，请重新读取")?;
        if selected.is_empty()
            || selected.iter().any(|index| *index >= candidate.files.len())
            || selected.iter().collect::<HashSet<_>>().len() != selected.len()
        {
            return Err("请勾选要下载的文件".into());
        }
        map.remove(&ticket).unwrap()
    };
    let folder = clean_name(if name.trim().is_empty() {
        &preview.title
    } else {
        &name
    })?;
    let dir = PathBuf::from(dir.trim());
    if !dir.is_absolute() {
        return Err("请选择本机保存目录".into());
    }
    let root = dir.join(&folder);
    for i in &selected {
        if root.join(&preview.files[*i].path).exists() {
            return Err("保存位置已有同名文件，请改用其他文件夹名".into());
        }
    }
    std::fs::create_dir_all(&dir).map_err(|_| "保存目录不可写")?;

    let client = client()?;
    if preview.is_ali {
        let preparation = prepare_ali_downloads(
            &client,
            &state,
            &mut preview,
            &selected,
            direct_only.unwrap_or(false),
        )
        .await;
        let mut status = match preparation {
            Ok(AliPrepared::Ready { files, skipped }) => {
                let id = engine::add_multi(
                    folder,
                    Some(dir.to_string_lossy().into_owned()),
                    files,
                    state.clone(),
                )
                .await?;
                if cleanup && !direct_only.unwrap_or(false) && !id.is_empty() {
                    let mut local_files = Vec::new();
                    let mut copies = Vec::new();
                    for index in &selected {
                        if let Some(copy) = preview.ali_copies.remove(index) {
                            let file = &preview.files[*index];
                            local_files.push((file.path.clone(), file.size));
                            copies.push(copy);
                        }
                    }
                    if !copies.is_empty() {
                        record_cleanup(
                            &state,
                            &id,
                            Cleanup {
                                account: preview.account.ok_or("阿里云盘转存账号缺失")?,
                                root,
                                files: local_files,
                                saved: CleanupCopies::Ali(copies),
                            },
                        );
                    }
                }
                return Ok(json!({"state":"ready","id":id,"skipped":skipped}));
            }
            Ok(AliPrepared::Blocked(status)) => status,
            Err(error) if !preview.ali_copies.is_empty() => {
                json!({"state":"retryCopy","message":error})
            }
            Err(error) => return Err(error),
        };
        // Keep the original preview only while there are verified copies to reuse.
        // A different account or new preview cannot adopt the old account's files.
        if (!preview.ali_copies.is_empty() || status["state"] == "transferLogin") && preview.at.elapsed() <= TTL {
            status["ticket"] = json!(ticket);
            previews().lock().unwrap().insert(ticket, preview);
        }
        return Ok(status);
    }

    let mut groups: BTreeMap<&str, Vec<&File>> = BTreeMap::new();
    let mut downloads = Vec::with_capacity(selected.len());
    let mut browser_links = preview.browser_prepared.as_ref()
        .filter(|(at, _)| at.elapsed() <= Duration::from_secs(90))
        .map_or_else(HashMap::new, |(_, result)| prepared_quark_files(&preview, &selected, result));
    for i in &selected {
        if let Some(link) = browser_links.remove(i) {
            downloads.push(link);
            continue;
        }
        let file = &preview.files[*i];
        groups.entry(&file.parent).or_default().push(file);
    }

    let mut saved_copies = Vec::new();
    let mut copied = HashMap::new();
    let mut transfers = Vec::new();
    // 网页交来的 Cookie 是用户此刻的登录态（浏览器一直在换发 __puus），取链优先用它；
    // 已关联账号时只接受同一账号，避免把文件转存进另一个账号。
    let handoff = preview
        .browser_prepared
        .as_ref()
        .and_then(|(_, prepared)| prepared["cookie"].as_str())
        .filter(|cookie| !cookie.is_empty() && cookie.len() <= 16384 && !cookie.contains(['\r', '\n']))
        .map(str::to_owned);
    let linked = account(&state).await.unwrap_or_default();
    let cookie = if groups.is_empty() {
        String::new()
    } else if !linked.is_empty() {
        if preview.account.is_some_and(|original| key(&linked) != original) {
            return Err("夸克账号已变更，请重新读取分享".into());
        }
        match handoff.as_ref() {
            Some(handoff) if key(handoff) == key(&linked) => handoff.clone(),
            _ => linked.clone(),
        }
    } else {
        handoff.clone().unwrap_or_default()
    };
    for (parent, group) in groups {
        let (direct, pending) = resolve_quark_direct(&group, &cookie, |ids, tokens| {
            let (client, cookie, preview) = (&client, &cookie, &preview);
            async move {
                let result = download_links(client, cookie, json!({
                    "fids":ids,"fids_token":tokens,"pwd_id":preview.share,"stoken":preview.challenge
                })).await;
                if cookie.is_empty() && matches!(&result, Err(error) if error == LOGIN) {
                    Err("夸克未能获取文件下载地址（需要登录）".into())
                } else { result }
            }
        }).await?;
        downloads.extend(direct);
        for batch in pending.chunks(15) {
            transfers.push((parent, batch.to_vec()));
        }
    }
    // 本机关联的登录态一条地址也没取到时，再用网页交来的登录态试一次。
    // 这一步只读地址，不转存，不会把文件写进另一个账号。
    if downloads.is_empty() {
        if let Some(handoff) = handoff
            .as_ref()
            .filter(|handoff| !handoff.is_empty() && key(handoff) != key(&cookie))
        {
            let mut unresolved = Vec::new();
            for (parent, files) in transfers.drain(..) {
                let (direct, pending) = resolve_quark_direct(&files, handoff, |ids, tokens| {
                    let (client, preview, handoff) = (&client, &preview, handoff.as_str());
                    async move {
                        download_links(client, handoff, json!({
                            "fids":ids,"fids_token":tokens,"pwd_id":preview.share,"stoken":preview.challenge
                        })).await
                    }
                }).await?;
                downloads.extend(direct);
                for batch in pending.chunks(15) {
                    unresolved.push((parent, batch.to_vec()));
                }
            }
            transfers = unresolved;
        }
    }

    let direct_only = direct_only.unwrap_or(false);
    let direct_count = downloads.len();
    let transfer_count = transfers
        .iter()
        .map(|(_, files)| files.len())
        .sum::<usize>();
    crate::app_log::record(
        "cloud-share",
        &format!(
            "provider=quark selected={} direct={direct_count} transfer_candidates={transfer_count} credential={}",
            selected.len(),
            if linked.is_empty() { "browser" } else { "linked" }
        ),
    );
    if direct_only && direct_count == 0 {
        return Ok(json!({"state":"noDirect","directCount":0,"transferCount":transfer_count}));
    }
    if !direct_only && !transfers.is_empty() {
        if cookie.is_empty() {
            return Ok(json!({"state":"transferLogin","directCount":direct_count,"transferCount":transfer_count}));
        }
        let mut known_size = 0_u64;
        let mut all_sizes_known = true;
        for (_, files) in &transfers {
            for file in files {
                all_sizes_known &= file.size.is_some();
                known_size = known_size.saturating_add(file.size.unwrap_or(0));
            }
        }
        let transfer_bytes = all_sizes_known.then_some(known_size);
        let available = quark_available(&client, &cookie).await?;
        let quota = json!({"state":"quota","availableBytes":available,
            "transferBytes":transfer_bytes,"directCount":direct_count,"transferCount":transfer_count});
        if available.is_some_and(|space| space < known_size) {
            return Ok(quota);
        }
        // 转存会写进账号网盘：已关联账号时先确认还是同一个账号；只凭网页登录态
        // 取链时不重复读取本机关联记录。
        if !linked.is_empty() && key(&account(&state).await?) != key(&linked) {
            return Err("夸克账号已变更，请重新读取分享".into());
        }
        let temp = match temp_root(&client, &cookie).await {
            Err(error) if error == QUOTA => return Ok(quota),
            result => result?,
        };
        for (parent, pending) in transfers {
            let temp_name = format!("分享-{:016x}", rand::random::<u64>());
            let target = match create_dir(&client, &cookie, &temp, &temp_name).await {
                Err(error) if error == QUOTA => return Ok(quota),
                result => result?,
            };
            let fids = match save_batch(&client, &cookie, &preview, parent, &target, &pending).await
            {
                Err(error) if error == QUOTA => return Ok(quota),
                result => result?,
            };
            let links = match download_links(&client, &cookie, json!({"fids":fids})).await {
                Err(error) if error == FILE_LIMIT => return Ok(json!({"state":"quarkCopyLimited","directCount":direct_count})),
                result => result?,
            };
            downloads.extend(resolved_batch(&fids, &pending, &links, &cookie, true)?);
            for (file, fid) in pending.iter().zip(&fids) {
                copied.insert(file.path.clone(), quark_resume::CopyIdentity { id: fid.clone(), parent: target.clone() });
            }
            saved_copies.push(QuarkCopyBatch {
                parent: target,
                ids: fids,
            });
        }
    }

    let identity = quark_resume::binding(&preview, &downloads, copied);
    let id = engine::add_multi_bound(
        folder,
        Some(dir.to_string_lossy().into_owned()),
        downloads,
        state.clone(),
        Some(identity),
    )
    .await?;
    if cleanup && !id.is_empty() && !saved_copies.is_empty() {
        let files = selected
            .iter()
            .map(|i| {
                let file = &preview.files[*i];
                (file.path.clone(), file.size)
            })
            .collect();
        record_cleanup(
            &state,
            &id,
            Cleanup {
                account: key(&cookie),
                root,
                files,
                saved: CleanupCopies::Quark(saved_copies),
            },
        );
    }
    Ok(json!({"state":"ready","id":id,"skipped":if direct_only { transfer_count } else { 0 }}))
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Scratch(PathBuf);

    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    #[ignore = "requires real Ali and Quark share URLs and network access"]
    fn live_shares_preview_without_an_account() {
        let ali = std::env::var("SHANDIAN_LIVE_ALI_SHARE").expect("Ali share URL");
        let quark = std::env::var("SHANDIAN_LIVE_QUARK_SHARE").expect("Quark share URL");
        let scratch = Scratch(std::env::temp_dir().join(format!("sd-share-preview-{:032x}", rand::random::<u128>())));
        let unused = &scratch.0;
        std::fs::create_dir(unused).expect("new isolated test runtime directory");
        let state = AppState {
            engine: Mutex::new(engine::Engine::new(unused.join("engine"))),
            baidu: std::sync::Arc::new(crate::baidu::Downloads::new(unused)),
            tools: crate::tools::Tools::new(&unused.join("bin")),
            videos: std::sync::Arc::new(crate::videos::Videos::new(unused, unused)),
            settings: Mutex::new(crate::settings::Settings::default()),
            folders: crate::settings::Folders {
                downloads: unused.clone(), movie: unused.clone(), video: unused.clone(), other: unused.clone(),
            },
            base: unused.clone(),
            local: unused.clone(),
        };
        tauri::async_runtime::block_on(async {
            for (provider, share) in [("Ali", ali), ("Quark", quark)] {
                let result = tokio::time::timeout(Duration::from_secs(50), read_preview(&share, None, &state, None))
                    .await.expect("preview timed out").expect("preview without login");
                let ticket = result["ticket"].as_str().expect("preview ticket");
                let preview = previews().lock().unwrap().remove(ticket).expect("stored preview");
                assert!(preview.account.is_none());
                assert!(!preview.files.is_empty());
                println!("{provider}: app preview without login returned {} files", preview.files.len());
            }
        });
    }

    #[test]
    fn cleanup_waits_for_every_local_copy_to_match() {
        let root =
            std::env::temp_dir().join(format!("sd-cleanup-fixture-{:016x}", rand::random::<u64>()));
        std::fs::create_dir(&root).unwrap();
        let file = root.join("copy.txt");
        let mut job = Cleanup {
            account: [0; 32],
            root: root.clone(),
            files: vec![("copy.txt".into(), Some(3))],
            saved: CleanupCopies::Quark(Vec::new()),
        };
        assert!(!cleanup_sizes_match(&job));
        std::fs::write(&file, b"ab").unwrap();
        assert!(!cleanup_sizes_match(&job));
        std::fs::write(&file, b"abc").unwrap();
        assert!(cleanup_sizes_match(&job));
        job.files.push(("unverified.txt".into(), None));
        assert!(!cleanup_sizes_match(&job));
        std::fs::remove_file(file).unwrap();
        std::fs::remove_dir(root).unwrap();
    }

    #[test]
    #[ignore = "requires an authorized Alipan share, local session, and real download kernel"]
    fn live_ali_share_downloads_a_small_file_and_verifies_the_copy() {
        let share = std::env::var("SHANDIAN_LIVE_ALI_SHARE").expect("share URL");
        let credential = PathBuf::from(
            std::env::var_os("SHANDIAN_LIVE_ALI_SESSION").expect("existing encrypted session"),
        );
        let root = PathBuf::from(
            std::env::var_os("SHANDIAN_LIVE_ALI_OUTPUT").expect("isolated output directory"),
        );
        let isolated = root.join("runtime");
        let local = isolated.join("local");
        let base = isolated.join("base");
        let downloads = root.join("downloads");
        std::fs::create_dir(&isolated).expect("new isolated test runtime directory");
        let _scratch = Scratch(isolated.clone());
        std::fs::create_dir_all(local.join("auth")).unwrap();
        std::fs::copy(credential, local.join("auth/alipan-share.json")).unwrap();
        std::fs::create_dir(&downloads).unwrap();
        let folders = crate::settings::Folders {
            downloads: downloads.clone(),
            movie: downloads.clone(),
            video: downloads.clone(),
            other: downloads.clone(),
        };
        let state = AppState {
            engine: Mutex::new(engine::Engine::new(local.join("engine"))),
            baidu: std::sync::Arc::new(crate::baidu::Downloads::new(&local)),
            tools: crate::tools::Tools::new(&local.join("bin")),
            videos: std::sync::Arc::new(crate::videos::Videos::new(&base, &local)),
            settings: Mutex::new(crate::settings::Settings::default()),
            folders,
            base,
            local,
        };
        tauri::async_runtime::block_on(async {
            let result = read_preview(&share, None, &state, None)
                .await
                .expect("read real share through application preview");
            let ticket = result["ticket"].as_str().expect("real preview ticket");
            let mut preview = previews()
                .lock()
                .unwrap()
                .remove(ticket)
                .expect("preview still open");
            assert!(preview.is_ali);
            let (selected, expected) = preview
                .files
                .iter()
                .enumerate()
                .filter_map(|(i, file)| {
                    file.size
                        .filter(|&size| size > 0 && size <= 512 * 1024)
                        .map(|size| (i, size))
                })
                .min_by_key(|(_, size)| *size)
                .expect("a non-empty file no larger than 512 KiB");
            println!(
                "Previewed {} files; selected one file with {} bytes",
                preview.files.len(),
                expected
            );
            let client = client().unwrap();
            let checkpoint = root.join("retry-copy.json");
            if let Ok(bytes) = std::fs::read(&checkpoint) {
                let previous: Value =
                    serde_json::from_slice(&bytes).expect("valid test checkpoint");
                assert_eq!(previous["account"], json!(crate::alipan_share::account(&state).await.unwrap().fingerprint()));
                assert_eq!(previous["source"], preview.files[selected].id);
                preview.ali_copies.insert(
                    selected,
                    serde_json::from_value(previous["copy"].clone())
                        .expect("previous confirmed copy"),
                );
            }
            let prepared =
                prepare_ali_downloads(&client, &state, &mut preview, &[selected], false).await;
            if let Some(copy) = preview.ali_copies.get(&selected) {
                std::fs::write(
                    &checkpoint,
                    serde_json::to_vec(&json!({
                        "account":preview.account,"source":preview.files[selected].id,"copy":copy
                    }))
                    .unwrap(),
                )
                .unwrap();
            }
            let prepared = prepared.expect("prepare actual share download");
            let AliPrepared::Ready { files, skipped: 0 } = prepared else {
                panic!("actual share did not resolve to a download");
            };
            assert_eq!(files.len(), 1);
            let copy = preview
                .ali_copies
                .get(&selected)
                .expect("this share must exercise the transfer fallback");
            let account = crate::alipan_share::account(&state)
                .await
                .expect("owning account after transfer");
            let (copy_size, hash) = copy
                .test_checksum(&client, &account)
                .await
                .expect("actual Alipan copy metadata and checksum");
            assert_eq!(copy_size, expected);
            println!("Transferred one selected file and resolved its signed download URL");
            let (port, token) = state
                .engine
                .lock()
                .unwrap()
                .spawn()
                .expect("start isolated real kernel");
            let api = crate::api::Api::new(port, token);
            let deadline = Instant::now() + Duration::from_secs(30);
            while api.info().await.is_err() {
                assert!(Instant::now() < deadline, "isolated kernel did not start");
                tokio::time::sleep(Duration::from_millis(200)).await;
            }
            let folder = "Aliyun-live-QA";
            let id = api
                .add_multi(folder, &downloads.to_string_lossy(), &files)
                .await
                .map_err(|_| "kernel rejected live download")
                .unwrap();
            let deadline = Instant::now() + Duration::from_secs(75);
            loop {
                if let Some(task) = api
                    .list_tasks()
                    .await
                    .map_err(|_| "kernel task list unavailable")
                    .unwrap()
                    .into_iter()
                    .find(|task| task.id == id)
                {
                    assert_ne!(
                        task.status, "error",
                        "isolated kernel reported a failed download"
                    );
                    if task.status == "done" {
                        break;
                    }
                }
                assert!(
                    Instant::now() < deadline,
                    "real file did not finish downloading"
                );
                tokio::time::sleep(Duration::from_millis(350)).await;
            }
            let path = downloads.join(folder).join(&files[0].name);
            let written = std::fs::read(&path).expect("downloaded file on disk");
            assert_eq!(written.len() as u64, expected);
            let digest = std::process::Command::new("certutil.exe")
                .arg("-hashfile")
                .arg(&path)
                .arg("SHA1")
                .output()
                .expect("Windows file checksum utility");
            assert!(digest.status.success(), "Windows file checksum failed");
            let actual = String::from_utf8_lossy(&digest.stdout)
                .lines()
                .map(|line| line.replace(' ', ""))
                .find(|line| line.len() == 40 && line.bytes().all(|b| b.is_ascii_hexdigit()))
                .expect("SHA-1 output");
            assert!(
                actual.eq_ignore_ascii_case(&hash),
                "downloaded bytes differ from Aliyun copy checksum"
            );
            println!(
                "Real kernel task completed; {} bytes on disk; SHA-1 matches Aliyun metadata",
                written.len()
            );
            std::fs::remove_file(checkpoint).unwrap();
        });
    }

    #[test]
    fn quark_capacity_preserves_zero_and_missing_values() {
        assert_eq!(
            quark_remaining_bytes(&json!({"total_capacity":"100","use_capacity":100})),
            Some(0)
        );
        assert_eq!(
            quark_remaining_bytes(&json!({"total_capacity":100,"use_capacity":30})),
            Some(70)
        );
        assert_eq!(quark_remaining_bytes(&json!({"total_capacity":100})), None);
    }

    #[test]
    fn quark_account_fingerprint_ignores_the_rotating_cookie() {
        let cookie = "__pus=pus; __puus=first; __pus_session=session";
        let rotated = "__pus=pus; __puus=second; __pus_session=session";
        assert_eq!(key(cookie), key(rotated));
        assert_ne!(key(cookie), key("__pus=other; __puus=first; __pus_session=session"));
        assert_ne!(key("cookie-without-tokens"), key(cookie));
    }

    #[test]
    fn quark_keeps_the_freshest_rotating_cookie() {
        let mut headers = reqwest::header::HeaderMap::new();
        for value in [
            "__puus=fresh; domain=.quark.cn; path=/; HttpOnly",
            "__pus=other; domain=.quark.cn; path=/; HttpOnly",
        ] {
            headers.append(
                reqwest::header::SET_COOKIE,
                reqwest::header::HeaderValue::from_static(value),
            );
        }
        assert_eq!(
            rotated_cookie("__pus=pus; __puus=stale", &headers).as_deref(),
            Some("__pus=pus; __puus=fresh")
        );
        // 只换发一次，值没变就不必重写本机关联记录。
        assert_eq!(rotated_cookie("__pus=pus; __puus=fresh", &headers), None);
        assert_eq!(
            rotated_cookie("__pus=pus", &headers).as_deref(),
            Some("__pus=pus; __puus=fresh")
        );
        assert_eq!(rotated_cookie("", &headers).as_deref(), Some("__puus=fresh"));
        assert_eq!(rotated_cookie("__pus=pus", &reqwest::header::HeaderMap::new()), None);
        assert_eq!(token("__pus=pus; __puus=one", "__puus"), Some("one"));
        assert_eq!(token("__pus=pus", "__puus"), None);
    }

    /// 手工验收用：给一份真实分享的 stoken/fid 和本机关联账号的 Cookie，检查两条
    /// 取链通道是否返回地址。只打印数量，不打印 Cookie 和下载地址。
    #[test]
    #[ignore = "manual live check: needs SHANDIAN_LIVE_QUARK_* from a real share"]
    fn live_quark_download_channels_return_links() {
        let cookie = std::env::var("SHANDIAN_LIVE_QUARK_COOKIE").unwrap_or_default();
        let body = json!({
            "fids": [std::env::var("SHANDIAN_LIVE_QUARK_FID").unwrap()],
            "fids_token": [std::env::var("SHANDIAN_LIVE_QUARK_FID_TOKEN").unwrap()],
            "pwd_id": std::env::var("SHANDIAN_LIVE_QUARK_SHARE").unwrap(),
            "stoken": std::env::var("SHANDIAN_LIVE_QUARK_STOKEN").unwrap(),
        });
        let client = client().unwrap();
        tauri::async_runtime::block_on(async {
            let count = |result: Result<Value, String>| match result {
                Ok(value) => format!("{} 条地址", value.as_array().map_or(0, Vec::len)),
                Err(error) => error,
            };
            println!(
                "desktop: {}",
                count(request(&client, &cookie, "file/download", &[], Some(body.clone())).await)
            );
            println!(
                "web:     {}",
                count(request_at(&client, WEB_API, &cookie, "file/download", &[], Some(body.clone())).await)
            );
            println!("links:   {}", count(download_links(&client, &cookie, body).await));
        });
    }

    /// 手工排查用：对一条真实的夸克多文件任务跑 renew，打印它到底因为什么失败。
    /// 需要 SHANDIAN_LIVE_QUARK_TASK / SHANDIAN_LIVE_ENGINE_PORT / _TOKEN / SHANDIAN_LIVE_LOCAL。
    #[test]
    #[ignore = "manual live check: needs a real engine task and copied account data"]
    fn live_quark_renew_reports_the_real_reason() {
        let task_id = std::env::var("SHANDIAN_LIVE_QUARK_TASK").expect("task id");
        let port: u16 = std::env::var("SHANDIAN_LIVE_ENGINE_PORT").expect("port").parse().expect("port number");
        let token = std::env::var("SHANDIAN_LIVE_ENGINE_TOKEN").expect("engine token");
        let local = PathBuf::from(std::env::var("SHANDIAN_LIVE_LOCAL").expect("copied local dir"));
        let state = AppState {
            engine: Mutex::new(engine::Engine::new(local.join("engine"))),
            baidu: std::sync::Arc::new(crate::baidu::Downloads::new(&local)),
            tools: crate::tools::Tools::new(&local.join("bin")),
            videos: std::sync::Arc::new(crate::videos::Videos::new(&local, &local)),
            settings: Mutex::new(crate::settings::Settings::default()),
            folders: crate::settings::Folders {
                downloads: local.clone(), movie: local.clone(), video: local.clone(), other: local.clone(),
            },
            base: local.clone(),
            local: local.clone(),
        };
        let api = crate::api::Api::new(port, token);
        tauri::async_runtime::block_on(async {
            let tasks = api.list_tasks().await.expect("engine task list");
            let task = tasks.into_iter().find(|task| task.id == task_id).expect("task");
            println!("task status={} bound={}", task.status, quark_resume::is_bound(&task));
            println!("stats: {:?}", api.stats(&task_id).await.map(|stats| stats["files"].as_array().map(Vec::len)));
            println!("cookie: {:?}", cloud::quark_share_cookie(&state).await.map(|cookie| cookie.len()));
            match quark_resume::renew(&api, &task, &state, true).await {
                Ok(Some(updates)) => println!("renew ok: {} links", updates.len()),
                Ok(None) => println!("renew: 无需换链"),
                Err(error) => println!("renew error: {error}"),
            }
        });
    }

    /// 手工验收「继续下载」整条链路：先下一小段 → 地址失效 → 换新地址 → 从原有进度接着下。
    /// 需要 SHANDIAN_LIVE_* 环境变量（分享、fid、引擎、Cookie、下载目录）。
    #[test]
    #[ignore = "manual live check: creates a real task in the running engine"]
    fn live_resume_keeps_progress_after_link_refresh() {
        let share = std::env::var("SHANDIAN_LIVE_QUARK_SHARE").expect("share");
        let stoken = std::env::var("SHANDIAN_LIVE_QUARK_STOKEN").expect("stoken");
        let fid = std::env::var("SHANDIAN_LIVE_QUARK_FID").expect("fid");
        let fid_token = std::env::var("SHANDIAN_LIVE_QUARK_FID_TOKEN").expect("fid token");
        let cookie = std::env::var("SHANDIAN_LIVE_QUARK_COOKIE").expect("cookie");
        let name = std::env::var("SHANDIAN_LIVE_QUARK_NAME").expect("name");
        let port: u16 = std::env::var("SHANDIAN_LIVE_ENGINE_PORT").expect("port").parse().expect("port");
        let token = std::env::var("SHANDIAN_LIVE_ENGINE_TOKEN").expect("engine token");
        let dir = std::env::var("SHANDIAN_LIVE_DOWNLOAD_DIR").expect("download dir");
        let api = crate::api::Api::new(port, token);
        let client = client().unwrap();
        let name = name.clone();
        let body = json!({"fids":[fid],"fids_token":[fid_token],"pwd_id":share,"stoken":stoken});
        let header = vec![
            ("Cookie".to_string(), cookie.clone()),
            ("Referer".to_string(), REFERER.to_string()),
            ("User-Agent".to_string(), UA.to_string()),
        ];
        tauri::async_runtime::block_on(async {
            let first = fetch_link(&client, &cookie, &body, &name, &header).await.expect("first link");
            let id = api.add_multi_labeled("resume-probe", &dir, &[first], None).await.expect("create task");
            println!("task {id}");
            let mut saved = 0;
            for _ in 0..60 {
                tokio::time::sleep(Duration::from_millis(800)).await;
                let stats = api.stats(&id).await.expect("stats");
                saved = stats["files"].as_array().and_then(|rows| rows.first())
                    .and_then(|row| row["downloaded"].as_u64()).unwrap_or(0);
                if saved >= 4 * 1024 * 1024 { break; }
            }
            assert!(saved >= 1024 * 1024, "没有下到可续传的进度：{saved}");
            api.pause(&id).await.expect("pause");
            println!("已下载 {saved} 字节后暂停");
            // 「继续下载」拿到新地址后要走的就是这一步：只换链接、保留分段进度。
            let second = fetch_link(&client, &cookie, &body, &name, &header).await.expect("second link");
            crate::cloud_resume::refresh(&api, &id, &[second]).await.expect("refresh");
            println!("换链完成，任务已恢复");
            let mut last = saved;
            for _ in 0..40 {
                tokio::time::sleep(Duration::from_millis(800)).await;
                let stats = api.stats(&id).await.expect("stats");
                let downloaded = stats["files"].as_array().and_then(|rows| rows.first())
                    .and_then(|row| row["downloaded"].as_u64()).unwrap_or(0);
                if downloaded > last + 1024 * 1024 {
                    println!("续传后进度 {last} → {downloaded} 字节");
                    last = downloaded;
                    break;
                }
                last = last.max(downloaded);
            }
            assert!(last > saved, "换链后没有继续下载：{saved} → {last}");
            println!("结果：从 {saved} 字节继续到 {last} 字节");
            api.pause(&id).await.ok();
            api.delete(&id, true).await.expect("delete task");
            let _ = std::fs::remove_dir_all(&dir);
        });
    }

    async fn fetch_link(client: &Client, cookie: &str, body: &Value, name: &str, header: &[(String, String)]) -> Result<MultiFile, String> {
        let rows = download_links(client, cookie, body.clone()).await?;
        let url = rows.as_array().and_then(|rows| rows.first()).and_then(|row| row["download_url"].as_str())
            .ok_or("没有取到地址")?;
        Ok(MultiFile { url: url.into(), name: name.to_owned(), headers: header.to_vec() })
    }

    #[test]
    fn quark_reports_the_operation_that_failed() {
        assert_eq!(
            parse_quark_reply("share/sharepage/save", StatusCode::OK, br#"{"code":32003}"#)
                .unwrap_err(),
            QUOTA
        );
        assert_eq!(
            parse_quark_reply("share/sharepage/save", StatusCode::OK, br#"{"code":32004}"#)
                .unwrap_err(),
            COPY_SIZE_LIMIT
        );
        let limit = parse_quark_reply(
            "file/download",
            StatusCode::OK,
            br#"{"code":23018,"message":"download file size limit"}"#,
        )
        .unwrap_err();
        assert_eq!(limit, FILE_LIMIT);
        let error = parse_quark_reply(
            "share/sharepage/save",
            StatusCode::FORBIDDEN,
            br#"{"code":10001,"message":"request refused"}"#,
        )
        .unwrap_err();
        assert!(error.contains("转存所选文件") && !error.contains("分享已失效"));
        assert_eq!(
            parse_quark_reply("file/download", StatusCode::UNAUTHORIZED, b"").unwrap_err(),
            LOGIN
        );
    }

    #[test]
    fn quark_splits_a_limited_batch_and_transfers_only_the_unresolved_file() {
        let allowed = File { id: "allowed".into(), parent: "folder".into(), token: "fixture".into(),
            path: "folder/a.txt".into(), name: "a.txt".into(), size: Some(10) };
        let blocked = File { id: "blocked".into(), path: "folder/b.txt".into(), name: "b.txt".into(), ..allowed.clone() };
        let missing = File { id: "missing".into(), token: String::new(), ..allowed.clone() };
        let mut attempts = Vec::new();
        let (direct, remaining) = tauri::async_runtime::block_on(resolve_quark_direct(
            &[&allowed, &blocked, &missing], "fixture", |ids, _| {
                let response = if ids == ["allowed"] {
                    Ok(json!([{"fid":"allowed","file_name":"a.txt","size":10,"download_url":"https://download.quark.cn/sample"}]))
                } else {
                    Err(FILE_LIMIT.into())
                };
                attempts.push(ids);
                std::future::ready(response)
            },
        )).unwrap();
        assert_eq!(attempts, [vec!["allowed", "blocked"], vec!["allowed"], vec!["blocked"]]);
        assert_eq!(direct.len(), 1);
        assert_eq!(direct[0].name, allowed.path);
        assert_eq!(remaining.iter().map(|file| file.id.as_str()).collect::<Vec<_>>(), ["missing", "blocked"]);
    }

    #[test]
    fn quark_handoff_keeps_only_unique_selected_files_from_trusted_hosts() {
        let file = |id: &str, path: &str| File { id: id.into(), parent: "folder".into(), token: "fixture".into(),
            path: path.into(), name: "file.bin".into(), size: Some(42) };
        let preview = Preview {at: Instant::now(), is_ali: false, account:None, share:"fixture".into(),
            passcode:String::new(), challenge:"fixture".into(), title:"fixture".into(), files:vec![file("first","a/file.bin"),file("second","b/file.bin")],
            ali_copies:HashMap::new(), browser_prepared:None};
        let accepted = prepared_quark_files(&preview, &[1], &json!({"cookie":"fixture","files":[
            {"id":"second","download_url":"https://dl.quark.cn/file","size":42},
            {"id":"first","download_url":"https://dl.quark.cn/other"}
        ]}));
        assert_eq!(accepted.len(),1);
        assert_eq!(accepted[&1].name,"b/file.bin");
        let rejected = prepared_quark_files(&preview, &[0,1], &json!({"cookie":"fixture","files":[
            {"id":"first","download_url":"https://dl.quark.cn/file"},
            {"id":"first","download_url":"https://dl.quark.cn/other"}
        ]}));
        assert!(rejected.is_empty());
    }

    #[test]
    fn quark_handoff_is_limited_to_selected_ids_on_quark_shares() {
        let value = json!({"url":"https://pan.quark.cn/s/fixture","ids":["a","b"],"files":[]});
        let (url, ticket) = prepare_quark_handoff(value).unwrap();
        let saved = quark_handoffs().lock().unwrap().remove(&ticket).unwrap();
        assert_eq!(saved.share, links::cloud_share_key(&url));
        assert_eq!(saved.ids, HashSet::from(["a".into(), "b".into()]));
        assert!(prepare_quark_handoff(json!({"url":"https://pan.quark.cn/s/fixture","ids":["a","a"]})).is_err());
        assert!(prepare_quark_handoff(json!({"url":"https://www.alipan.com/s/fixture","ids":["a"]})).is_err());
    }

    #[test]
    fn resolved_files_must_match_the_selected_copy() {
        let file = File {
            id: "selected".into(),
            parent: "parent".into(),
            token: "fixture-token".into(),
            path: "Examples/demo.txt".into(),
            name: "demo.txt".into(),
            size: Some(48),
        };
        let fids = ["temporary".to_owned()];
        let mut response = json!([{
            "fid": "temporary", "file_name": "demo.txt", "size": 48,
            "download_url": "https://fixture.quark.cn/demo.txt"
        }]);
        assert_eq!(
            resolved_batch(&fids, &[&file], &response, "fixture-cookie", true).unwrap()[0].name,
            file.path
        );
        for (field, wrong) in [
            ("download_url", json!("https://quark.cn.example/demo.txt")),
            ("size", json!(47)),
            ("file_name", json!("some-other-file.txt")),
            ("fid", json!("foreign-copy")),
        ] {
            let original = std::mem::replace(&mut response[0][field], wrong);
            assert!(resolved_batch(&fids, &[&file], &response, "fixture-cookie", true).is_err());
            response[0][field] = original;
        }
    }
}

fn cleanup_sizes_match(job: &Cleanup) -> bool {
    !job.files.is_empty()
        && job.files.iter().all(|(path, size)| {
            size.is_some_and(|size| {
                crate::video_files::regular(&job.root.join(path))
                    .is_ok_and(|metadata| metadata.len() == size)
            })
        })
}

async fn trash_quark_batch(
    client: &Client,
    cookie: &str,
    copy: &QuarkCopyBatch,
) -> Result<(), String> {
    let data = request(
        client,
        cookie,
        "file/sort",
        &[("pdir_fid", &copy.parent), ("_size", "100"), ("_page", "1")],
        None,
    )
    .await?;
    let entries = data["list"].as_array().ok_or("未能核实夸克转存目录")?;
    let ids: Vec<_> = copy
        .ids
        .iter()
        .filter(|id| {
            entries.iter().any(|file| {
                file["fid"] == id.as_str() && file["dir"] != true && file["file_type"] != 0
            })
        })
        .collect();
    if !ids.is_empty() {
        request(
            client,
            cookie,
            "file/delete",
            &[],
            Some(json!({"action_type":2,"filelist":ids,"exclude_fids":[]})),
        )
        .await?;
    }
    Ok(())
}

/// Reuse the task list already collected by the client. A failed or incomplete
/// task never touches a saved cloud copy.
pub(crate) fn reconcile(app: &AppHandle, tasks: &[Task]) {
    static LAST: Mutex<Option<Instant>> = Mutex::new(None);
    static RUNNING: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
    let state = app.state::<AppState>();
    if !state.local.join("state/cloud/share-cleanup").is_dir() {
        return;
    }
    let mut last = LAST.lock().unwrap();
    if last.is_some_and(|when| when.elapsed() < Duration::from_secs(15)) {
        return;
    }
    *last = Some(Instant::now());
    drop(last);
    let ready: Vec<_> = tasks
        .iter()
        .filter(|task| task.status == "done")
        .filter_map(|task| cleanup_file(&state, &task.id).filter(|file| file.is_file()))
        .collect();
    if ready.is_empty() {
        return;
    }
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        let Ok(_flight) = RUNNING.try_lock() else {
            return;
        };
        let state = app.state::<AppState>();
        let Ok(client) = client() else {
            return;
        };
        for path in ready {
            let Some(mut job) = std::fs::read(&path)
                .ok()
                .and_then(|bytes| serde_json::from_slice::<Cleanup>(&bytes).ok())
            else {
                continue;
            };
            if !cleanup_sizes_match(&job) {
                continue;
            }
            let finished = match &mut job.saved {
                CleanupCopies::Ali(copies) => {
                    let Ok(session) = crate::alipan_share::account(&state).await else {
                        continue;
                    };
                    if session.fingerprint() != job.account {
                        continue;
                    }
                    while let Some(copy) = copies.last() {
                        if copy.trash(&client, &session).await.is_err() {
                            break;
                        }
                        copies.pop();
                    }
                    copies.is_empty()
                }
                CleanupCopies::Quark(copies) => {
                    let Ok(cookie) = account(&state).await else {
                        continue;
                    };
                    if key(&cookie) != job.account {
                        continue;
                    }
                    while let Some(copy) = copies.last() {
                        if trash_quark_batch(&client, &cookie, copy).await.is_err() {
                            break;
                        }
                        copies.pop();
                    }
                    copies.is_empty()
                }
            };
            if finished {
                let _ = std::fs::remove_file(&path);
            } else {
                let _ = cloud::write_private_state(&path, &job);
            }
        }
    });
}
