use super::{account, client, download_links, request, resolved_file, string, File, Preview};
use crate::{api::{Api, MultiFile, Task}, cloud, settings::protect_local_secret, AppState};
use reqwest::{header, Client, StatusCode, Url};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{collections::{BTreeMap, HashMap}, path::PathBuf};

pub(crate) const LABEL: &str = "shandian.quarkResume";

#[derive(Serialize, Deserialize)]
pub(super) struct CopyIdentity { pub(super) id: String, pub(super) parent: String }

#[derive(Serialize, Deserialize)]
struct FileIdentity {
    id: String,
    parent: String,
    name: String,
    size: Option<u64>,
    copy: Option<CopyIdentity>,
}

#[derive(Serialize, Deserialize)]
pub(crate) struct Binding {
    share: String,
    passcode: String,
    files: BTreeMap<String, FileIdentity>,
}

pub(super) fn binding(preview: &Preview, downloads: &[MultiFile], mut copies: HashMap<String, CopyIdentity>) -> Binding {
    let files = preview.files.iter().filter(|file| downloads.iter().any(|download| download.name == file.path))
        .map(|file| (file.path.clone(), FileIdentity {
            id: file.id.clone(), parent: file.parent.clone(), name: file.name.clone(),
            size: file.size, copy: copies.remove(&file.path),
        })).collect();
    Binding { share: preview.share.clone(), passcode: preview.passcode.clone(), files }
}

fn path(state: &AppState, token: &str) -> Option<PathBuf> {
    (token.len() == 32 && token.bytes().all(|byte| byte.is_ascii_hexdigit())).then(|| {
        state.local.join("state/cloud/quark-resume").join(format!("{token}.json"))
    })
}

pub(crate) fn save(state: &AppState, binding: &Binding) -> Result<String, String> {
    let token = format!("{:032x}", rand::random::<u128>());
    let encoded = serde_json::to_vec(binding).map_err(|_| "无法保存夸克文件标识")?;
    let protected = protect_local_secret(encoded, true).ok_or("无法保护夸克续传记录")?;
    let file = path(state, &token).ok_or("夸克续传记录无效")?;
    cloud::write_private_state(&file, &protected)?;
    Ok(token)
}

fn task_token(task: &Task) -> Option<&str> {
    task.meta.as_ref()?.req.as_ref()?.labels.get(LABEL).map(String::as_str)
}

pub(crate) fn is_bound(task: &Task) -> bool {
    task_token(task).is_some()
        && task.url().starts_with("shandian-multi:")
        && crate::cloud_resume::kind(task).as_deref() == Some("夸克网盘")
}

fn read(state: &AppState, task: &Task) -> Result<Binding, String> {
    task_token(task).and_then(|token| path(state, token))
        .and_then(|file| std::fs::read(file).ok())
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .and_then(|bytes| protect_local_secret(bytes, false))
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .ok_or_else(|| "无法读取这条夸克任务的原文件记录，已保留进度。".into())
}

struct Wanted {
    file: File,
}

fn matches_file(row: &Value, file: &File) -> bool {
    row["fid"].as_str() == Some(file.id.as_str())
        && row["file_name"].as_str() == Some(file.name.as_str())
        && row["dir"] != true && row["file_type"] != 0
        && file.size.map_or(true, |size| row["size"].as_u64() == Some(size))
}

async fn resolve_group(client: &Client, cookie: &str, share: Option<(&str, &str)>, parent: &str, files: &mut [Wanted]) -> Result<Vec<MultiFile>, String> {
    let mut exact = HashMap::new();
    for page in 1..=20 {
        let page_number = page.to_string();
        let mut query = vec![("pdir_fid", parent), ("_page", page_number.as_str()), ("_size", "50")];
        let endpoint = if let Some((id, token)) = share {
            query.extend([("pwd_id", id), ("stoken", token)]);
            "share/sharepage/detail"
        } else { "file/sort" };
        let listing = request(client, cookie, endpoint, &query, None).await?;
        let rows = listing["list"].as_array().ok_or("夸克未返回原文件所在的目录")?;
        for row in rows {
            if files.iter().any(|item| matches_file(row, &item.file)) {
                exact.insert(string(&row["fid"]).to_owned(), string(&row["share_fid_token"]).to_owned());
            }
        }
        if exact.len() == files.len() || rows.len() < 50 { break; }
    }
    for item in files.iter_mut() {
        let token = exact.get(&item.file.id).ok_or("当前夸克账号未找到与原记录一致的文件，已保留进度。")?;
        if share.is_some() && token.is_empty() { return Err("夸克未授权读取原分享文件，已保留进度。".into()); }
        item.file.token = token.clone();
    }
    let mut out = Vec::with_capacity(files.len());
    for batch in files.chunks(15) {
        let ids: Vec<_> = batch.iter().map(|item| item.file.id.as_str()).collect();
        let body = if let Some((id, token)) = share {
            let tokens: Vec<_> = batch.iter().map(|item| item.file.token.as_str()).collect();
            json!({"fids":ids,"pwd_id":id,"stoken":token,"fids_token":tokens})
        } else { json!({"fids":ids}) };
        let links = download_links(client, cookie, body).await?;
        let rows = links.as_array().ok_or("夸克未返回原文件的新地址，已保留进度。")?;
        for item in batch {
            let row = rows.iter().find(|row| row["fid"].as_str() == Some(item.file.id.as_str()))
                .ok_or("夸克未返回原文件的新地址，已保留进度。")?;
            let fresh = resolved_file(&item.file, row, cookie, share.is_none(), super::UA)?;
            let url = Url::parse(&fresh.url).map_err(|_| "夸克的新地址无效，已保留进度。")?;
            let response = client.get(url).header(header::COOKIE, cookie).header(header::REFERER, super::REFERER)
                .header(header::USER_AGENT, super::UA)
                .header(header::RANGE, "bytes=0-0").send().await
                .map_err(|_| "暂时无法校验夸克的新地址，已保留进度。")?;
            // 大小已知时要求首段就是 0-0/总字节：既证明地址可续传，也证明还是同一个文件。
            let range = response.headers().get(header::CONTENT_RANGE).and_then(|value| value.to_str().ok());
            let expected = item.file.size.map(|size| format!("bytes 0-0/{size}"));
            let matches_size = expected.as_deref().is_none_or(|value| Some(value) == range);
            if response.status() != StatusCode::PARTIAL_CONTENT || !matches_size {
                return Err("夸克的新地址不支持原文件的断点续传，已保留进度。".into());
            }
            out.push(fresh);
        }
    }
    Ok(out)
}

pub(crate) async fn renew(api: &Api, task: &Task, state: &AppState, manual: bool) -> Result<Option<Vec<MultiFile>>, String> {
    renew_inner(api, task, state, manual, None).await
}

/// `cookie` 由调用方给出时不再去问网盘组件，方便用真实任务单独验证换链这一段。
pub(crate) async fn renew_inner(api: &Api, task: &Task, state: &AppState, manual: bool, cookie: Option<&str>) -> Result<Option<Vec<MultiFile>>, String> {
    let meta = task.meta.as_ref().ok_or("缺少原夸克任务信息")?;
    let old = meta.req.as_ref().and_then(|req| req.extra["files"].as_array()).ok_or("缺少原夸克文件清单")?;
    let stats = api.stats(&task.id).await.map_err(|_| "暂时无法读取夸克分段记录")?;
    let rows = stats["files"].as_array().filter(|rows| rows.len() == old.len()).ok_or("原任务分段记录不完整，已保留进度。")?;
    let selected = meta.opts.as_ref().map(|opts| opts.select_files.as_slice()).unwrap_or_default();
    let pending: Vec<_> = old.iter().zip(rows).enumerate()
        .filter(|(index, (_, row))| (selected.is_empty() || selected.contains(index)) && row["status"] != "done")
        .map(|(_, item)| item).collect();
    if pending.is_empty() || (!manual && !pending.iter().any(|(_, row)| row["status"] == "error" &&
        ["error", "lastError"].iter().any(|key| row[*key].as_str().is_some_and(|msg| {
            msg.split(|c: char| !c.is_ascii_alphanumeric()).any(|part| matches!(part, "401" | "403" | "404" | "410" | "412"))
        })))) {
        return Ok(None);
    }
    let binding = read(state, task)?;
    let mut groups: BTreeMap<(bool, String), Vec<Wanted>> = BTreeMap::new();
    for (previous, row) in pending {
        let name = previous["name"].as_str().ok_or("原夸克文件名称无效")?;
        let expected = binding.files.get(name).ok_or("原夸克文件的编号缺失，已保留进度。")?;
        // 队列里没轮到的文件，引擎上报的大小还是 0；这时用当初读分享时记下的大小。
        let size = row["size"].as_u64().filter(|size| *size > 0).or(expected.size);
        if let (Some(recorded), Some(current)) = (expected.size, row["size"].as_u64().filter(|size| *size > 0)) {
            if recorded != current { return Err("原夸克文件大小发生变化，已保留进度。".into()); }
        }
        let (remote_id, parent) = expected.copy.as_ref().map_or((&expected.id, &expected.parent), |copy| (&copy.id, &copy.parent));
        groups.entry((expected.copy.is_some(), parent.clone())).or_default().push(Wanted {
            file: File { id: remote_id.clone(), parent: parent.clone(), token: String::new(),
                path: name.into(), name: expected.name.clone(), size },
        });
    }
    let cookie = match cookie {
        Some(cookie) => cookie.to_owned(),
        None => account(state).await?,
    };
    let client = client()?;
    let challenge = if groups.keys().any(|(copied, _)| !copied) {
        let access = request(&client, &cookie, "share/sharepage/token", &[], Some(json!({"pwd_id":binding.share,"passcode":binding.passcode}))).await?;
        let token = string(&access["stoken"]);
        if token.is_empty() { return Err("夸克未授权重新读取原分享，已保留进度。".into()); }
        token.to_owned()
    } else { String::new() };
    let mut updates = Vec::new();
    for ((copied, parent), mut files) in groups {
        let share = (!copied).then_some((binding.share.as_str(), challenge.as_str()));
        updates.extend(resolve_group(&client, &cookie, share, &parent, &mut files).await?);
    }
    Ok(Some(updates))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn source(id: &str, path: &str) -> File {
        File { id: id.into(), parent: "source-folder".into(), path: path.into(), name: "sample.bin".into(),
            token: "fixture".into(), size: Some(512) }
    }

    #[test]
    fn quark_checkpoint_keeps_original_id_and_the_exact_transferred_copy() {
        let preview = Preview { at: std::time::Instant::now(), is_ali: false, account: None,
            share: "fixture".into(), passcode: "0000".into(), challenge: "fixture".into(), title: "fixture".into(),
            files: vec![source("one", "a/sample.bin"), source("two", "b/sample.bin"), source("unselected", "unused")],
            ali_copies: HashMap::new(), browser_prepared: None };
        let downloads = ["a/sample.bin", "b/sample.bin"].map(|name| MultiFile {
            name: name.into(), url: "https://cdn.quark.cn/fake".into(), headers: Vec::new(),
        });
        let copies = HashMap::from([("b/sample.bin".into(), CopyIdentity { id: "copy-two".into(), parent: "other-folder".into() })]);
        let checkpoint: Binding = serde_json::from_slice(&serde_json::to_vec(&binding(&preview, &downloads, copies)).unwrap()).unwrap();
        assert_eq!(checkpoint.files.len(), 2);
        assert_eq!(checkpoint.files["a/sample.bin"].id, "one");
        assert!(checkpoint.files["a/sample.bin"].copy.is_none());
        let transferred = &checkpoint.files["b/sample.bin"];
        assert_eq!(transferred.id, "two");
        assert_eq!(transferred.copy.as_ref().unwrap().id, "copy-two");
        assert_eq!(transferred.copy.as_ref().unwrap().parent, "other-folder");
    }

    #[test]
    #[ignore = "manual live check: needs a real engine task, copied account data and cookie"]
    fn live_renew_resolves_every_pending_file() {
        let task_id = std::env::var("SHANDIAN_LIVE_QUARK_TASK").expect("task id");
        let port: u16 = std::env::var("SHANDIAN_LIVE_ENGINE_PORT").expect("port").parse().expect("port");
        let token = std::env::var("SHANDIAN_LIVE_ENGINE_TOKEN").expect("engine token");
        let local = std::path::PathBuf::from(std::env::var("SHANDIAN_LIVE_LOCAL").expect("copied local dir"));
        let cookie = std::env::var("SHANDIAN_LIVE_QUARK_COOKIE").expect("cookie");
        let state = crate::AppState {
            engine: std::sync::Mutex::new(crate::engine::Engine::new(local.join("engine"))),
            baidu: std::sync::Arc::new(crate::baidu::Downloads::new(&local)),
            tools: crate::tools::Tools::new(&local.join("bin")),
            videos: std::sync::Arc::new(crate::videos::Videos::new(&local, &local)),
            settings: std::sync::Mutex::new(crate::settings::Settings::default()),
            folders: crate::settings::Folders {
                downloads: local.clone(), movie: local.clone(), video: local.clone(), other: local.clone(),
            },
            base: local.clone(),
            local: local.clone(),
        };
        let api = Api::new(port, token);
        tauri::async_runtime::block_on(async {
            let task = api.list_tasks().await.expect("task list").into_iter()
                .find(|task| task.id == task_id).expect("task");
            match renew_inner(&api, &task, &state, true, Some(&cookie)).await {
                Ok(Some(links)) => {
                    println!("renew ok: {} links, first host {:?}", links.len(),
                        url::Url::parse(&links[0].url).ok().and_then(|url| url.host_str().map(str::to_owned)));
                    assert!(!links.is_empty());
                }
                Ok(None) => panic!("renew decided there was nothing to do"),
                Err(error) => panic!("renew failed: {error}"),
            }
        });
    }

    #[test]
    fn quark_resume_accepts_only_the_matching_id_name_and_size() {
        let file = source("expected", "folder/sample.bin");
        let row = json!({"fid":"expected","file_name":"sample.bin","size":512,"dir":false});
        assert!(matches_file(&row, &file));
        for (key, bad) in [("fid", json!("other-file")), ("size", json!(513)), ("dir", json!(true))] {
            let mut changed = row.clone();
            changed[key] = bad;
            assert!(!matches_file(&changed, &file));
        }
    }
}
