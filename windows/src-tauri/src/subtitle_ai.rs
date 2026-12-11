//! AI subtitle service configuration and request transport for Windows.
use crate::{settings::protect_local_secret, AppState};
use reqwest::blocking::{Client, RequestBuilder, Response};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{collections::BTreeMap, path::Path, time::Duration};
use tauri::{Emitter, State};
use url::Url;

#[derive(Serialize)]
struct Provider {
    id: &'static str,
    name: &'static str,
    url: &'static str,
    suggested: &'static str,
    models: &'static [&'static str],
}

// First entry is the recommended text model for subtitle translation and editing.
// Account-specific models are queried separately using the account's credentials.
const PROVIDERS: &[Provider] = &[
    provider_entry("ollama", "本机 Ollama", "", &[]),
    provider_entry("llamacpp", "本机 llama.cpp", "http://127.0.0.1:8080/v1", &[]),
    provider_entry("deepseek", "DeepSeek", "https://api.deepseek.com", &["deepseek-flash", "deepseek-v4-pro"]),
    provider_entry("kimi", "Kimi", "https://api.moonshot.cn/v1", &["kimi-k2.6", "kimi-k3.1-pro", "kimi-k3.1-pro-highspeed"]),
    provider_entry("qwen", "通义千问", "https://dashscope.aliyuncs.com/compatible-mode/v1", &["qwen3.8-flash", "qwen3.7-plus", "qwen3.8-max", "qwen4-max"]),
    provider_entry("doubao", "豆包", "https://ark.cn-beijing.volces.com/api/v3", &["doubao-seed-2-1-lite-260915", "doubao-seed-2-1-turbo-260628", "doubao-seed-2-1-pro-260915"]),
    provider_entry("zhipu", "智谱 GLM", "https://open.bigmodel.cn/api/paas/v4", &["glm-5.3-flash", "glm-5.3", "glm-5.2"]),
    provider_entry("openai", "OpenAI", "https://api.openai.com/v1", &["gpt-6-luna", "gpt-6.2-sol", "gpt-6.1-terra", "gpt-6.2-astra"]),
    provider_entry("gemini", "Gemini", "https://generativelanguage.googleapis.com/v1beta/openai", &["gemini-3.1-flash-lite", "gemini-3.8-flash", "gemini-4-hydrogen", "gemini-4-argon", "gemini-4-neon", "gemini-4-carbon"]),
    provider_entry("mimo", "小米 MiMo", "https://api.xiaomimimo.com/v1", &["mimo-v2.6-flash", "mimo-v2.6-pro"]),
    provider_entry("anthropic", "Claude", "https://api.anthropic.com/v1", &["claude-haiku-5-5", "claude-sonnet-5-5", "claude-opus-5-5", "claude-fable-5-2"]),
    provider_entry("custom", "其他 OpenAI 兼容服务", "", &[]),
];

const fn provider_entry(id: &'static str, name: &'static str, url: &'static str, models: &'static [&'static str]) -> Provider {
    Provider { id, name, url, suggested: if models.is_empty() { "" } else { models[0] }, models }
}

fn provider(id: &str) -> Option<&'static Provider> {
    PROVIDERS.iter().find(|item| item.id == id)
}

#[derive(Default, Serialize, Deserialize)]
#[serde(default)]
struct Saved {
    selected: String,
    accounts: BTreeMap<String, Account>,
}

#[derive(Default, Serialize, Deserialize)]
#[serde(default)]
struct Account {
    endpoint: String,
    model: String,
    explicit_model: bool,
    sealed_key: Vec<u8>,
}

fn config_path(local: &Path) -> std::path::PathBuf {
    local.join("subtitle-ai.json")
}

fn load(local: &Path) -> Saved {
    std::fs::read(config_path(local)).ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default()
}

impl Saved {
    fn selected(&self) -> &'static Provider {
        provider(&self.selected).unwrap_or(&PROVIDERS[0])
    }
}

fn is_loopback(url: &Url) -> bool {
    url.host().is_some_and(|host| match host {
        url::Host::Domain(host) => host == "localhost",
        url::Host::Ipv4(addr) => addr.is_loopback(),
        url::Host::Ipv6(addr) => addr.is_loopback(),
    })
}

fn validated_endpoint(value: &str) -> Result<Url, String> {
    let url = Url::parse(value.trim()).map_err(|_| "请输入有效的服务地址")?;
    if url.host().is_none() || !url.username().is_empty() || url.password().is_some()
        || url.query().is_some() || url.fragment().is_some()
        || !(url.scheme() == "https" || (url.scheme() == "http" && is_loopback(&url)))
    {
        return Err("服务地址须使用 HTTPS，本机服务可用 HTTP。请把密钥填在 API Key 栏。".into());
    }
    Ok(url)
}

fn editable_endpoint(service: &Provider) -> bool {
    matches!(service.id, "custom" | "llamacpp")
}

fn provider_endpoint(service: &Provider, address: &str) -> Result<Url, String> {
    let address = if editable_endpoint(service) && !address.trim().is_empty() {
        address
    } else {
        service.url
    };
    let mut url = validated_endpoint(address)?;
    if service.id == "llamacpp" {
        if !is_loopback(&url) {
            return Err("本机 llama.cpp 请填写 localhost、127.0.0.1 或 [::1] 地址".into());
        }
        if url.path().trim_matches('/').is_empty() { url.set_path("/v1"); }
    }
    Ok(url)
}

pub enum Model {
    Ollama(String),
    Api(ApiModel),
}

impl Model {
    pub fn is_remote(&self) -> bool {
        matches!(self, Self::Api(api) if !api.llamacpp)
    }

    pub(crate) fn uses_local_capacity(&self) -> bool {
        match self {
            Self::Ollama(_) => true,
            Self::Api(api) => api.llamacpp || is_loopback(&api.base),
        }
    }
}

pub struct ApiModel {
    base: Url,
    model: String,
    key: Option<String>,
    anthropic: bool,
    llamacpp: bool,
}

fn configured_model<'a>(service: &Provider, account: &'a Account) -> &'a str {
    let model = account.model.trim();
    if matches!((service.id, model),
        ("mimo", "mimo-v2.5-pro" | "mimo-v2.5") | ("deepseek", "deepseek-chat" | "deepseek-reasoner"))
        || (!account.explicit_model && matches!((service.id, model),
            ("kimi", "kimi-latest" | "kimi-k3.1-pro") | ("qwen", "qwen-plus" | "qwen4-max")
            | ("zhipu", "glm-4.5-flash" | "glm-5.3") | ("doubao", "doubao-seed-2-1-pro-260915")
            | ("openai", "gpt-5.5-mini" | "gpt-6.2-astra") | ("gemini", "gemini-3-flash" | "gemini-3.8-flash" | "gemini-4-carbon")
            | ("anthropic", "claude-fable-5-2") | ("mimo", "mimo-v2.6-pro")))
    {
        return "";
    }
    model
}

fn effective_model<'a>(service: &Provider, account: &'a Account) -> &'a str {
    let model = configured_model(service, account);
    if model.is_empty() { service.suggested } else { model }
}

impl ApiModel {
    fn from_account(provider: &Provider, account: &Account) -> Result<Self, String> {
        let base = provider_endpoint(provider, &account.endpoint)?;
        let key = read_key(account)?;
        Self::with_key(provider, base, effective_model(provider, account).into(), key)
    }

    fn with_key(provider: &Provider, base: Url, model: String, key: Option<String>) -> Result<Self, String> {
        if !editable_endpoint(provider) && key.is_none() {
            return Err("请先填写该服务的 API Key".into());
        }
        Ok(Self { base, model, key, anthropic: provider.id == "anthropic", llamacpp: provider.id == "llamacpp" })
    }

    fn url(&self, suffix: &str) -> Url {
        let mut url = self.base.clone();
        url.set_path(&format!("{}{suffix}", self.base.path().trim_end_matches('/')));
        url
    }

    fn authorize(&self, request: RequestBuilder) -> RequestBuilder {
        if self.anthropic {
            let request = request.header("anthropic-version", "2023-06-01");
            if let Some(key) = &self.key { request.header("x-api-key", key) } else { request }
        } else if let Some(key) = &self.key {
            request.bearer_auth(key)
        } else {
            request
        }
    }

    fn read(&self, request: RequestBuilder) -> Result<Value, String> {
        let response: Response = self.authorize(request).send().map_err(|_| "无法连接 AI 字幕服务")?;
        if !response.status().is_success() {
            return Err(match response.status().as_u16() {
                401 | 403 => "AI 字幕服务拒绝授权，请检查 API Key 或模型权限".into(),
                429 => "AI 字幕服务限流或额度不足，请稍后重试".into(),
                code => format!("AI 字幕服务返回 HTTP {code}，请检查地址和模型"),
            });
        }
        response.json().map_err(|_| "AI 字幕服务返回了无法解析的内容".into())
    }

    pub fn client(&self, timeout: u64) -> Result<Client, String> {
        let builder = Client::builder().timeout(Duration::from_secs(timeout))
            .redirect(reqwest::redirect::Policy::none());
        let builder = if is_loopback(&self.base) { builder.no_proxy() } else { builder };
        builder.build().map_err(|_| "无法建立 AI 字幕连接".into())
    }

    fn deepseek_json(&self, structured: bool) -> bool {
        structured && !self.anthropic && self.base.scheme() == "https"
            && self.base.host_str() == Some("api.deepseek.com")
            && self.base.port_or_known_default() == Some(443)
            && matches!(self.base.path().trim_end_matches('/'), "" | "/v1")
            && matches!(self.model.as_str(), "deepseek-flash" | "deepseek-v4-flash" | "deepseek-v4-pro")
    }

    fn generation_body(&self, prompt: &str, structured: bool) -> Value {
        let mut body = json!({"model":self.model,"messages":[{"role":"user","content":prompt}]});
        if self.anthropic {
            body["max_tokens"] = json!(4096);
        } else {
            body["stream"] = json!(false);
        }

        let deepseek_json = self.deepseek_json(structured);
        if (self.llamacpp && structured) || deepseek_json {
            body["response_format"] = json!({"type":"json_object"});
        }
        if deepseek_json { body["max_tokens"] = json!(4096); }

        // Only send options documented for this service and model. Compatible endpoints may reject them.
        let disabled = || json!({"type":"disabled"});
        match (self.base.host_str(), self.model.as_str()) {
            (Some("api.deepseek.com"), "deepseek-flash" | "deepseek-v4-flash" | "deepseek-v4-pro")
            | (Some("api.moonshot.cn"), "kimi-k2.6")
            | (Some("ark.cn-beijing.volces.com"), "doubao-seed-2-1-lite-260915" | "doubao-seed-2-1-turbo-260628" | "doubao-seed-2-1-pro-260915")
            | (Some("open.bigmodel.cn"), "glm-5.2")
            | (Some("api.anthropic.com"), "claude-haiku-5-5") => {
                body["thinking"] = disabled();
            }
            (Some("dashscope.aliyuncs.com"), "qwen3.8-flash" | "qwen3.8-max" | "qwen3.7-plus" | "qwen4-max") => {
                body["enable_thinking"] = json!(false);
            }
            (Some("api.openai.com"), "gpt-6-luna" | "gpt-6.1-terra") => {
                body["reasoning_effort"] = json!("none");
            }
            (Some("open.bigmodel.cn"), "glm-5.3" | "glm-5.3-flash" | "glm-5.3-flashx") => {
                body["reasoning_effort"] = json!("low");
            }
            (Some("generativelanguage.googleapis.com"), "gemini-3.1-flash-lite" | "gemini-3.8-flash") => {
                body["reasoning_effort"] = json!("minimal");
            }
            (Some("generativelanguage.googleapis.com"), "gemini-4-hydrogen" | "gemini-4-argon" | "gemini-4-neon" | "gemini-4-carbon") => {
                body["reasoning_effort"] = json!("low");
            }
            (Some("api.xiaomimimo.com"), "mimo-v2.6-flash" | "mimo-v2.6-pro" | "mimo-v2.6-pro-ultraspeed") => {
                body["thinking"] = disabled();
                if structured {
                    body["response_format"] = json!({"type":"json_object"});
                }
            }
            _ => {}
        }
        body
    }

    pub fn generate(&self, client: &Client, prompt: &str, structured: bool) -> Result<String, String> {
        let body = self.generation_body(prompt, structured);
        if self.anthropic {
            let reply = self.read(client.post(self.url("/messages")).json(&body))?;
            return reply["content"].as_array().into_iter().flatten()
                .find_map(|block| block["text"].as_str()).map(str::to_owned)
                .ok_or("AI 字幕服务没有返回文本".into());
        }
        let reply = self.read(client.post(self.url("/chat/completions")).json(&body))?;
        let choice = &reply["choices"][0];
        let content = choice["message"]["content"].as_str();
        if self.deepseek_json(structured) && (choice["finish_reason"] == "length" || content.is_none()) {
            // A successful HTTP request can still have an unusable or truncated JSON answer.
            // Let the existing structured callers handle it as malformed content, not a transport failure.
            return Ok(String::new());
        }
        content.map(str::to_owned).ok_or("AI 字幕服务没有返回文本".into())
    }
}

pub fn selected_provider(local: &Path) -> &'static str {
    load(local).selected().id
}

// One connection check per saved model configuration. Download and settings
// windows share this result, and repeated menu opens do not bill extra requests.
fn connection(local: &Path, preferred: &str, force: bool) -> (Value, Option<Model>) {
    use std::{sync::Mutex, time::Instant};
    type ProbeCache = (Vec<u8>, Instant, Result<String, String>);
    static PROBE: Mutex<Option<ProbeCache>> = Mutex::new(None);
    let saved = load(local);
    let service = saved.selected();
    let mut status = json!({"available": false, "local": matches!(service.id, "ollama" | "llamacpp"), "name":service.name,"id":service.id});
    let model = if service.id == "ollama" {
        let models = crate::polish::models();
        let selected = if preferred.is_empty() {
            models.first()
        } else {
            models.iter().find(|name| name.as_str() == preferred)
        };
        status["models"] = json!(&models);
        match selected {
            Some(name) => {
                status["model"] = json!(name);
                status["message"] = json!("本机模型可用");
                Some(Model::Ollama(name.clone()))
            }
            None => {
                status["message"] = json!(if models.is_empty() {
                    "未发现可用的本机 Ollama 模型".to_owned()
                } else {
                    format!("本机模型 {preferred} 不可用，请重新选择")
                });
                None
            }
        }
    } else {
        let account = saved.accounts.get(service.id);
        let default_llama = Account::default();
        let configured = account.or((service.id == "llamacpp").then_some(&default_llama))
            .ok_or_else(|| "请先保存服务配置".to_owned())
            .and_then(|account| ApiModel::from_account(service, account));
        match configured {
            Ok(mut api) if !api.model.is_empty() || api.llamacpp => {
                let fingerprint = serde_json::to_vec(&(local, service.id, account)).unwrap_or_default();
                let mut cache = PROBE.lock().unwrap_or_else(|err| err.into_inner());
                let valid = cache.as_ref().filter(|(key, checked, result)| {
                    let lifetime = if result.is_ok() { 300 } else { 30 };
                    !force && *key == fingerprint && checked.elapsed() < Duration::from_secs(lifetime)
                });
                let result = match valid {
                    Some((_, _, result)) => result.clone(),
                    None => {
                        let result: Result<String, String> = (|| {
                            if api.llamacpp && api.model.is_empty() {
                                let models = api_models(&api)?;
                                api.model = match models.as_slice() {
                                    [only] => only.clone(),
                                    [] => return Err("llama.cpp 未加载可用的文本模型".into()),
                                    _ => return Err("llama.cpp 有多个模型，请选择一个文本模型".into()),
                                };
                            }
                            check_api_connection(&api)?;
                            Ok(api.model.clone())
                        })();
                        *cache = Some((fingerprint.clone(), Instant::now(), result.clone()));
                        result
                    }
                };
                let current = load(local);
                let current_fingerprint = serde_json::to_vec(&(
                    local, current.selected().id, current.accounts.get(service.id),
                )).unwrap_or_default();
                match result {
                    Ok(_) if current_fingerprint != fingerprint => {
                        status["message"] = json!("字幕服务配置已变化，请重新检查");
                        None
                    }
                    Ok(resolved) => {
                        api.model = resolved;
                        status["model"] = json!(&api.model);
                        status["message"] = json!(format!("连接成功，{} 已返回文本。", api.model));
                        Some(Model::Api(api))
                    }
                    Err(error) => {
                        status["message"] = json!(error);
                        None
                    }
                }
            }
            Ok(_) => {
                status["message"] = json!("请选择或填写模型 ID");
                None
            }
            Err(error) => {
                status["message"] = json!(error);
                None
            }
        }
    };
    status["available"] = json!(model.is_some());
    (status, model)
}

fn check_api_connection(api: &ApiModel) -> Result<(), String> {
    let client = api.client(if api.llamacpp { 45 } else { 12 })?;
    let reply = api.generate(&client, "请只回复两个字：你好。", false)?;
    if reply.trim().is_empty() {
        return Err("模型返回了空文本，请换一个文本模型。".into());
    }
    Ok(())
}

pub fn model(local: &Path, preferred: &str) -> Option<Model> {
    connection(local, preferred, false).1
}

fn info(local: &Path) -> Value {
    let config = load(local);
    let selected = config.selected();
    let accounts: BTreeMap<_, _> = config.accounts.iter().map(|(id, account)| {
        let configured = provider(id).map_or(account.model.as_str(), |service| configured_model(service, account));
        (id, json!({"endpoint":account.endpoint,"model":configured,"hasKey":!account.sealed_key.is_empty()}))
    }).collect();
    json!({"providers":PROVIDERS,"selected":selected.id,"accounts":accounts})
}

#[tauri::command]
pub fn subtitle_ai_settings(state: State<'_, AppState>) -> Value {
    info(&state.local)
}

static SAVE: std::sync::Mutex<()> = std::sync::Mutex::new(());

fn persist(local: &Path, saved: &Saved, app: &tauri::AppHandle) -> Result<Value, String> {
    std::fs::create_dir_all(local).map_err(|_| "无法打开 AI 字幕配置目录")?;
    let bytes = serde_json::to_vec(saved).map_err(|_| "无法保存 AI 字幕配置")?;
    let path = config_path(local);
    let temporary = path.with_extension("tmp");
    std::fs::write(&temporary, bytes).and_then(|()| std::fs::rename(&temporary, path))
        .map_err(|_| "无法保存 AI 字幕配置")?;
    let _ = app.emit("subtitle-ai-changed", ());
    Ok(info(local))
}

#[tauri::command]
pub fn select_subtitle_ai(provider_id: String, model: Option<String>, app: tauri::AppHandle, state: State<'_, AppState>) -> Result<Value, String> {
    let _guard = SAVE.lock().map_err(|_| "暂时无法保存 AI 字幕配置")?;
    let service = provider(&provider_id).ok_or("请选择字幕服务")?;
    let mut saved = load(&state.local);
    saved.selected = service.id.into();
    if let Some(model) = model.filter(|_| service.id != "ollama") {
        let account = saved.accounts.entry(service.id.into()).or_default();
        account.model = model.trim().into();
        account.explicit_model = !account.model.is_empty();
    }
    persist(&state.local, &saved, &app)
}

#[tauri::command]
pub fn save_subtitle_ai(provider_id: String, endpoint: String, model: String, key: Option<String>, forget: bool, app: tauri::AppHandle, state: State<'_, AppState>) -> Result<Value, String> {
    let _guard = SAVE.lock().map_err(|_| "暂时无法保存 AI 字幕配置")?;
    let service = provider(&provider_id).ok_or("请选择字幕服务")?;
    let mut saved = load(&state.local);
    saved.selected = service.id.into();
    if service.id != "ollama" {
        let account = saved.accounts.entry(service.id.into()).or_default();
        let endpoint = if editable_endpoint(service) && !endpoint.trim().is_empty() {
            provider_endpoint(service, &endpoint)?.to_string()
        } else {
            String::new()
        };
        // A credential for a custom URL must never follow a new URL.
        if account.endpoint != endpoint && editable_endpoint(service)
            && provider_endpoint(service, &account.endpoint).ok() != provider_endpoint(service, &endpoint).ok() {
            account.sealed_key.clear();
        }
        account.endpoint = endpoint;
        account.model = model.trim().into();
        account.explicit_model = !account.model.is_empty();
        if forget {
            account.sealed_key.clear();
        } else if let Some(key) = key.filter(|key| !key.trim().is_empty()) {
            account.sealed_key = protect_local_secret(key.trim().as_bytes().to_vec(), true)
                .ok_or("无法安全保存 API Key")?;
        }
    }
    persist(&state.local, &saved, &app)
}

#[tauri::command]
pub async fn subtitle_ai_status(force: Option<bool>, state: State<'_, AppState>) -> Result<Value, String> {
    let local = state.local.clone();
    let preferred = state.settings.lock().unwrap().polish_model.clone();
    tauri::async_runtime::spawn_blocking(move || connection(&local, &preferred, force.unwrap_or(false)).0)
        .await.map_err(|_| "无法检测 AI 字幕服务".into())
}

fn read_key(account: &Account) -> Result<Option<String>, String> {
    if account.sealed_key.is_empty() { return Ok(None); }
    String::from_utf8(protect_local_secret(account.sealed_key.clone(), false)
        .ok_or("无法读取 API Key，请重新保存")?).map(Some).map_err(|_| "无法读取 API Key，请重新保存".into())
}

fn api_models(api: &ApiModel) -> Result<Vec<String>, String> {
    let conn = api.client(15)?;
    let list = api.read(conn.get(api.url("/models")))?;
    let mut models: Vec<_> = list["data"].as_array().into_iter().flatten().filter_map(|item| {
        let id = item["id"].as_str()?;
        let name = id.to_ascii_lowercase();
        if api.llamacpp && item["architecture"]["output_modalities"].as_array()
            .is_some_and(|items| !items.iter().any(|item| item == "text")) {
            return None;
        }
        let non_text = ["embedding", "rerank", "moderation", "transcribe", "whisper", "tts", "realtime", "image-gen", "gpt-image", "dall-e", "sora", "audio-preview"];
        (!id.is_empty() && !non_text.iter().any(|kind| name.contains(kind))
            && !name.split(['-', '_', '/', '.']).any(|part| part == "asr")).then(|| id.to_owned())
    }).collect();
    models.sort_unstable_by(|a, b| b.cmp(a));
    models.dedup();
    Ok(models)
}

#[tauri::command]
pub async fn subtitle_ai_models(provider_id: String, endpoint: String, key: Option<String>, state: State<'_, AppState>) -> Result<Vec<String>, String> {
    let local = state.local.clone();
    tauri::async_runtime::spawn_blocking(move || {
        let service = provider(&provider_id).filter(|p| p.id != "ollama").ok_or("请选择 API 字幕服务")?;
        let base = provider_endpoint(service, &endpoint)?;
        let mut key = key.map(|value| value.trim().to_owned()).filter(|value| !value.is_empty());
        if key.is_none() {
            let settings = load(&local);
            if let Some(saved) = settings.accounts.get(service.id).filter(|saved| {
                !editable_endpoint(service) || provider_endpoint(service, &saved.endpoint).ok().as_ref() == Some(&base)
            }) {
                key = read_key(saved)?;
            }
        }
        api_models(&ApiModel::with_key(service, base, String::new(), key)?)
    }).await.map_err(|_| "模型列表查询未完成".to_string())?
}

#[tauri::command]
pub async fn test_subtitle_ai(state: State<'_, AppState>) -> Result<String, String> {
    let status = subtitle_ai_status(Some(true), state).await?;
    let message = status["message"].as_str().unwrap_or("无法检测 AI 字幕服务").to_owned();
    if status["available"] == true { Ok(message) } else { Err(message) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        io::{BufRead, BufReader, Read, Write},
        net::TcpListener,
        thread,
    };


    #[test]
    fn subtitle_lanes_share_local_capacity_and_keep_online_independent() {
        let local = Model::Ollama("test".into());
        let api = |url: &str| Model::Api(ApiModel {
            base: Url::parse(url).unwrap(), model: "test".into(), key: None, anthropic: false, llamacpp: false,
        });
        let loopback = api("http://127.0.0.1:4/v1");
        let online = api("https://example.invalid/v1");
        assert!(local.uses_local_capacity() && loopback.uses_local_capacity());
        assert!(!online.uses_local_capacity());

        let _transcribing = crate::subtitle_cpu::transcription(|_| {});
        let (waiting, received) = std::sync::mpsc::channel();
        let (entered, confirmed) = std::sync::mpsc::channel();
        std::thread::scope(|scope| {
            scope.spawn(move || {
                let _model = crate::polish::subtitle_model_lane(&local, || { let _ = waiting.send(()); });
                let _ = entered.send(());
            });
            // Collect the assertions after releasing the gate, so failure cannot deadlock the scoped worker.
            let waited = received.recv_timeout(Duration::from_secs(2));
            let held_back = confirmed.try_recv();
            let (online_tx, online_rx) = std::sync::mpsc::channel();
            scope.spawn(move || {
                let _online = crate::polish::subtitle_model_lane(&online, || {});
                let _ = online_tx.send(());
            });
            let online_entered = online_rx.recv_timeout(Duration::from_secs(2));
            drop(_transcribing);
            assert!(online_entered.is_ok());
            assert!(waited.is_ok());
            assert!(matches!(held_back, Err(std::sync::mpsc::TryRecvError::Empty)));
            assert!(confirmed.recv_timeout(Duration::from_secs(2)).is_ok());
        });
    }

    #[test]
    fn saved_remote_model_is_available_only_after_a_real_response() {
        assert_eq!(Saved::default().selected().id, "ollama");
        let dir = std::env::temp_dir().join(format!("sd-subtitle-probe-{:016x}", rand::random::<u64>()));
        std::fs::create_dir(&dir).unwrap();
        for accepted in [false, true] {
            let server = TcpListener::bind(("127.0.0.1", 0)).unwrap();
            let endpoint = format!("http://{}/v1", server.local_addr().unwrap());
            let worker = thread::spawn(move || {
                let (socket, _) = server.accept().unwrap();
                socket.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
                let mut stream = BufReader::new(socket);
                let mut headers = String::new();
                loop {
                    let mut line = String::new();
                    assert!(stream.read_line(&mut line).unwrap() > 0);
                    if line == "\r\n" { break; }
                    headers.push_str(&line);
                }
                assert!(headers.starts_with("POST /v1/chat/completions "));
                let lower = headers.to_ascii_lowercase();
                let length = lower.lines().find_map(|line| line.strip_prefix("content-length:"))
                    .unwrap().trim().parse().unwrap();
                let mut request = vec![0; length];
                stream.read_exact(&mut request).unwrap();
                let body = r#"{"choices":[{"message":{"content":"你好"}}]}"#;
                let status = if accepted { "200 OK" } else { "401 Unauthorized" };
                write!(stream.get_mut(), "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
            });
            let saved = Saved {
                selected: "custom".into(),
                accounts: BTreeMap::from([("custom".into(), Account {
                    endpoint, model: "test-subtitle-model".into(), explicit_model: true,
                    ..Default::default()
                })]),
            };
            std::fs::write(config_path(&dir), serde_json::to_vec(&saved).unwrap()).unwrap();
            let (status, selected) = connection(&dir, "", false);
            worker.join().unwrap();
            assert_eq!(status["available"], accepted);
            assert_eq!(selected.is_some(), accepted);
            assert_eq!(model(&dir, "").is_some(), accepted, "reuse this model's result");
        }
        let _ = std::fs::remove_file(config_path(&dir));
        let _ = std::fs::remove_dir(&dir);
    }


    #[test]
    fn llama_server_lists_a_model_and_returns_structured_subtitles_without_a_key() {
        let service = provider("llamacpp").unwrap();
        assert_eq!(provider_endpoint(service, "").unwrap().as_str(), "http://127.0.0.1:8080/v1");
        assert!(provider_endpoint(service, "https://example.test/v1").is_err());
        assert_eq!(Saved::default().selected().id, "ollama");

        let server = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let endpoint = format!("http://{}", server.local_addr().unwrap());
        let worker = thread::spawn(move || {
            for route in ["GET /v1/models ", "POST /v1/chat/completions ", "POST /v1/chat/completions "] {
                let (socket, _) = server.accept().unwrap();
                socket.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
                let mut stream = BufReader::new(socket);
                let mut headers = String::new();
                loop {
                    let mut line = String::new();
                    assert!(stream.read_line(&mut line).unwrap() > 0);
                    if line == "\r\n" { break; }
                    headers.push_str(&line);
                }
                assert!(headers.starts_with(route));
                let lower = headers.to_ascii_lowercase();
                assert!(!lower.contains("authorization:"));
                let body = if route.starts_with("GET") {
                    json!({"data":[{"id":"fixture-gguf"},{"id":"audio-only","architecture":{"output_modalities":["audio"]}}]})
                } else {
                    let length = lower.lines().find_map(|line| line.strip_prefix("content-length:"))
                        .unwrap().trim().parse().unwrap();
                    let mut payload = vec![0; length];
                    stream.read_exact(&mut payload).unwrap();
                    let payload: Value = serde_json::from_slice(&payload).unwrap();
                    assert_eq!(payload["model"], "fixture-gguf");
                    if payload["messages"][0]["content"] == "请翻译 Hello" {
                        assert_eq!(payload["response_format"]["type"], "json_object");
                        json!({"choices":[{"message":{"content":"{\"lines\":[{\"i\":0,\"zh\":\"你好\"}]}"}}]})
                    } else {
                        assert!(payload.get("response_format").is_none());
                        json!({"choices":[{"message":{"content":"你好"}}]})
                    }
                }.to_string();
                write!(stream.get_mut(), "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
            }
        });

        let dir = std::env::temp_dir().join(format!("sd-llama-subtitle-{:016x}", rand::random::<u64>()));
        std::fs::create_dir(&dir).unwrap();
        let saved = Saved { selected: "llamacpp".into(), accounts: BTreeMap::from([
            ("llamacpp".into(), Account { endpoint, ..Default::default() }),
        ]) };
        std::fs::write(config_path(&dir), serde_json::to_vec(&saved).unwrap()).unwrap();
        let (status, model) = connection(&dir, "", true);
        assert_eq!(status["model"], "fixture-gguf");
        assert_eq!(status["available"], true);
        assert_eq!(status["local"], true);
        assert!(model.as_ref().is_some_and(|model| !model.is_remote()));
        let Some(Model::Api(api)) = model else { panic!("expected an API model"); };
        let translated = api.generate(&api.client(5).unwrap(), "请翻译 Hello", true).unwrap();
        assert_eq!(serde_json::from_str::<Value>(&translated).unwrap()["lines"][0]["zh"], "你好");
        worker.join().unwrap();
        assert!(connection(&dir, "", false).1.is_some(), "reuse the checked connection");
        std::fs::remove_file(config_path(&dir)).unwrap();
        std::fs::remove_dir(dir).unwrap();
    }

    #[test]
    #[ignore = "requires a running local llama-server"]
    fn live_llamacpp_generates_only_the_selected_languages() {
        let endpoint = std::env::var("SHANDIAN_TEST_LLAMA_ENDPOINT").expect("local llama-server address");
        let tools = std::path::PathBuf::from(std::env::var_os("SHANDIAN_TEST_MEDIA_TOOLS").expect("ffmpeg directory"));
        let scratch = std::env::temp_dir().join(format!("sd-language-live-{:016x}", rand::random::<u64>()));
        struct DeleteScratch(std::path::PathBuf);
        impl Drop for DeleteScratch {
            fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.0); }
        }
        std::fs::create_dir(&scratch).unwrap();
        let _cleanup = DeleteScratch(scratch.clone());
        let captions = scratch.join("embedded.srt");
        let original = "1\n00:00:00,300 --> 00:00:01,600\n水は冷たいです。\n";
        std::fs::write(&captions, original).unwrap();
        let video = scratch.join("video.mkv");
        assert!(std::process::Command::new(tools.join("ffmpeg.exe"))
            .args(["-nostdin", "-v", "error", "-f", "lavfi", "-i", "color=c=black:s=160x90:d=2",
                "-f", "lavfi", "-i", "anullsrc=d=2", "-i"])
            .arg(&captions).args(["-map", "0:v", "-map", "1:a", "-map", "2:s", "-c:v", "libx264", "-c:s", "srt",
                "-metadata:s:a:0", "language=jpn", "-metadata:s:s:0", "language=jpn"])
            .arg(&video).status().unwrap().success());
        let video_before = std::fs::read(&video).unwrap();
        let updates = std::cell::RefCell::new(Vec::new());
        let source = crate::subtitle_transcribe::original_source(&video, &tools, |stage| updates.borrow_mut().push(stage.to_owned())).unwrap();
        assert_eq!(source, scratch.join("video.und.srt"));
        assert!(std::fs::read_to_string(&source).unwrap().contains("水は冷たいです。"));
        assert!(updates.borrow().iter().any(|stage| stage.contains("内嵌字幕")));
        let service = provider("llamacpp").unwrap();
        let base = provider_endpoint(service, &endpoint).unwrap();
        let mut api = ApiModel::with_key(service, base, String::new(), None).unwrap();
        api.model = api_models(&api).unwrap().into_iter().next().expect("local text model");
        let model = Model::Api(api);
        let style = crate::engine::subtitle_style(1.0, false, "", "");
        for (language, name, chinese, english, original) in [
            ("zh", "video.zh.srt", true, false, false),
            ("en", "video.en.srt", false, true, false),
            ("zh-en", "video.zh-en.ass", true, true, false),
            ("zh-original", "video.zh-original.ass", true, false, true),
            ("en-original", "video.en-original.ass", false, true, true),
        ] {
            let progress = std::cell::RefCell::new(Vec::new());
            let result = crate::polish::generate_languages(&video, &source, &model, language, &style, &|stage| {
                if let crate::polish::TranslationProgress::Processing(a,b) = stage { progress.borrow_mut().push((a,b)); }
            }).unwrap();
            assert_eq!(result.path, scratch.join(name));
            let text = std::fs::read_to_string(&result.path).unwrap();
            let primary = text.split("\\N").next().unwrap();
            assert_eq!(primary.contains("冷") || primary.contains("凉") || primary.contains("冰"), chinese);
            let lower = text.to_ascii_lowercase();
            assert_eq!(lower.contains("cold") || lower.contains("chilly"), english);
            if original {
                assert!(text.split_once("\\N").unwrap().1.contains("水は冷たいです。"));
            }
            assert_eq!(progress.borrow().as_slice(), &[(0,1),(1,1)]);
            assert_eq!(text.contains("\\N"), original || language == "zh-en");
        }
        assert_eq!(crate::videos::subtitle_file_label(&video), Some("双语字幕"));
        let multilingual = scratch.join("languages.und.srt");
        let originals = ["안녕하세요. 물이 차갑습니다.", "Das Wasser ist kalt.", "Вода холодная."];
        let captions = originals.iter().enumerate().map(|(i, line)| {
            format!("{}\n00:00:0{},000 --> 00:00:0{},000\n{line}\n\n", i+1, i, i+1)
        }).collect::<String>();
        std::fs::write(&multilingual, &captions).unwrap();
        let result = crate::polish::generate_languages(&scratch.join("languages.mp4"), &multilingual, &model, "zh-original", &style, &|_| {}).unwrap();
        let rendered = std::fs::read_to_string(result.path).unwrap();
        assert_eq!(rendered.matches("\\N").count(), originals.len());
        for original in originals {
            assert!(rendered.contains(&format!("\\N{original}")) || rendered.lines().any(|line| {
                line.split_once("\\N").is_some_and(|(_, secondary)| secondary.ends_with(original))
            }));
        }
        assert_eq!(std::fs::read_to_string(multilingual).unwrap(), captions);
        assert_eq!(std::fs::read(&video).unwrap(), video_before);
    }

    #[test]
    fn generated_subtitle_recovers_review_and_preserves_glossary_and_original_cues() {
        let server = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let service = provider("llamacpp").unwrap();
        let endpoint = provider_endpoint(service, &format!("http://{}/v1", server.local_addr().unwrap())).unwrap();
        server.set_nonblocking(true).unwrap();
        let worker = thread::spawn(move || {
            for (expected, chapter, body) in [
                ("整理全篇统一", 0, r#"{"terms":["soop → SOP"]}"#),
                ("翻译以下原文字幕", 0, r#"{"lines":[{"i":0,"zh":"打开汤节点"},{"i":1,"zh":"保留这一行"}]}"#),
                ("复审字幕初译", 1, "  "),
                ("复审字幕初译", 2, r#"{"fixes":[{"i":0,"zh":7}]}"#),
                // Review all original groups before spending the per-line retry budget.
                ("复审字幕初译", 3, r#"{"fixes":[]}"#),
                ("重新翻译", 2, r#"{"fixes":[{"i":0,"zh":"打开 SOP 节点"}]}"#),
            ] {
                let deadline = std::time::Instant::now() + Duration::from_secs(8);
                let socket = loop {
                    match server.accept() {
                        Ok((socket, _)) => break socket,
                        Err(e) if e.kind() == std::io::ErrorKind::WouldBlock && std::time::Instant::now() < deadline =>
                            thread::sleep(Duration::from_millis(5)),
                        Err(e) => panic!("missing subtitle review request {expected}: {e}"),
                    }
                };
                socket.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
                let mut stream = BufReader::new(socket);
                let mut size = 0;
                loop {
                    let mut line = String::new();
                    assert!(stream.read_line(&mut line).unwrap() > 0);
                    if line == "\r\n" { break; }
                    if let Some(value) = line.to_ascii_lowercase().strip_prefix("content-length:") {
                        size = value.trim().parse().unwrap();
                    }
                }
                let mut payload = vec![0; size];
                stream.read_exact(&mut payload).unwrap();
                let payload: Value = serde_json::from_slice(&payload).unwrap();
                let prompt = payload["messages"][0]["content"].as_str().unwrap();
                assert!(prompt.contains(expected) && prompt.contains("Houdini SOP"));
                if expected != "整理全篇统一" { assert!(prompt.contains("soop → SOP")); }
                if chapter > 0 {
                    assert!(prompt.contains(r#"示例：{"fixes":[{"i":0,"zh":"修正后的译文"}]}"#));
                    let data: Value = serde_json::from_str(prompt.rsplit_once('\n').unwrap().1).unwrap();
                    let lines = data["lines"].as_array().unwrap();
                    assert_eq!(lines.len(), if chapter == 1 { 2 } else { 1 });
                    assert_eq!(lines[0]["i"], 0);
                    if chapter < 3 { assert_eq!(lines[0]["zh"], "打开汤节点"); }
                    if chapter == 2 { assert_eq!(data["after"][0], "Leave this line unchanged."); }
                    if chapter == 3 { assert_eq!(data["before"][0], "Open the soop node."); }
                }
                let response = json!({"choices":[{"message":{"content":body}}]}).to_string();
                write!(stream.get_mut(), "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{response}", response.len()).unwrap();
            }
        });
        let dir = std::env::temp_dir().join(format!("sd-review-{:016x}", rand::random::<u64>()));
        std::fs::create_dir(&dir).unwrap();
        let video = dir.join("Houdini SOP.mp4");
        let source = video.with_extension("und.srt");
        let original = "1\n00:00:00,000 --> 00:00:01,000\nOpen the soop node.\n\n2\n00:00:01,500 --> 00:00:03,000\nLeave this line unchanged.\n";
        std::fs::write(&source, original).unwrap();
        let model = Model::Api(ApiModel::with_key(service, endpoint, "fixture".into(), None).unwrap());
        let style = crate::engine::subtitle_style(1.0, false, "", "");
        let result = crate::polish::generate_languages(&video, &source, &model, "zh-original", &style, &|_| {}).unwrap();
        worker.join().unwrap();
        assert_eq!(result.review_skipped, 0);
        let text = std::fs::read_to_string(&result.path).unwrap();
        assert!(text.contains("0:00:00.00,0:00:01.00") && text.contains("0:00:01.50,0:00:03.00"));
        let cues: Vec<_> = text.lines().filter(|line| line.starts_with("Dialogue:"))
            .filter_map(|line| line.splitn(10, ',').nth(9))
            .map(|line| crate::engine::strip_tags(line).replace("\\N", "\n")).collect();
        assert_eq!(cues, ["打开 SOP 节点\nOpen the soop node.", "保留这一行\nLeave this line unchanged."]);
        assert_eq!(std::fs::read_to_string(&source).unwrap(), original);
        std::fs::remove_file(result.path).unwrap();
        std::fs::remove_file(source).unwrap();
        std::fs::remove_dir(dir).unwrap();
    }

    #[test]
    #[ignore = "requires a running local llama-server"]
    fn live_llamacpp_translates_and_polishes_subtitle_files() {
        let endpoint = std::env::var("SHANDIAN_TEST_LLAMA_ENDPOINT").expect("local llama-server address");
        let scratch = std::env::temp_dir().join(format!("sd-llama-live-{:016x}", rand::random::<u64>()));
        struct DeleteScratch(std::path::PathBuf);
        impl Drop for DeleteScratch {
            fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.0); }
        }
        std::fs::create_dir(&scratch).unwrap();
        let _cleanup = DeleteScratch(scratch.clone());
        let saved = Saved {
            selected: "llamacpp".into(), accounts: BTreeMap::from([
                ("llamacpp".into(), Account { endpoint, ..Default::default() }),
            ]),
        };
        std::fs::write(config_path(&scratch), serde_json::to_vec(&saved).unwrap()).unwrap();
        let (status, selected) = connection(&scratch, "", true);
        let model = selected.unwrap_or_else(|| panic!("llama.cpp connection failed: {}", status["message"]));
        let style = crate::engine::subtitle_style(1.0, false, "", "");
        let opts = crate::polish::Options {
            model: Some(&model), drop_en: false, title: "Smoke simulation".into(), style: style.clone(),
        };
        let source = "1\n00:00:00,500 --> 00:00:03,500\nI cached the smoke simulation before rendering.\n";
        let translate = scratch.join("translate.en.srt");
        std::fs::write(&translate, source).unwrap();
        let done = crate::polish::run(&translate, &opts, &|_, _| {}).unwrap();
        let translated = std::fs::read_to_string(scratch.join("translate.zh-en.ass")).unwrap();
        assert!(done.refined && done.kept == 0 && translated.contains("渲染") && translated.contains("缓存"));
        assert!(translated.contains("I cached the smoke simulation before rendering."));
        let before = format!("{}Dialogue: 0,0:00:00.50,0:00:03.50,Default,,0,0,0,,在进行渲染这个事情之前，我把烟雾的模拟做了一个缓存。\\NI cached the smoke simulation before rendering.\n", style.0);
        let polish = scratch.join("polish.zh-en.ass");
        std::fs::write(&polish, &before).unwrap();
        let done = crate::polish::run(&polish, &opts, &|_, _| {}).unwrap();
        let refined = std::fs::read_to_string(&polish).unwrap();
        assert!(done.refined && done.kept == 0);
        assert!(refined.contains("缓存") && refined.contains("渲染") && !refined.contains("这个事情"));
        for result in [&translated, &refined] {
            assert!(result.contains("0:00:00.50,0:00:03.50"));
        }
        assert_eq!(std::fs::read_to_string(translate).unwrap(), source);
        crate::polish::restore(&polish).unwrap();
        assert_eq!(std::fs::read_to_string(polish).unwrap(), before);
        println!("model: {}", status["model"]);
        println!("translation: {}", translated.lines().find(|line| line.starts_with("Dialogue")).unwrap());
        println!("polish: {}", refined.lines().find(|line| line.starts_with("Dialogue")).unwrap());
    }

    #[test]
    fn subtitle_ai_migrates_old_defaults_and_keeps_explicit_models() {
        let mimo = provider("mimo").unwrap();
        let account = Account { model: "mimo-v2.5-pro".into(), ..Default::default() };
        assert_eq!(configured_model(mimo, &account), "");
        assert_eq!(effective_model(mimo, &account), "mimo-v2.6-flash");
        let mut account = Account { model: "mimo-v2.6-pro".into(), ..Default::default() };
        assert_eq!(effective_model(mimo, &account), "mimo-v2.6-flash");
        account.explicit_model = true;
        assert_eq!(effective_model(mimo, &account), "mimo-v2.6-pro");
        let qwen = provider("qwen").unwrap();
        let mut account = Account { model: "qwen-plus".into(), ..Default::default() };
        assert_eq!(effective_model(qwen, &account), "qwen3.8-flash");
        account.explicit_model = true;
        assert_eq!(effective_model(qwen, &account), "qwen-plus");
        let gemini = provider("gemini").unwrap();
        let mut account = Account { model: "gemini-3.8-flash".into(), ..Default::default() };
        assert_eq!(effective_model(gemini, &account), "gemini-3.1-flash-lite");
        account.explicit_model = true;
        assert_eq!(effective_model(gemini, &account), "gemini-3.8-flash");
    }

    #[test]
    fn subtitle_ai_defaults_use_lightweight_models_and_supported_thinking_levels() {
        for (id, model, field, expected) in [
            ("deepseek", "deepseek-flash", "thinking", json!({"type":"disabled"})),
            ("kimi", "kimi-k2.6", "thinking", json!({"type":"disabled"})),
            ("qwen", "qwen3.8-flash", "enable_thinking", json!(false)),
            ("doubao", "doubao-seed-2-1-lite-260915", "thinking", json!({"type":"disabled"})),
            ("zhipu", "glm-5.3-flash", "reasoning_effort", json!("low")),
            ("openai", "gpt-6-luna", "reasoning_effort", json!("none")),
            ("gemini", "gemini-3.1-flash-lite", "reasoning_effort", json!("minimal")),
            ("mimo", "mimo-v2.6-flash", "thinking", json!({"type":"disabled"})),
            ("anthropic", "claude-haiku-5-5", "thinking", json!({"type":"disabled"})),
        ] {
            let service = provider(id).unwrap();
            assert_eq!(effective_model(service, &Account::default()), model);
            let api = ApiModel::with_key(service, validated_endpoint(service.url).unwrap(), model.into(), Some("test-key".into())).unwrap();
            let body = api.generation_body("字幕测试", true);
            assert_eq!(body[field], expected, "{id}");
            assert_eq!(body["messages"][0]["content"], "字幕测试");
            assert_eq!(body["response_format"]["type"].as_str(), matches!(id, "deepseek" | "mimo").then_some("json_object"));
        }
        let service = provider("custom").unwrap();
        let api = ApiModel::with_key(service, validated_endpoint("https://example.test/v1").unwrap(), "deepseek-flash".into(), None).unwrap();
        assert_eq!(api.generation_body("test", true), json!({
            "model":"deepseek-flash","messages":[{"role":"user","content":"test"}],"stream":false
        }));
    }

    #[test]
    fn deepseek_json_is_enabled_only_on_supported_official_chat_endpoints() {
        let service = provider("deepseek").unwrap();
        for model in ["deepseek-flash", "deepseek-v4-flash", "deepseek-v4-pro"] {
            for endpoint in ["https://api.deepseek.com", "https://api.deepseek.com/v1/"] {
                let api = ApiModel::with_key(service, validated_endpoint(endpoint).unwrap(), model.into(), Some("fixture-key".into())).unwrap();
                let body = api.generation_body("只输出 JSON", true);
                assert_eq!(body["response_format"]["type"], "json_object");
                assert_eq!(body["max_tokens"], 4096);
                assert_eq!(body["thinking"]["type"], "disabled");
                let plain = api.generation_body("Reply OK", false);
                assert!(plain.get("response_format").is_none() && plain.get("max_tokens").is_none());
            }
        }
        for (endpoint, model) in [
            ("https://example.test/v1", "deepseek-flash"),
            ("https://api.deepseek.com:8443/v1", "deepseek-flash"),
            ("https://api.deepseek.com/anthropic", "deepseek-flash"),
            ("https://api.deepseek.com", "other-model"),
        ] {
            let api = ApiModel::with_key(service, validated_endpoint(endpoint).unwrap(), model.into(), Some("fixture-key".into())).unwrap();
            assert!(api.generation_body("只输出 JSON", true).get("response_format").is_none());
        }
    }

    #[test]
    fn subtitle_ai_model_catalog_uses_saved_protocol_and_filters_non_text() {
        let server = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let base = format!("http://{}/v1", server.local_addr().unwrap());
        let worker = thread::spawn(move || {
            let (socket, _) = server.accept().unwrap();
            socket.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
            let mut connection = BufReader::new(socket);
            let mut request = String::new();
            connection.read_line(&mut request).unwrap();
            assert!(request.starts_with("GET /v1/models "));
            let mut headers = String::new();
            loop {
                let mut line = String::new();
                connection.read_line(&mut line).unwrap();
                if line == "\r\n" { break; }
                assert!(!line.is_empty());
                headers.push_str(&line);
            }
            assert!(headers.to_ascii_lowercase().contains("x-api-key: fixture-key"));
            let body = r#"{"data":[{"id":"fixture-text"},{"id":"fixture-tts"},{"id":"fixture-asr"},{"id":"fixture-text"},{"id":"text-embedding-3-small"}]}"#;
            write!(connection.get_mut(), "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", body.len(), body).unwrap();
        });
        let api = ApiModel {
            base: validated_endpoint(&base).unwrap(), model: String::new(),
            key: Some("fixture-key".into()), anthropic: true, llamacpp: false,
        };
        assert_eq!(api_models(&api).unwrap(), ["fixture-text"]);
        worker.join().unwrap();
    }

    #[test]
    fn subtitle_ai_uses_the_provider_protocol() {
        for anthropic in [false, true] {
            let server = TcpListener::bind(("127.0.0.1", 0)).unwrap();
            let base = format!("http://{}/v1", server.local_addr().unwrap());
            let worker = thread::spawn(move || {
                let (socket, _) = server.accept().unwrap();
                socket.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
                let mut connection = BufReader::new(socket);
                let mut request = String::new();
                connection.read_line(&mut request).unwrap();
                assert!(request.starts_with(if anthropic { "POST /v1/messages " } else { "POST /v1/chat/completions " }));
                let mut headers = String::new();
                loop {
                    let mut line = String::new();
                    connection.read_line(&mut line).unwrap();
                    if line == "\r\n" { break; }
                    assert!(!line.is_empty());
                    headers.push_str(&line);
                }
                let lower = headers.to_ascii_lowercase();
                assert!(lower.contains(if anthropic { "x-api-key: fixture-key" } else { "authorization: bearer fixture-key" }));
                let count = lower.lines().find_map(|line| line.strip_prefix("content-length:")).unwrap().trim().parse().unwrap();
                let mut body = vec![0; count];
                connection.read_exact(&mut body).unwrap();
                let request: Value = serde_json::from_slice(&body).unwrap();
                assert_eq!(request["messages"][0]["content"], "字幕测试");
                let body = if anthropic {
                    r#"{"content":[{"type":"text","text":"已翻译"}]}"#
                } else {
                    r#"{"choices":[{"message":{"content":"已翻译"}}]}"#
                };
                write!(connection.get_mut(), "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", body.len(), body).unwrap();
            });
            let api = ApiModel { base: validated_endpoint(&base).unwrap(), model: "fixture-model".into(), key: Some("fixture-key".into()), anthropic, llamacpp: false };
            let conn = Client::builder().no_proxy().timeout(Duration::from_secs(5)).build().unwrap();
            assert_eq!(api.generate(&conn, "字幕测试", false).unwrap(), "已翻译");
            worker.join().unwrap();
        }
    }

    #[test]
    fn subtitle_ai_does_not_accept_credentials_in_service_urls() {
        assert!(validated_endpoint("https://example.com/v1").is_ok());
        assert!(validated_endpoint("http://localhost:1234/v1").is_ok());
        for url in ["http://example.com/v1", "https://user:pass@example.com/v1", "https://example.com/v1?key=abc"] {
            assert!(validated_endpoint(url).is_err(), "{url}");
        }
    }
}
