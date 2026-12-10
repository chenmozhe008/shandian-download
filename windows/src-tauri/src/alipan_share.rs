//! Desktop authorization and share API for Aliyun Drive.
use crate::{api::{Api, MultiFile, Task}, AppState};
use reqwest::{Client, StatusCode, Url};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    path::PathBuf,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

const HOME: &str = "https://www.alipan.com/";
pub(crate) const LOGIN: &str = "阿里云盘登录已失效，请重新关联";
pub(crate) const RESUME_ACCOUNT: &str = "请使用创建该任务时的阿里云盘账号。已保留下载进度。";
pub(crate) const CODE: &str = "请填写正确的阿里云盘提取码";
pub(crate) const QUOTA: &str = "阿里云盘可用空间不足，无法转存所选文件";
pub(crate) const DOWNLOAD_DENIED: &str = "阿里云盘未提供分享直链";
const DOWNLOAD: &str = "/v2/file/get_share_link_download_url";

#[derive(Serialize, Deserialize)]
pub(crate) struct Session {
    access: String,
    identity: String,
    expires: u64,
    #[serde(default)]
    refresh: String,
}

static AUTH: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

impl Session {
    pub(crate) fn fingerprint(&self) -> [u8; 32] {
        Sha256::digest(self.identity.as_bytes()).into()
    }

    fn retain_local_refresh(mut self, previous: Option<Session>) -> Self {
        if self.refresh.is_empty() {
            if let Some(previous) = previous.filter(|session| session.identity == self.identity) {
                self.refresh = previous.refresh;
            }
        }
        self
    }
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

fn session_path(state: &AppState) -> PathBuf {
    state.local.join("auth/alipan-share.json")
}

fn read_account(state: &AppState) -> Result<Session, String> {
    let encrypted: Vec<u8> = std::fs::read(session_path(state))
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .ok_or(LOGIN)?;
    let bytes = crate::settings::protect_local_secret(encrypted, false).ok_or(LOGIN)?;
    serde_json::from_slice(&bytes).map_err(|_| LOGIN.into())
}

pub(crate) async fn associate(state: &AppState, fields: &Value) -> Result<(), String> {
    associate_with_refresh(state, fields, "").await
}

pub(crate) async fn associate_embedded(state: &AppState, fields: &Value) -> Result<(), String> {
    let refresh = valid_token(fields["refresh_token"].as_str()).unwrap_or_default();
    associate_with_refresh(state, fields, refresh).await
}

fn valid_token(token: Option<&str>) -> Option<&str> {
    token.filter(|token| {
        !token.is_empty() && token.len() <= 8192 && token.bytes().all(|b| b.is_ascii_graphic())
    })
}

async fn associate_with_refresh(
    state: &AppState,
    fields: &Value,
    refresh: &str,
) -> Result<(), String> {
    let session = read_browser_grant(fields, refresh).await?;
    let _lock = AUTH.lock().await;
    let session = session.retain_local_refresh(read_account(state).ok());
    save_account(state, &session)
}

async fn read_browser_grant(fields: &Value, refresh: &str) -> Result<Session, String> {
    let access = valid_token(fields["access_token"].as_str()).ok_or(LOGIN)?;
    let now = now();
    let expiry = fields["expires_at"]
        .as_str()
        .and_then(|expiry| expiry.parse::<u64>().ok());
    let expires = expiry.unwrap_or(now + 3600).min(now + 7200);
    if expires <= now {
        return Err(LOGIN.into());
    }
    let body = request(
        &super::cloud_share::client()?,
        "/v2/user/get",
        json!({}),
        Some(access),
        None,
    )
    .await?;
    let identity = body["user_id"]
        .as_str()
        .filter(|id| !id.is_empty())
        .ok_or(LOGIN)?;
    Ok(Session {
        access: access.into(),
        identity: identity.into(),
        expires,
        refresh: refresh.into(),
    })
}

pub(crate) async fn associate_resume(state: &AppState, fields: &Value, owner: &[u8; 32], commit: impl FnOnce(&Session) -> Result<(), String>) -> Result<(), String> {
    let session = read_browser_grant(fields, "").await?;
    if &session.fingerprint() != owner {
        return Err(RESUME_ACCOUNT.into());
    }
    let _lock = AUTH.lock().await;
    let session = session.retain_local_refresh(read_account(state).ok());
    commit(&session)
}

pub(crate) fn save_account(state: &AppState, session: &Session) -> Result<(), String> {
    let encoded = serde_json::to_vec(&session).map_err(|_| "无法保存阿里云盘授权")?;
    let protected =
        crate::settings::protect_local_secret(encoded, true).ok_or("无法保护阿里云盘授权")?;
    crate::cloud::write_private_state(&session_path(state), &protected)
}

pub(crate) async fn account(state: &AppState) -> Result<Session, String> {
    let session = read_account(state)?;
    if session.expires > now() {
        Ok(session)
    } else {
        refresh_account(state, &session).await
    }
}

pub(crate) async fn refresh_account(
    state: &AppState,
    previous: &Session,
) -> Result<Session, String> {
    let _lock = AUTH.lock().await;
    let mut session = read_account(state)?;
    if session.identity != previous.identity {
        return Err("阿里云盘账号已变更，请重新读取分享".into());
    }
    if session.access != previous.access && session.expires > now() {
        return Ok(session);
    }
    if session.refresh.is_empty() {
        return Err(LOGIN.into());
    }
    let response = super::cloud_share::client()?
        .post("https://auth.alipan.com/v2/account/token")
        .header("Referer", HOME)
        .json(&json!({"grant_type":"refresh_token", "refresh_token":session.refresh}))
        .send()
        .await
        .map_err(|_| "暂时无法续期阿里云盘登录")?;
    if !response.status().is_success() {
        return Err(if matches!(response.status().as_u16(), 400 | 401 | 403) {
            LOGIN
        } else {
            "阿里云盘登录续期暂不可用，请稍后重试"
        }
        .into());
    }
    let data: Value = response
        .json()
        .await
        .map_err(|_| "阿里云盘未返回有效的续期结果")?;
    if data["user_id"]
        .as_str()
        .is_some_and(|id| id != session.identity)
    {
        return Err("阿里云盘账号已变更，请重新读取分享".into());
    }
    session.access = valid_token(data["access_token"].as_str())
        .ok_or(LOGIN)?
        .into();
    if let Some(refresh) = valid_token(data["refresh_token"].as_str()) {
        session.refresh = refresh.into();
    }
    session.expires = now() + data["expires_in"].as_u64().unwrap_or(3600).min(7200);
    save_account(state, &session)?;
    Ok(session)
}

pub(crate) async fn request(
    client: &Client,
    route: &str,
    body: Value,
    access: Option<&str>,
    ticket: Option<&str>,
) -> Result<Value, String> {
    let mut req = client
        .post(format!("https://api.alipan.com{route}"))
        .header("Origin", "https://www.alipan.com")
        .header("Referer", HOME)
        .timeout(Duration::from_secs(14))
        .json(&body);
    if let Some(access) = access {
        req = req.bearer_auth(access);
    }
    if let Some(ticket) = ticket {
        req = req.header("X-Share-Token", ticket);
    }
    let mut response = req.send().await.map_err(|_| "暂时无法连接阿里云盘")?;
    let status = response.status();
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|_| "阿里云盘响应未读完")? {
        if bytes.len() + chunk.len() > 2 * 1024 * 1024 {
            return Err("阿里云盘文件列表太大".into());
        }
        bytes.extend_from_slice(&chunk);
    }
    parse_reply(route, status, access.is_some(), &bytes)
}

fn parse_reply(
    route: &str,
    status: StatusCode,
    signed_in: bool,
    bytes: &[u8],
) -> Result<Value, String> {
    if signed_in && status == StatusCode::UNAUTHORIZED {
        return Err(LOGIN.into());
    }
    if status == StatusCode::TOO_MANY_REQUESTS {
        return Err("阿里云盘请求过于频繁，请稍后重试".into());
    }
    let writes_to_drive = matches!(route, "/v2/file/copy" | "/adrive/v2/file/createWithFolders");
    if writes_to_drive && status == StatusCode::INSUFFICIENT_STORAGE {
        return Err(QUOTA.into());
    }
    let download_unavailable = route == DOWNLOAD && (matches!(status, StatusCode::FORBIDDEN | StatusCode::GONE)
        || !signed_in && status == StatusCode::UNAUTHORIZED);
    let data: Value = match serde_json::from_slice(bytes) {
        Ok(data) => data,
        Err(_) if download_unavailable => return Err(DOWNLOAD_DENIED.into()),
        Err(_) => return Err("阿里云盘未返回可读取的结果".into()),
    };
    let code = data["code"]
        .as_str()
        .or_else(|| data["Code"].as_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    if matches!(route, "/v2/file/get" | "/v2/recyclebin/trash")
        && status == StatusCode::NOT_FOUND
        && matches!(code.as_str(), "filenotfound" | "notfound.file" | "notfound")
    {
        return Ok(Value::Null);
    }
    let msg = data["message"]
        .as_str()
        .or_else(|| data["Message"].as_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    if signed_in && (code.starts_with("accesstoken") || code == "invalidtoken") {
        return Err(LOGIN.into());
    }
    if !status.is_success() || !code.is_empty() {
        if writes_to_drive
            && (matches!(
                code.as_str(),
                "quotaexhausted" | "exceedcapacityforbidden" | "drivespacenotenough"
            ) || msg.contains("空间不足")
                || msg.contains("容量不足")
                || msg.contains("insufficient storage"))
        {
            return Err(QUOTA.into());
        }
        if code.contains("sharepwd")
            || code.contains("invalidpassword")
            || msg.contains("提取码")
            || msg.contains("password")
        {
            return Err(CODE.into());
        }
        if download_unavailable
            || route == DOWNLOAD
                && (code.contains("notsaved")
                    || code.contains("savefirst")
                    || code.contains("shareneedsave"))
        {
            return Err(DOWNLOAD_DENIED.into());
        }
        if route == "/v2/file/copy" {
            return Err("阿里云盘未能转存所选文件，请在原分享检查转存权限和网盘空间".into());
        }
        if route == "/v2/file/get_download_url" && status == StatusCode::FORBIDDEN {
            return Err("阿里云盘拒绝下载已转存的副本，可到官方网盘检查文件权限".into());
        }
        return Err("阿里云盘未授权本次操作或分享已失效".into());
    }
    Ok(data)
}

pub(crate) fn trusted_download(raw: &str) -> bool {
    Url::parse(raw).is_ok_and(|url| {
        url.scheme() == "https"
            && url.port().is_none()
            && url.username().is_empty()
            && url.password().is_none()
            && url.host_str().is_some_and(|host| {
                [
                    "aliyundrive.net",
                    "aliyundrive.cloud",
                    "aliyundrive.com",
                    "alipan.com",
                    "aliyuncs.com",
                    "alicdn.com",
                    "aliyunpds.com",
                ]
                .iter()
                .any(|domain| host == *domain || host.ends_with(&format!(".{domain}")))
            })
    })
}

struct SignedFile {
    url: Url,
    user: String,
    file: String,
    expires: u64,
}

impl SignedFile {
    fn parse(raw: &str) -> Option<Self> {
        let url = Url::parse(raw).ok().filter(|_| trusted_download(raw))?;
        let mut user = None;
        let mut file = None;
        let mut expires = None;
        let mut date = None;
        let mut signed = false;
        for (key, value) in url.query_pairs() {
            let field = match key.as_ref() {
                "u" => &mut user,
                "f" => &mut file,
                "x-oss-expires" => &mut expires,
                "x-oss-date" => &mut date,
                "x-oss-signature" if !value.is_empty() => {
                    signed = true;
                    continue;
                }
                _ => continue,
            };
            if field.replace(value.into_owned()).is_some() {
                return None;
            }
        }
        let user = user.filter(|s| !s.is_empty())?;
        let file = file.filter(|s| s.len() == 40 && s.bytes().all(|b| b.is_ascii_hexdigit()))?;
        let expires = expires?.parse::<u64>().ok()?;
        let expires = match date {
            Some(d) if d.len() == 16 && d.is_ascii() && d.as_bytes()[8] == b'T' && d.ends_with('Z') => {
                let iso = format!("{}-{}-{}T{}:{}:{}Z", &d[..4], &d[4..6], &d[6..8], &d[9..11], &d[11..13], &d[13..15]);
                (crate::api::rfc3339_ms(&iso)? / 1000).checked_add(expires)?
            }
            Some(_) => return None,
            None => expires,
        };
        signed.then_some(Self { url, user, file, expires })
    }

    fn same_file(&self, other: &Self) -> bool {
        self.user == other.user && self.file == other.file && self.url.path() == other.url.path()
    }

    /// Ali can assign a new file ID when the same content is copied again.
    /// Comparing a copy requires the original OSS host and object key as well as the account.
    fn same_copy_object(&self, other: &Self) -> bool {
        self.user == other.user
            && self.url.host_str() == other.url.host_str()
            && self.url.host_str().is_some_and(|host| host.ends_with(".aliyundrive.net"))
            && self.url.path() != "/" && self.url.path() == other.url.path()
    }
}

const RESUME_NOT_FOUND: &str = "当前阿里云盘中找不到原文件，请打开原文件所在的网盘文件夹。已保留下载进度。";

pub(crate) fn signed_file_id(url: &str) -> Option<String> {
    Some(SignedFile::parse(url)?.file)
}

pub(crate) fn is_multi_task(task: &Task) -> bool {
    task.url().starts_with("shandian-multi:")
        && task.kind.clone().or_else(|| crate::cloud_resume::kind(task)).as_deref() == Some("阿里云盘")
}

pub(crate) fn resume_owner(task: &Task, stats: &Value) -> Option<[u8; 32]> {
    let meta = task.meta.as_ref()?;
    let files = meta.req.as_ref()?.extra["files"].as_array()?;
    let rows = stats["files"].as_array().filter(|rows| rows.len() == files.len())?;
    let selection = meta.opts.as_ref().map(|opts| opts.select_files.as_slice()).unwrap_or_default();
    let mut owner = None;
    for (index, (file, row)) in files.iter().zip(rows).enumerate() {
        if row["status"] == "done" || (!selection.is_empty() && !selection.contains(&index)) {
            continue;
        }
        let signed = SignedFile::parse(file["url"].as_str()?)?;
        let candidate: [u8; 32] = Sha256::digest(signed.user.as_bytes()).into();
        if owner.is_some_and(|previous| previous != candidate) {
            return None;
        }
        owner = Some(candidate);
    }
    owner
}

async fn resume_copy(client: &Client, session: &Session, drives: &[&str], id: &str, size: u64) -> Result<Option<SavedCopy>, String> {
    for drive in drives {
        let file = request(client, "/v2/file/get", json!({"drive_id":drive,"file_id":id}), Some(&session.access), None).await?;
        if file["drive_id"].as_str() == Some(*drive) && file["file_id"].as_str() == Some(id)
            && file["type"] == "file" && file["trashed"] != true && file["size"].as_u64() == Some(size) {
            return Ok(Some(SavedCopy { drive: (*drive).into(), id: id.into(), parent: String::new() }));
        }
    }
    Ok(None)
}

fn find_resume_alias(tasks: &[Task], current: &str, name: &str, size: u64, original: &SignedFile) -> Option<SignedFile> {
    tasks.iter().filter(|task| task.id != current && is_multi_task(task)).filter_map(|task| {
        let meta = task.meta.as_ref()?;
        let resource = meta.res.as_ref()?;
        let files = meta.req.as_ref()?.extra["files"].as_array()?;
        if files.len() != resource.files.len() { return None; }
        files.iter().zip(&resource.files).find_map(|(entry, file)| {
            if entry["name"].as_str() != Some(name) || file.size != size { return None; }
            let alias = SignedFile::parse(entry["url"].as_str()?)?;
            (alias.file != original.file && original.same_copy_object(&alias)).then_some(alias)
        })
    }).max_by_key(|alias| alias.expires)
}

async fn retained_prefix(task: &Task, name: &str, size: u64, downloaded: u64) -> Result<Vec<u8>, String> {
    if downloaded == 0 { return Ok(Vec::new()); }
    let safe_part = |path: &std::path::Path| {
        !path.as_os_str().is_empty() && !path.to_string_lossy().contains(':')
            && path.components().all(|part| matches!(part, std::path::Component::Normal(_)))
    };
    let dir = task.saved_dir().filter(|path| path.is_absolute()).ok_or("找不到原任务保存目录，已保留下载进度")?;
    let folder = task.meta.as_ref().and_then(|meta| meta.res.as_ref()).map(|res| res.name.as_str())
        .filter(|name| safe_part(std::path::Path::new(name))).ok_or("无法确认原任务目录，已保留下载进度")?;
    let relative = std::path::Path::new(name);
    if !safe_part(relative) { return Err("无法确认原文件路径，已保留下载进度".into()); }
    let path = dir.join(folder).join(relative);
    tauri::async_runtime::spawn_blocking(move || {
        use std::io::Read;
        let error = "无法验证本机已下载的字节，已保留下载进度";
        let mut prefix = vec![0; downloaded.min(32 * 1024) as usize];
        let mut file = std::fs::File::open(path).map_err(|_| error)?;
        let metadata = file.metadata().map_err(|_| error)?;
        if !metadata.is_file() || metadata.len() > size || metadata.len() < prefix.len() as u64 { return Err(error); }
        file.read_exact(&mut prefix).map_err(|_| error)?;
        if prefix.iter().all(|byte| *byte == 0) { return Err(error); }
        Ok(prefix)
    }).await.map_err(|_| "无法读取原任务文件，已保留下载进度".to_owned())?.map_err(str::to_owned)
}

async fn verify_resume_range(client: &Client, url: &str, size: u64, prefix: &[u8]) -> Result<(), String> {
    let end = prefix.len().max(1) - 1;
    let mut probe = client.get(url).header(reqwest::header::REFERER, HOME)
        .header(reqwest::header::RANGE, format!("bytes=0-{end}"))
        .send().await.map_err(|_| "阿里云盘新地址暂时无法访问，已保留下载进度")?;
    let expected = format!("bytes 0-{end}/{size}");
    if probe.status() != StatusCode::PARTIAL_CONTENT
        || probe.headers().get(reqwest::header::CONTENT_RANGE).and_then(|value| value.to_str().ok()) != Some(expected.as_str()) {
        return Err("新地址的文件大小不一致或无法断点续传，已保留下载进度".into());
    }
    let mut remaining = prefix;
    while !remaining.is_empty() {
        let chunk = probe.chunk().await.map_err(|_| "阿里云盘原文件校验未完成，已保留下载进度")?
            .ok_or("阿里云盘新地址未返回完整的校验字节，已保留下载进度")?;
        remaining = remaining.strip_prefix(chunk.as_ref()).ok_or("网盘副本与本机已下载字节不一致，已保留原进度")?;
    }
    Ok(())
}

/// The expired OSS URL still identifies the account and file. Resolve that same
/// file using the account's drive IDs, then let the kernel keep its original ranges.
pub(crate) async fn renew_multi(
    api: &Api, task: &Task, state: &AppState, force: bool,
    on_renew: impl FnOnce(),
) -> Result<Option<Vec<MultiFile>>, String> {
    let meta = task.meta.as_ref().ok_or("缺少原任务的文件信息")?;
    let files = meta.req.as_ref().and_then(|req| req.extra["files"].as_array()).ok_or("缺少原任务的文件信息")?;
    let stats = api.stats(&task.id).await.map_err(|_| "暂时无法读取原任务的分段进度")?;
    let stats = stats["files"].as_array().filter(|rows| rows.len() == files.len()).ok_or("原任务分段记录不可用，已保留下载进度")?;
    let resources = meta.res.as_ref().filter(|res| res.files.len() == files.len()).ok_or("缺少原任务的文件信息")?;
    let selected = meta.opts.as_ref().map(|opts| opts.select_files.as_slice()).unwrap_or_default();
    let unfinished: Vec<_> = files.iter().zip(stats).enumerate()
        .filter(|(index, (_, row))| (selected.is_empty() || selected.contains(index)) && row["status"] != "done")
        .map(|(index, (file, row))| (file, row, &resources.files[index], SignedFile::parse(file["url"].as_str().unwrap_or_default())))
        .collect();
    let renew_before = now() + 60;
    let refresh_needed = unfinished.iter().any(|(_, row, _, link)| {
        link.as_ref().is_some_and(|link| link.expires <= renew_before)
            || (row["status"] == "error" && ["401", "403", "404", "410"].iter().any(|status| {
                ["error", "lastError"].iter().any(|key| row[*key].as_str().is_some_and(|error| {
                    error.split(|c: char| !c.is_ascii_alphanumeric()).any(|word| word == *status)
                }))
            }))
    });
    if unfinished.is_empty() || (!force && !refresh_needed) {
        return Ok(None);
    }

    let client = crate::cloud_share::client()?;
    let session = account(state).await?;
    if unfinished.iter().any(|(_, _, _, link)| link.as_ref().is_some_and(|link| link.user != session.identity)) {
        return Err(RESUME_ACCOUNT.into());
    }
    if unfinished.iter().any(|(_, _, _, link)| link.is_none()) {
        return Err(RESUME_NOT_FOUND.into());
    }
    on_renew();
    let user = request(&client, "/v2/user/get", json!({}), Some(&session.access), None).await?;
    if user["user_id"].as_str() != Some(session.identity.as_str()) {
        return Err(LOGIN.into());
    }
    let mut drives = Vec::new();
    for field in ["resource_drive_id", "default_drive_id", "backup_drive_id"] {
        if let Some(drive) = user[field].as_str().filter(|drive| !drive.is_empty() && !drives.contains(drive)) {
            drives.push(drive);
        }
    }

    let mut updates = Vec::with_capacity(unfinished.len());
    let mut related_tasks = None;
    for (entry, stats, resource, old) in unfinished {
        let old = old.ok_or(RESUME_NOT_FOUND)?;
        let name = entry["name"].as_str().filter(|name| !name.is_empty()).ok_or("缺少原任务的文件名")?;
        let size = stats["size"].as_u64().filter(|size| *size > 0).ok_or("缺少原文件大小，已保留下载进度")?;
        if stats["name"].as_str() != Some(resource.name.as_str()) || resource.size != size {
            return Err("原文件与分段记录不匹配，已保留下载进度".into());
        }
        let file = if let Some(saved) = resume_copy(&client, &session, &drives, &old.file, size).await? {
            let file = saved.resolve(&client, &session, name).await?;
            if !SignedFile::parse(&file.url).is_some_and(|fresh| fresh.expires > now() + 60 && old.same_file(&fresh)) {
                return Err("阿里云盘的新地址与原文件不匹配，已保留下载进度".into());
            }
            verify_resume_range(&client, &file.url, size, &[]).await?;
            file
        } else {
            if related_tasks.is_none() {
                related_tasks = Some(api.list_tasks().await.map_err(|_| "暂时无法核对已有网盘任务，已保留下载进度")?);
            }
            let alias = find_resume_alias(related_tasks.as_deref().unwrap_or_default(), &task.id, name, size, &old)
                .ok_or(RESUME_NOT_FOUND)?;
            let prefix = retained_prefix(task, name, size, stats["downloaded"].as_u64().ok_or("无法读取原任务进度")?).await?;
            if alias.expires > now() + 60 && verify_resume_range(&client, alias.url.as_str(), size, &prefix).await.is_ok() {
                download_file(alias.url.as_str(), name)
            } else {
                let saved = resume_copy(&client, &session, &drives, &alias.file, size).await?.ok_or(RESUME_NOT_FOUND)?;
                let file = saved.resolve(&client, &session, name).await?;
                if !SignedFile::parse(&file.url).is_some_and(|fresh| fresh.expires > now() + 60 && alias.same_file(&fresh) && old.same_copy_object(&fresh)) {
                    return Err("阿里云盘副本地址与原文件不匹配，已保留下载进度".into());
                }
                verify_resume_range(&client, &file.url, size, &prefix).await?;
                file
            }
        };
        updates.push(file);
    }
    if account(state).await?.fingerprint() != session.fingerprint() {
        return Err("续传期间阿里云盘账号已切换，已保留下载进度".into());
    }
    Ok(Some(updates))
}

pub(crate) async fn resolve(
    client: &Client,
    session: Option<&Session>,
    share: &str,
    ticket: &str,
    id: &str,
    name: &str,
) -> Result<MultiFile, String> {
    let data = request(
        client,
        DOWNLOAD,
        json!({"share_id":share,"file_id":id}),
        session.map(|session| session.access.as_str()),
        Some(ticket),
    )
    .await?;
    download_entry(&data, name, DOWNLOAD_DENIED)
}

pub(crate) struct TransferFolder {
    drive: String,
    parent: String,
}

#[derive(Serialize, Deserialize)]
pub(crate) struct SavedCopy {
    drive: String,
    id: String,
    parent: String,
}

const COPY_LINK_FAILED: &str = "已转存到阿里云盘，暂时无法取得副本下载地址";

pub(crate) struct TransferSpace {
    drive: String,
    pub(crate) available: Option<u64>,
}

fn available_bytes(data: &Value) -> Option<u64> {
    let number = |key: &str| {
        data[key]
            .as_u64()
            .or_else(|| data[key].as_str()?.parse::<u64>().ok())
    };
    Some(number("total_size")?.saturating_sub(number("used_size")?))
}

impl TransferSpace {
    pub(crate) async fn load(client: &Client, session: &Session) -> Result<Self, String> {
        let account = request(
            client,
            "/v2/user/get",
            json!({}),
            Some(&session.access),
            None,
        )
        .await?;
        let drive = account["resource_drive_id"]
            .as_str()
            .filter(|id| !id.is_empty())
            .or_else(|| {
                account["default_drive_id"]
                    .as_str()
                    .filter(|id| !id.is_empty())
            })
            .ok_or("阿里云盘没有返回可用于转存的网盘空间")?;
        let drive = drive.to_owned();
        let quota = request(
            client,
            "/v2/drive/get",
            json!({"drive_id":drive}),
            Some(&session.access),
            None,
        )
        .await;
        let available = match quota {
            Ok(info) => available_bytes(&info),
            Err(error) if error == LOGIN => return Err(error),
            Err(_) => None,
        };
        Ok(Self { drive, available })
    }

    pub(crate) async fn create(
        self,
        client: &Client,
        session: &Session,
    ) -> Result<TransferFolder, String> {
        let folder = request(
            client,
            "/adrive/v2/file/createWithFolders",
            json!({
                "drive_id": self.drive, "parent_file_id": "root", "type": "folder",
                "name": format!("闪电下载-转存-{:016x}", rand::random::<u64>()),
                "check_name_mode": "refuse"
            }),
            Some(&session.access),
            None,
        )
        .await?;
        let parent = folder["file_id"]
            .as_str()
            .filter(|id| !id.is_empty() && *id != "root")
            .ok_or("阿里云盘未能创建转存文件夹")?;
        Ok(TransferFolder {
            drive: self.drive,
            parent: parent.into(),
        })
    }
}

impl TransferFolder {
    pub(crate) async fn copy(
        &self,
        client: &Client,
        session: &Session,
        share: &str,
        ticket: &str,
        id: &str,
    ) -> Result<SavedCopy, String> {
        let copy = request(
            client,
            "/v2/file/copy",
            json!({
                "share_id": share, "file_id": id, "to_drive_id": self.drive,
                "to_parent_file_id": self.parent, "auto_rename": true
            }),
            Some(&session.access),
            Some(ticket),
        )
        .await?;
        copy["file_id"]
            .as_str()
            .filter(|file| !file.is_empty() && *file != id)
            .map(|id| SavedCopy {
                drive: self.drive.clone(),
                id: id.to_owned(),
                parent: self.parent.clone(),
            })
            .ok_or_else(|| "阿里云盘未返回转存文件，可能需要在官方网盘确认".into())
    }
}

impl SavedCopy {
    pub(crate) async fn trash(&self, client: &Client, session: &Session) -> Result<(), String> {
        let fields = json!({"drive_id":self.drive,"file_id":self.id});
        let current = request(
            client,
            "/v2/file/get",
            fields.clone(),
            Some(&session.access),
            None,
        )
        .await?;
        if current["parent_file_id"].as_str() != Some(self.parent.as_str())
            || current["file_id"].as_str() != Some(self.id.as_str())
            || current["type"].as_str() != Some("file")
            || current["trashed"] == true
        {
            return Ok(());
        }
        request(
            client,
            "/v2/recyclebin/trash",
            fields,
            Some(&session.access),
            None,
        )
        .await?;
        Ok(())
    }
    #[cfg(test)]
    pub(crate) async fn test_checksum(
        &self,
        client: &Client,
        session: &Session,
    ) -> Result<(u64, String), String> {
        let file = request(
            client,
            "/v2/file/get",
            json!({"drive_id":self.drive,"file_id":self.id}),
            Some(&session.access),
            None,
        )
        .await?;
        if file["file_id"].as_str() != Some(self.id.as_str())
            || !file["content_hash_name"]
                .as_str()
                .is_some_and(|name| name.eq_ignore_ascii_case("sha1"))
        {
            return Err("副本身份或校验算法与预期不符".into());
        }
        let size = file["size"].as_u64().ok_or("副本未返回大小")?;
        let digest = file["content_hash"]
            .as_str()
            .filter(|value| value.len() == 40 && value.bytes().all(|b| b.is_ascii_hexdigit()))
            .ok_or("副本未返回有效的 SHA-1")?;
        Ok((size, digest.to_owned()))
    }

    pub(crate) async fn resolve(
        &self,
        client: &Client,
        session: &Session,
        name: &str,
    ) -> Result<MultiFile, String> {
        let file = request(
            client,
            "/v2/file/get_download_url",
            json!({
                "drive_id": self.drive, "file_id": self.id
            }),
            Some(&session.access),
            None,
        )
        .await?;
        if let Ok(download) = download_entry(&file, name, COPY_LINK_FAILED) {
            return Ok(download);
        }
        // The provider sometimes returns an empty JSON URL for a valid copy.
        // DownloadFile can issue a signed redirect under the same account.
        let response = client
            .get("https://api.alipan.com/v2/file/download")
            .query(&[
                ("drive_id", self.drive.as_str()),
                ("file_id", self.id.as_str()),
            ])
            .bearer_auth(&session.access)
            .header(reqwest::header::REFERER, HOME)
            .header(reqwest::header::RANGE, "bytes=0-0")
            .send()
            .await
            .map_err(|_| COPY_LINK_FAILED)?;
        let url = copy_download_redirect(response.status(), response.headers())?;
        Ok(download_file(url, name))
    }
}

fn copy_download_redirect(
    status: StatusCode,
    headers: &reqwest::header::HeaderMap,
) -> Result<&str, String> {
    if status == StatusCode::UNAUTHORIZED {
        return Err(LOGIN.into());
    }
    if status == StatusCode::FORBIDDEN {
        return Err("阿里云盘拒绝下载已转存的副本，可到官方网盘检查文件权限".into());
    }
    if !matches!(status.as_u16(), 301 | 302 | 303 | 307 | 308) {
        return Err(COPY_LINK_FAILED.into());
    }
    headers
        .get(reqwest::header::LOCATION)
        .and_then(|value| value.to_str().ok())
        .filter(|url| trusted_download(url))
        .ok_or_else(|| COPY_LINK_FAILED.into())
}

fn download_entry(data: &Value, name: &str, missing: &str) -> Result<MultiFile, String> {
    let url = ["download_url", "url"]
        .into_iter()
        .filter_map(|key| data[key].as_str())
        .find(|url| trusted_download(url))
        .ok_or(missing)?;
    Ok(download_file(url, name))
}

pub(crate) fn download_file(url: &str, name: &str) -> MultiFile {
    MultiFile {
        url: url.into(),
        name: name.into(),
        headers: vec![("Referer".into(), HOME.into())],
    }
}

#[cfg(test)]
mod tests {
    use super::{
        download_entry, parse_reply, trusted_download, Session, StatusCode, DOWNLOAD_DENIED, LOGIN,
    };

    #[test]
    fn browser_association_keeps_only_the_same_accounts_local_refresh() {
        let browser = || Session {
            access: "browser-access".into(), identity: "first-account".into(),
            expires: 200, refresh: String::new(),
        };
        let local = || Session {
            access: "local-access".into(), identity: "first-account".into(),
            expires: 100, refresh: "local-refresh".into(),
        };
        let linked = browser().retain_local_refresh(Some(local()));
        assert_eq!(linked.access, "browser-access");
        assert_eq!(linked.expires, 200);
        assert_eq!(linked.refresh, "local-refresh");

        let other = Session { identity: "second-account".into(), ..local() };
        assert!(browser().retain_local_refresh(Some(other)).refresh.is_empty());
        assert!(browser().retain_local_refresh(None).refresh.is_empty());

        let new_local = Session { refresh: "new-local-refresh".into(), ..local() };
        assert_eq!(new_local.retain_local_refresh(Some(local())).refresh, "new-local-refresh");
    }

    #[test]
    fn resume_only_accepts_the_same_signed_file_and_account() {
        use super::SignedFile;
        let id = "a".repeat(40);
        let base = format!("https://cdn.aliyundrive.net/file?u=fixture&f={id}&x-oss-signature=fixture");
        let old = SignedFile::parse(&format!("{base}&x-oss-expires=946684800")).unwrap();
        let fresh = format!("{base}&x-oss-date=20000101T000000Z&x-oss-expires=120");
        let new = SignedFile::parse(&fresh).unwrap();
        assert_eq!(old.expires, 946684800);
        assert_eq!(new.expires, 946684920);
        assert!(old.same_file(&new));
        assert!(!old.same_file(&SignedFile::parse(&fresh.replace("u=fixture", "u=other")).unwrap()));
        assert!(!old.same_file(&SignedFile::parse(&fresh.replace("/file?", "/another?")).unwrap()));
        assert!(SignedFile::parse(&format!("{fresh}&f={id}")).is_none());
        assert!(SignedFile::parse(&fresh.replace("aliyundrive.net", "aliyundrive.net.example")).is_none());
    }

    #[test]
    fn resume_finds_same_object_with_a_new_file_id_in_related_tasks() {
        use super::{find_resume_alias, SignedFile, Task};
        let signed = |host: &str, path: &str, user: &str, id: char, expires| {
            let file = id.to_string().repeat(40);
            format!("https://{host}/{path}?u={user}&f={file}&x-oss-signature=fixture&x-oss-expires={expires}")
        };
        let host = "cdn.aliyundrive.net";
        let old = SignedFile::parse(&signed(host, "object", "account", 'a', 1000)).unwrap();
        let task = |id: &str, size, url: String| serde_json::from_value::<Task>(serde_json::json!({
            "id": id,"meta":{"req":{"url":"shandian-multi:fixture", "extra":{"files":[{"name":"video.mp4","url":url}]}},
            "res":{"files":[{"name":"video.mp4","size":size}]}}
        })).unwrap();
        let candidates = [
            task("good", 42, signed(host, "object", "account", 'b', 2000)),
            task("wrong-path", 42, signed(host, "different", "account", 'c', 3000)),
            task("wrong-size", 10, signed(host, "object", "account", 'c', 3000)),
            task("wrong-account", 42, signed(host, "object", "other", 'c', 3000)),
            task("wrong-host", 42, signed("other.aliyundrive.net", "object", "account", 'c', 3000)),
        ];
        let alias = find_resume_alias(&candidates, "paused", "video.mp4", 42, &old).unwrap();
        assert_eq!(alias.file, "b".repeat(40));
        assert!(find_resume_alias(&candidates[1..], "paused", "video.mp4", 42, &old).is_none());
    }

    #[test]
    fn browser_reassociation_requires_one_owner_for_the_unfinished_selection() {
        let id = "a".repeat(40);
        let link = |owner| format!("https://cdn.aliyundrive.net/file?u={owner}&f={id}&x-oss-signature=fixture&x-oss-expires=946684800");
        let task = serde_json::from_value::<super::Task>(serde_json::json!({"id":"fixture","meta":{"req":{"url":"shandian-multi:fixture","extra":{"files":[
            {"url":link("old-account")},{"url":link("original")},{"url":link("original")}
        ]}}}})).unwrap();
        let mut stats = serde_json::json!({"files":[{"status":"done"},{"status":"wait"},{"status":"wait"}]});
        let expected: [u8; 32] = <sha2::Sha256 as sha2::Digest>::digest(b"original").into();
        assert_eq!(super::resume_owner(&task, &stats), Some(expected));
        stats["files"][0]["status"] = "wait".into();
        assert!(super::resume_owner(&task, &stats).is_none());
        assert!(super::resume_owner(&task, &serde_json::json!({"files":[]})).is_none());
    }

    #[test]
    fn copy_download_redirect_accepts_only_the_provider_and_respects_refusal() {
        let mut headers = reqwest::header::HeaderMap::new();
        headers.insert(
            reqwest::header::LOCATION,
            "https://fixture.aliyundrive.net/file".parse().unwrap(),
        );
        assert!(super::copy_download_redirect(StatusCode::FOUND, &headers).is_ok());
        assert!(super::copy_download_redirect(StatusCode::FORBIDDEN, &headers).is_err());
        assert!(super::copy_download_redirect(StatusCode::OK, &headers).is_err());
        headers.insert(
            reqwest::header::LOCATION,
            "https://aliyundrive.net.example/file".parse().unwrap(),
        );
        assert!(super::copy_download_redirect(StatusCode::FOUND, &headers).is_err());
    }

    #[test]
    fn transfer_quota_distinguishes_zero_from_unknown_and_refused_writes() {
        use super::{available_bytes, QUOTA};
        use serde_json::json;
        assert_eq!(
            available_bytes(&json!({"total_size":100,"used_size":"100"})),
            Some(0)
        );
        assert_eq!(
            available_bytes(&json!({"total_size":100,"used_size":40})),
            Some(60)
        );
        assert_eq!(
            available_bytes(&json!({"total_size":-1,"used_size":100})),
            None
        );
        assert_eq!(available_bytes(&json!({"total_size":100})), None);
        assert_eq!(
            parse_reply(
                "/v2/file/copy",
                StatusCode::FORBIDDEN,
                true,
                br#"{"Code":"ExceedCapacityForbidden"}"#
            )
            .unwrap_err(),
            QUOTA
        );
        assert_eq!(
            parse_reply(
                "/v2/file/copy",
                StatusCode::BAD_REQUEST,
                true,
                br#"{"code":"QuotaExhausted"}"#
            )
            .unwrap_err(),
            QUOTA
        );
        assert_ne!(
            parse_reply(
                "/v2/file/copy",
                StatusCode::FORBIDDEN,
                true,
                br#"{"code":"Forbidden"}"#
            )
            .unwrap_err(),
            QUOTA
        );
    }

    #[test]
    fn only_share_download_refusal_triggers_transfer() {
        let route = "/v2/file/get_share_link_download_url";
        for status in [StatusCode::GONE, StatusCode::FORBIDDEN] {
            let error = parse_reply(route, status, true, b"").unwrap_err();
            assert_eq!(error, DOWNLOAD_DENIED);
        }
        assert_ne!(
            parse_reply("/v2/file/copy", StatusCode::FORBIDDEN, true, b"{}").unwrap_err(),
            DOWNLOAD_DENIED
        );
        assert!(
            matches!(download_entry(&serde_json::json!({}), "demo.txt", DOWNLOAD_DENIED), Err(error) if error == DOWNLOAD_DENIED)
        );
        assert_eq!(
            parse_reply(route, StatusCode::UNAUTHORIZED, true, b"").unwrap_err(),
            LOGIN
        );
        assert_eq!(
            parse_reply(route, StatusCode::OK, true, b"").unwrap_err(),
            "阿里云盘未返回可读取的结果"
        );
    }
    #[test]
    fn only_provider_download_hosts_receive_links() {
        assert!(trusted_download("https://fixture.aliyundrive.net/demo.txt"));
        assert!(!trusted_download(
            "https://aliyundrive.net.example/demo.txt"
        ));
        assert!(!trusted_download(
            "https://fixture.aliyundrive.net@example.com/demo.txt"
        ));
    }
}
