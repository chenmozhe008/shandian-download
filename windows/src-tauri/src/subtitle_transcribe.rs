//! Local transcription components are installed only on request.
use crate::{subtitle_jobs, tools::{self, ToolProgress}};
use sha2::{Digest, Sha256};
use windows_sys::Win32::System::Threading::BELOW_NORMAL_PRIORITY_CLASS;
use std::{
    fs,
    io::{self, Read, Write},
    os::windows::process::CommandExt,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::Mutex,
    time::{Duration, Instant},
};

const CLI_URL: &str = "https://github.com/ggml-org/whisper.cpp/releases/download/b5907/whisper-bin-x64.zip";
const CLI_SHA: &str = "ecca07b277d943e9b9f4712856a144b857271a6b333104e511e1988e80db582b";
const CLI_SIZE: u64 = 9_168_428;
const MODEL_URL: &str = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.bin";
const MODEL_SHA: &str = "60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe";
const MODEL_SIZE: u64 = 147_951_465;
const NO_WINDOW: u32 = 0x0800_0000;
const NATIVE_FLAGS: u32 = NO_WINDOW | BELOW_NORMAL_PRIORITY_CLASS;
pub const VIDEO_EXTENSIONS: &[&str] = &["mp4", "mkv", "avi", "mov", "flv", "wmv", "webm", "m4v", "ts", "m2ts", "rmvb", "mpg", "mpeg"];
pub const AUDIO_EXTENSIONS: &[&str] = &["mp3", "flac", "wav", "aac", "m4a", "ogg", "oga", "opus", "ape", "wma", "aif", "aiff", "amr", "ac3", "dts", "mka"];
static INSTALL: Mutex<()> = Mutex::new(());

fn root(bin: &Path) -> PathBuf {
    bin.join("whisper")
}

fn ready(bin: &Path) -> bool {
    let dir = root(bin);
    dir.join("cli/whisper-cli.exe").is_file()
        && fs::metadata(dir.join("ggml-base.bin")).is_ok_and(|m| m.len() == MODEL_SIZE)
}

#[tauri::command]
pub fn whisper_ready(state: tauri::State<'_, crate::AppState>) -> bool {
    ready(&state.tools.dir)
}

#[tauri::command]
pub async fn install_whisper(app: tauri::AppHandle, state: tauri::State<'_, crate::AppState>) -> Result<(), String> {
    let bin = state.tools.dir.clone();
    tauri::async_runtime::spawn_blocking(move || install(&app, &bin))
        .await.map_err(|_| "语音转写组件安装未完成".to_owned())?
}

fn install(app: &tauri::AppHandle, bin: &Path) -> Result<(), String> {
    let _lock = INSTALL.try_lock().map_err(|_| "正在安装语音转写组件")?;
    let dir = root(bin);
    fs::create_dir_all(&dir).map_err(|_| "无法创建语音转写工具目录")?;
    let client = reqwest::blocking::Client::builder()
        .connect_timeout(Duration::from_secs(12))
        .timeout(Duration::from_secs(1800))
        .build().map_err(|_| "无法建立下载连接")?;
    let report = |stage: &str, received, total, message| {
        tools::emit(app, ToolProgress {
            key: "whisper".into(),
            stage: stage.into(),
            received,
            total,
            message,
        });
    };
    if !dir.join("cli/whisper-cli.exe").is_file() {
        let zip = dir.join("whisper.zip.part");
        download(&client, CLI_URL, &zip, CLI_SIZE, CLI_SHA, "Whisper 工具", &report)?;
        report("extract", 0, 0, "正在解压 Whisper 工具…".into());
        let temp = Scratch::new(&dir)?;
        let mut archive = zip::ZipArchive::new(fs::File::open(&zip).map_err(|_| "无法读取工具压缩包")?)
            .map_err(|_| "工具压缩包无法打开")?;
        for item in 0..archive.len() {
            let mut member = archive.by_index(item).map_err(|_| "无法读取工具文件")?;
            let Some(path) = member.enclosed_name() else { return Err("工具压缩包含无效路径".into()); };
            let Some(name) = path.file_name().and_then(|s| s.to_str()) else { continue };
            if member.is_dir() || !name.eq_ignore_ascii_case("whisper-cli.exe") && !name.to_ascii_lowercase().ends_with(".dll") {
                continue;
            }
            let mut file = fs::OpenOptions::new().write(true).create_new(true).open(temp.0.join(name))
                .map_err(|_| "工具压缩包含重复文件，或无法解压")?;
            io::copy(&mut member, &mut file).map_err(|_| "无法解压语音转写工具")?;
        }
        if !temp.0.join("whisper-cli.exe").is_file() {
            return Err("工具压缩包缺少 whisper-cli.exe".into());
        }
        report("install", 0, 0, "正在检查 Whisper 工具能否启动…".into());
        let checked = subtitle_jobs::status(Command::new(temp.0.join("whisper-cli.exe")).arg("--help")
            .creation_flags(NO_WINDOW).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()))
            .is_ok_and(|s| s.success());
        if !checked { return Err("Whisper 工具无法启动，请检查 Windows 运行库".into()); }
        fs::rename(&temp.0, dir.join("cli")).map_err(|_| "无法保存语音转写工具")?;
        let _ = fs::remove_file(zip);
    }
    if !ready(bin) {
        let temp = dir.join("ggml-base.bin.part");
        download(&client, MODEL_URL, &temp, MODEL_SIZE, MODEL_SHA, "语音模型", &report)?;
        report("install", 0, 0, "正在安装语音模型…".into());
        fs::rename(&temp, dir.join("ggml-base.bin")).map_err(|_| "无法保存语音模型")?;
    }
    Ok(())
}

/// Keep incomplete bytes for an explicit retry, and verify before installing.
fn download(
    client: &reqwest::blocking::Client,
    url: &str,
    path: &Path,
    size: u64,
    digest: &str,
    name: &str,
    report: &impl Fn(&str, u64, u64, String),
) -> Result<(), String> {
    let mut offset = fs::metadata(path).map(|m| m.len()).unwrap_or(0);
    if offset > size {
        fs::remove_file(path).map_err(|_| "无法清理无效的下载记录")?;
        offset = 0;
    }
    if offset < size {
        report("connect", 0, 0, format!("正在连接，准备下载 {name}…"));
        let mut request = client.get(url).header("Accept-Encoding", "identity");
        if offset > 0 { request = request.header("Range", format!("bytes={offset}-")); }
        let response = request.send().map_err(|_| "下载中断，可重试续传")?;
        let append = match response.status().as_u16() {
            200 => { offset = 0; false }
            206 if offset > 0 => {
                let expected = format!("bytes {offset}-{}/{size}", size - 1);
                if response.headers().get("content-range").and_then(|v| v.to_str().ok()) != Some(expected.as_str()) {
                    return Err(format!("{name}下载返回的续传范围无效"));
                }
                true
            }
            _ => return Err(format!("组件下载失败：HTTP {}", response.status().as_u16())),
        };
        let mut file = fs::OpenOptions::new().create(true).write(true).append(append).truncate(!append)
            .open(path).map_err(|_| "无法写入组件下载文件")?;
        let mut response = response.take(size - offset + 1);
        let mut buf = vec![0; 64 * 1024];
        let mut received = offset;
        let mut last_report = Instant::now();
        let message = format!("正在下载 {name}");
        report("download", received, size, message.clone());
        loop {
            let count = match response.read(&mut buf) {
                Ok(0) => break,
                Ok(count) => count,
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => return Err("下载中断，可重试续传".into()),
            };
            file.write_all(&buf[..count]).map_err(|_| "无法写入组件下载文件")?;
            received += count as u64;
            if received == size || last_report.elapsed() >= Duration::from_millis(250) {
                report("download", received.min(size), size, message.clone());
                last_report = Instant::now();
            }
        }
    }
    let mut file = fs::File::open(path).map_err(|_| "未找到下载文件")?;
    if file.metadata().map(|m| m.len()).unwrap_or(0) != size {
        return Err("组件尚未完整下载，可重试续传".into());
    }
    report("verify", 0, 0, format!("正在校验 {name}…"));
    let mut hash = Sha256::new();
    io::copy(&mut file, &mut hash).map_err(|_| "无法校验下载文件")?;
    if format!("{:x}", hash.finalize()) != digest {
        drop(file);
        let _ = fs::remove_file(path);
        return Err("组件校验失败，请重新下载".into());
    }
    Ok(())
}

struct Scratch(PathBuf);
impl Scratch {
    fn new(folder: &Path) -> Result<Self, String> {
        let path = folder.join(format!(".sd-sub-{:016x}", rand::random::<u64>()));
        fs::create_dir(&path).map_err(|_| "无法建立字幕临时目录")?;
        Ok(Self(path))
    }
}
impl Drop for Scratch {
    fn drop(&mut self) { let _ = fs::remove_dir_all(&self.0); }
}

/// Use an existing sidecar, then a decodable embedded text track, then local ASR.
pub fn source(video: &Path, bin: &Path, progress: impl Fn(&str)) -> Result<PathBuf, String> {
    source_impl(video, bin, false, false, video.with_extension("und.srt"), progress).map(|source| source.path)
}

pub fn original_source(video: &Path, bin: &Path, progress: impl Fn(&str)) -> Result<PathBuf, String> {
    source_impl(video, bin, true, false, video.with_extension("und.srt"), progress).map(|source| source.path)
}

pub(crate) struct SubtitleSource {
    pub(crate) path: PathBuf,
    pub(crate) language: Option<String>,
}

pub(crate) fn local_original_source(video: &Path, bin: &Path, work: &Path, progress: impl Fn(&str)) -> Result<SubtitleSource, String> {
    // Older versions wrote this working transcript next to the video. Read it, but leave it alone.
    let legacy = video.with_extension("und.srt");
    if usable(&legacy) { return Ok(SubtitleSource { path: legacy, language: None }); }
    source_impl(video, bin, true, false, work.join("transcript.srt"), progress)
}

pub(crate) fn local_transcribed_source(video: &Path, bin: &Path, work: &Path, progress: impl Fn(&str)) -> Result<SubtitleSource, String> {
    source_impl(video, bin, true, true, work.join("transcript.srt"), progress)
}

fn stream_language(line: &str) -> Option<String> {
    let (_, stream) = line.split_once("Stream #")?;
    let (index, _) = stream.split_once("):")?;
    let (_, language) = index.rsplit_once('(')?;
    normalized_language(language)
}

fn subtitle_language(language: &str) -> Option<&str> {
    let language = language.split(['-', '_']).next()?;
    Some(match language {
        "eng" => "en",
        "chi" | "zho" => "zh",
        "jpn" => "ja",
        "kor" => "ko",
        "deu" | "ger" => "de",
        "rus" => "ru",
        "fra" | "fre" => "fr",
        "spa" => "es",
        "ita" => "it",
        "por" => "pt",
        "und" | "unk" | "mul" | "zxx" => return None,
        other if (2..=3).contains(&other.len()) && other.bytes().all(|c| c.is_ascii_alphabetic()) => other,
        _ => return None,
    })
}

pub(crate) fn normalized_language(language: &str) -> Option<String> {
    subtitle_language(&language.trim().to_ascii_lowercase()).map(str::to_owned)
}

fn main_audio_language(streams: &str) -> Option<String> {
    streams.lines().find(|line| line.contains("Audio:")).and_then(stream_language)
}

fn media_streams(media: &Path, ffmpeg: &Path) -> io::Result<String> {
    let probe = subtitle_jobs::output(Command::new(ffmpeg).args(["-hide_banner", "-nostdin", "-i"]).arg(media)
        .creation_flags(NO_WINDOW))?;
    Ok(String::from_utf8_lossy(&probe.stderr).into_owned())
}

pub(crate) fn container_language(media: &Path, bin: &Path) -> Option<String> {
    main_audio_language(&media_streams(media, &bin.join("ffmpeg.exe")).ok()?)
}

pub fn local_media(path: &Path) -> bool {
    path.extension().and_then(|ext| ext.to_str()).is_some_and(|ext| {
        VIDEO_EXTENSIONS.iter().chain(AUDIO_EXTENSIONS).any(|known| known.eq_ignore_ascii_case(ext))
    }) && path.is_absolute() && path.is_file()
}

pub fn detect_language(media: &Path, bin: &Path) -> Option<String> {
    detect_language_with_progress(media, bin, None, &|_| {})
}

fn detect_language_with_progress(
    media: &Path, bin: &Path, active: Option<&dyn Fn() -> bool>, progress: &impl Fn(&str),
) -> Option<String> {
    if let Some(language) = container_language(media, bin) {
        return Some(language);
    }
    if !ready(bin) { return None; }
    let wait = |reason| progress(match reason {
        crate::subtitle_cpu::WaitReason::Memory => "可用内存不足，等待检测原声语言…",
        crate::subtitle_cpu::WaitReason::Busy => "等待检测原声语言…",
    });
    let _turn = match active {
        Some(active) => crate::subtitle_cpu::native_while(active, wait)?,
        None => crate::subtitle_cpu::transcription(wait),
    };
    progress("正在检测原声语言…");
    // Inspect a short sample and keep analysis outside the media folder.
    let scratch = Scratch::new(&std::env::temp_dir()).ok()?;
    let wav = scratch.0.join("language.wav");
    if !run_with_flags(Command::new(bin.join("ffmpeg.exe"))
        .args(["-nostdin", "-loglevel", "error", "-filter_threads", "1", "-threads", "1", "-i"]).arg(media)
        .args(["-t", "25", "-map", "0:a:0", "-vn", "-ac", "1", "-ar", "16000"]).arg(&wav), NATIVE_FLAGS) {
        return None;
    }
    if active.is_some_and(|active| !active()) { return None; }
    let dir = root(bin);
    let threads = crate::subtitle_cpu::plan().threads.min(2).to_string();
    let output = subtitle_jobs::output(Command::new(dir.join("cli/whisper-cli.exe")).arg("-m").arg(dir.join("ggml-base.bin"))
        .arg("-f").arg(wav).args(["-l", "auto", "--detect-language", "-ng", "-t", &threads])
        .creation_flags(NATIVE_FLAGS)).ok()?;
    if !output.status.success() { return None; }
    let language = |value: &[u8]| String::from_utf8_lossy(value).lines().find_map(whisper_log_language);
    language(&output.stderr).or_else(|| language(&output.stdout))
}

fn whisper_log_language(line: &str) -> Option<String> {
    let (_, content) = line.split_once("auto-detected language:")?;
    normalized_language(content.split_whitespace().next()?)
}

fn whisper_json_language(data: &serde_json::Value) -> Option<String> {
    // params.language is just the CLI request (normally "auto"). Only result
    // contains the language selected for this transcription.
    normalized_language(data["result"]["language"].as_str()?)
}

fn source_impl(video: &Path, bin: &Path, original: bool, force_transcribe: bool, dest: PathBuf, progress: impl Fn(&str)) -> Result<SubtitleSource, String> {
    if !force_transcribe && usable(&dest) { return Ok(SubtitleSource { path: dest, language: None }); }
    if !force_transcribe && !original {
        if let Some(sub) = crate::polish::find_sub(video) { return Ok(SubtitleSource { path: sub, language: None }); }
    }
    let ffmpeg = bin.join("ffmpeg.exe");
    if !ffmpeg.is_file() { return Err("请先安装 ffmpeg".into()); }
    let parent = dest.parent().ok_or("找不到字幕缓存目录")?;
    let temp = Scratch::new(parent)?;
    let srt = temp.0.join("source.srt");
    if !force_transcribe { progress("正在检查内嵌字幕…"); }
    let streams = media_streams(video, &ffmpeg).map_err(|_| "无法检查视频字幕")?;
    let audio_language = main_audio_language(&streams);
    let tagged_language = audio_language.as_deref();
    if original && !force_transcribe {
        if let Some(audio_language) = tagged_language {
            let mut sidecars = crate::video_files::sidecars(video);
            sidecars.sort();
            let prefix = video.file_stem().map(|name| format!("{}.", name.to_string_lossy())).unwrap_or_default();
            if let Some(source) = sidecars.into_iter().find(|path| {
                let name = path.file_name().and_then(|name| name.to_str()).unwrap_or_default();
                name.strip_prefix(&prefix).filter(|tail| crate::video_files::numbered_ass_tail(tail).is_none())
                    .and_then(|name| name.rsplit_once('.')).is_some_and(|(lang, ext)| {
                    matches!(ext, "srt" | "ass" | "vtt") && !crate::polish::is_bilingual_language(lang)
                        && !(ext == "ass" && short_caption_pair(lang)) && subtitle_language(lang) == Some(audio_language) && usable(path)
                })
            }) { return Ok(SubtitleSource { path: source, language: Some(audio_language.to_owned()) }); }
        }
    }
    for (index, subtitle) in streams.lines().filter(|line| !force_transcribe && line.contains("Subtitle:")).take(16).enumerate() {
        if original && (tagged_language.is_none() || stream_language(subtitle).as_deref() != tagged_language) { continue; }
        let _ = fs::remove_file(&srt);
        if run(Command::new(&ffmpeg).args(["-y", "-nostdin", "-loglevel", "error", "-i"]).arg(video)
            .arg("-map").arg(format!("0:s:{index}")).args(["-c:s", "srt"]).arg(&srt))
            && usable(&srt)
        {
            return move_subtitle(&srt, dest).map(|path| SubtitleSource { path, language: audio_language });
        }
    }
    if !ready(bin) {
        return Err(if force_transcribe {
            "从音轨重新转写需要先在「设置 → 视频工具与字幕」安装本地语音转写"
        } else {
            "文件没有可提取的文本字幕。请在「设置 → 视频工具与字幕」安装本地语音转写"
        }.into());
    }
    let _turn = crate::subtitle_cpu::native_while(&subtitle_jobs::active, |reason| {
        use crate::subtitle_cpu::WaitReason;
        progress(match reason {
            WaitReason::Memory => "可用内存不足，等待转写…",
            WaitReason::Busy => "等待本地语音转写…",
        });
    }).ok_or(subtitle_jobs::CANCELLED)?;
    let threads = crate::subtitle_cpu::plan().threads.to_string();
    progress("正在提取音轨…");
    let wav = temp.0.join("voice.wav");
    if !run_with_flags(Command::new(&ffmpeg)
        .args(["-y", "-nostdin", "-loglevel", "error", "-filter_threads", "1", "-threads", "1", "-i"]).arg(video)
        .args(["-map", "0:a:0", "-vn", "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le"]).arg(&wav), NATIVE_FLAGS) {
        return Err("无法提取可转写的音轨".into());
    }
    progress("正在本地语音转写…");
    let dir = root(bin);
    let prefix = temp.0.join("voice");
    let logged_language = run_whisper(Command::new(dir.join("cli/whisper-cli.exe")).arg("-m").arg(dir.join("ggml-base.bin"))
        .arg("-f").arg(&wav).args(["-l", "auto", "-ng", "-t", &threads, "-nfa", "-sns", "-sow", "-dtw", "base", "-pp", "-osrt", "-ojf", "-of"]).arg(&prefix), &progress)?;
    let output = prefix.with_extension("srt");
    let data = fs::read(prefix.with_extension("json")).ok().and_then(|json| serde_json::from_slice(&json).ok());
    let language = data.as_ref().and_then(whisper_json_language).or(logged_language).or(audio_language);
    if let Some(aligned) = data.as_ref().and_then(whisper_srt) {
        let timed = temp.0.join("aligned.srt");
        if fs::write(&timed, aligned).is_ok() && usable(&timed) {
            return move_subtitle(&timed, dest).map(|path| SubtitleSource { path, language });
        }
    }
    if !usable(&output) { return Err("没有识别出可用语音".into()); }
    move_subtitle(&output, dest).map(|path| SubtitleSource { path, language })
}

fn run_whisper(cmd: &mut Command, progress: &impl Fn(&str)) -> Result<Option<String>, String> {
    use std::io::{BufRead, BufReader};
    let failed = || "Whisper 转写失败，原文件已保留".to_owned();
    let mut child = subtitle_jobs::spawn(cmd.creation_flags(NATIVE_FLAGS).stdin(Stdio::null())
        .stdout(Stdio::null()).stderr(Stdio::piped())).map_err(|_| failed())?;
    let mut language = None;
    if let Some(stderr) = child.stderr.take() {
        let mut last = 0;
        let mut reader = BufReader::new(stderr);
        let mut raw = Vec::new();
        // A non-UTF-8 log line must not stop draining the child's stderr.
        loop {
            raw.clear();
            if !reader.read_until(b'\n', &mut raw).is_ok_and(|count| count > 0) { break; }
            let line = String::from_utf8_lossy(&raw);
            if language.is_none() { language = whisper_log_language(&line); }
            if let Some(percent) = line.split_once("progress =")
                .and_then(|(_, value)| value.trim().strip_suffix('%'))
                .and_then(|value| value.trim().parse::<u8>().ok()) {
                let percent = percent.min(99);
                if percent > last {
                    last = percent;
                    progress(&format!("正在本地语音转写 {percent}%"));
                }
            }
        }
    }
    if !child.wait().is_ok_and(|status| status.success()) { return Err(failed()); }
    Ok(language)
}

fn whisper_srt(data: &serde_json::Value) -> Option<String> {
    let mut cues: Vec<(u64, u64, String)> = Vec::new();
    let mut aligned = false;
    for segment in data.get("transcription")?.as_array()? {
        let text = segment["text"].as_str()?.trim();
        if text.is_empty() || (text.starts_with('[') && text.ends_with(']')) { continue; }
        let from = segment["offsets"]["from"].as_u64()?;
        let to = segment["offsets"]["to"].as_u64()?;
        if to <= from { return None; }
        let mut group = String::new();
        let (mut first, mut last) = (None::<u64>, None::<u64>);
        if let Some(tokens) = segment["tokens"].as_array() {
            for token in tokens {
                let word = token["text"].as_str().unwrap_or_default();
                if word.is_empty() || (word.starts_with('[') && word.ends_with(']')) { continue; }
                let time = token["t_dtw"].as_u64().and_then(|ms| ms.checked_mul(10))
                    .filter(|&ms| ms >= from.saturating_sub(1500) && ms <= to.saturating_add(1500));
                let at_boundary = word.chars().next().is_some_and(|ch| ch.is_whitespace() || (0x2e80..=0x9fff).contains(&(ch as u32)));
                if let (Some(previous), Some(now)) = (last, time) {
                    if at_boundary && now.saturating_sub(previous) >= 1500 && !group.trim().is_empty() {
                        cues.push((first.unwrap_or(from).saturating_sub(180), previous + 280, group.trim().to_owned()));
                        group.clear();
                        first = None;
                    }
                }
                group.push_str(word);
                if let Some(ms) = time {
                    if first.is_none() { first = Some(ms); }
                    last = Some(ms.max(last.unwrap_or(0)));
                }
            }
        }
        if let (Some(start), Some(end)) = (first, last) {
            if !group.trim().is_empty() {
                aligned = true;
                cues.push((start.saturating_sub(180), end + 280, group.trim().to_owned()));
            }
        } else {
            cues.push((from, to, text.to_owned()));
        }
    }
    if !aligned || cues.is_empty() { return None; }
    let mut srt = String::new();
    let stamp = |ms| format!("{:02}:{:02}:{:02},{:03}", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000);
    for (i, (start, end, text)) in cues.iter().enumerate() {
        let end = (*end).max(*start + 500).min(cues.get(i + 1).map_or(u64::MAX, |next| next.0));
        if end <= *start { return None; }
        srt.push_str(&format!("{}\n{} --> {}\n{}\n\n", i + 1, stamp(*start), stamp(end), text));
    }
    Some(srt)
}

#[derive(serde::Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub(crate) enum CaptionExportChoice {
    Copy,
    Overwrite { path: PathBuf, revision: String },
}

#[derive(serde::Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub(crate) enum CaptionExportResult {
    Done { path: PathBuf },
    Conflict { path: PathBuf, revision: Option<String> },
}

fn short_caption_pair(tag: &str) -> bool {
    tag.split_once('-').is_some_and(|(main, secondary)| {
        (matches!(main, "zh" | "en") || matches!(secondary, "zh" | "en"))
            && [main, secondary].iter().all(|code| (2..=3).contains(&code.len()) && code.bytes().all(|b| b.is_ascii_alphabetic()))
    })
}

pub(crate) fn caption_needs_source_language(tag: &str) -> bool {
    matches!(tag, "original" | "und" | "zh-original" | "en-original" | "original-zh" | "original-en")
}

pub(crate) fn local_caption_language(tag: &str, source_language: impl FnOnce() -> Option<String>) -> String {
    match tag {
        tag if caption_needs_source_language(tag) => {
            let detected = source_language().unwrap_or_default().to_ascii_lowercase();
            let code = subtitle_language(&detected).unwrap_or("und");
            tag.split('-').map(|part| if matches!(part, "original" | "und") { code } else { part })
                .collect::<Vec<_>>().join("-")
        }
        pair if short_caption_pair(pair) => pair.to_owned(),
        other => subtitle_language(other).unwrap_or("und").to_owned(),
    }
}

// Different containers (for example shot.mp4 and shot.mkv) can share an output name.
// True marks an unresolved request; it never claims a real destination.
type CaptionWriteKey = (String, bool);

fn local_caption_writes() -> &'static Mutex<std::collections::HashSet<CaptionWriteKey>> {
    static WRITES: std::sync::OnceLock<Mutex<std::collections::HashSet<CaptionWriteKey>>> = std::sync::OnceLock::new();
    WRITES.get_or_init(|| Mutex::new(std::collections::HashSet::new()))
}

struct LocalCaptionWrite(CaptionWriteKey);
impl LocalCaptionWrite {
    fn reserve(parent: &Path, dest: &Path, pending: bool) -> Option<Self> {
        let parent = fs::canonicalize(parent).unwrap_or_else(|_| parent.to_path_buf());
        let key = (parent.join(dest.file_name()?).to_string_lossy().to_lowercase(), pending);
        local_caption_writes().lock().unwrap_or_else(|error| error.into_inner())
            .insert(key.clone()).then(|| Self(key))
    }
}

impl Drop for LocalCaptionWrite {
    fn drop(&mut self) {
        local_caption_writes().lock().unwrap_or_else(|error| error.into_inner()).remove(&self.0);
    }
}

const CAPTION_CONFLICT: &str = "已存在同语言字幕，原文件已保留";
const CAPTION_IN_PROGRESS: &str = "同名字幕正在生成，请稍后重试";

pub(crate) struct LocalCaption<'a> {
    video: &'a Path,
    tag: &'a str,
    scratch: Scratch,
    staged_video: PathBuf,
    reserved: LocalCaptionWrite,
    dest: Option<PathBuf>,
    source_language: Option<String>,
    save_copy: bool,
}

impl<'a> LocalCaption<'a> {
    pub(crate) fn new(video: &'a Path, tag: &'a str, source_language: Option<String>, save_copy: bool) -> Result<Self, String> {
        let parent = video.parent().ok_or("找不到视频目录")?;
        let target_known = source_language.is_some() || !caption_needs_source_language(tag);
        let label = if target_known { local_caption_language(tag, || source_language.clone()) } else { tag.to_owned() };
        let target = video.with_extension(format!("{label}.ass"));
        // Reserve known output names before any transcription. For unknown
        // audio use an in-process intent key only; an existing .und must not
        // prevent publishing a subsequently identified language.
        let reserved = Self::reserve(parent, &target, target_known, save_copy)?;
        let scratch = Scratch::new(parent)?;
        let staged_video = scratch.0.join(video.file_name().ok_or("找不到视频名称")?);
        Ok(Self { video, tag, scratch, staged_video, reserved, dest: target_known.then_some(target), source_language, save_copy })
    }

    fn reserve(parent: &Path, target: &Path, check_exists: bool, save_copy: bool) -> Result<LocalCaptionWrite, String> {
        let reserved = LocalCaptionWrite::reserve(parent, target, !check_exists).ok_or(CAPTION_IN_PROGRESS)?;
        if check_exists {
            match fs::symlink_metadata(target) {
                Ok(_) if !save_copy => return Err(CAPTION_CONFLICT.into()),
                Ok(_) => (),
                Err(err) if err.kind() == io::ErrorKind::NotFound => (),
                Err(_) => return Err("无法检查字幕保存位置，原文件未改动".into()),
            }
        }
        Ok(reserved)
    }

    pub(crate) fn staged_video(&self) -> &Path { &self.staged_video }
    pub(crate) fn work(&self) -> &Path { &self.scratch.0 }
    pub(crate) fn source_language(&self) -> Option<&str> { self.source_language.as_deref() }

    pub(crate) fn resolve_source(&mut self, detected_language: Option<String>) -> Result<(), String> {
        // Explicit selections and a known preflight name remain stable. Fill
        // missing language from the transcription or selected original track.
        if self.source_language.is_none() { self.source_language = detected_language; }
        if self.dest.is_none() {
            let label = local_caption_language(self.tag, || self.source_language.clone());
            let target = self.video.with_extension(format!("{label}.ass"));
            let parent = self.video.parent().ok_or("找不到视频目录")?;
            // Reserve the actual name before subsequent proofread/translation.
            self.reserved = Self::reserve(parent, &target, true, self.save_copy)?;
            self.dest = Some(target);
        }
        Ok(())
    }

    pub(crate) fn publish(
        self, generated: crate::polish::GeneratedSubtitle, look: &crate::engine::SubLook,
        check_active: impl Fn() -> Result<(), String>, progress: impl Fn(&str),
    ) -> Result<crate::polish::GeneratedSubtitle, String> {
        use windows_sys::Win32::Storage::FileSystem::MOVEFILE_WRITE_THROUGH;
        let dest = self.dest.as_ref().ok_or("尚未确定字幕保存位置")?;
        progress("正在应用字幕样式…");
        let staged_caption = self.scratch.0.join("final.ass");
        if generated.path.extension().is_some_and(|ext| ext.eq_ignore_ascii_case("ass")) {
            // Keep the main and secondary ASS lines separate when applying the preset.
            fs::copy(&generated.path, &staged_caption).map_err(|_| "无法准备最终字幕")?;
            crate::videos::restyle_file(&staged_caption, look)?;
        } else {
            crate::videos::write_styled_subtitle(&generated.path, &staged_caption, look)?;
        }
        let saved = |path| crate::polish::GeneratedSubtitle { path, review_skipped: generated.review_skipped, pending_review: generated.pending_review };
        check_active()?;
        match crate::baidu::move_file(&staged_caption, dest, MOVEFILE_WRITE_THROUGH) {
            Ok(()) => return Ok(saved(dest.clone())),
            Err(_) if fs::symlink_metadata(dest).is_ok() => {
                if !self.save_copy { return Err(CAPTION_CONFLICT.into()); }
            }
            Err(_) => return Err("无法保存字幕，请检查目录权限和可用空间".into()),
        }
        // Keep the logical output name reserved for this entire job. In case
        // another process creates a candidate, the atomic move never replaces it.
        let stem = dest.file_stem().ok_or("找不到字幕文件名")?;
        for index in 1..1000 {
            check_active()?;
            let mut name = stem.to_os_string();
            name.push(format!(" ({index}).ass"));
            let path = dest.with_file_name(name);
            match crate::baidu::move_file(&staged_caption, &path, MOVEFILE_WRITE_THROUGH) {
                Ok(()) => return Ok(saved(path)),
                Err(_) if fs::symlink_metadata(&path).is_ok() => continue,
                Err(_) => return Err("无法另存字幕，请检查目录权限和可用空间".into()),
            }
        }
        Err("找不到可用的字幕文件名".into())
    }
}

fn caption_export_language(video: &Path, caption: &Path, source_language: impl FnOnce() -> Option<String>) -> String {
    let video_stem = video.file_stem().unwrap_or_default().to_string_lossy();
    let caption_name = caption.file_name().unwrap_or_default().to_string_lossy();
    let tail = caption_name.strip_prefix(video_stem.as_ref())
        .and_then(|tail| tail.strip_prefix('.')).unwrap_or_default();
    let tag = crate::video_files::numbered_ass_tail(tail).map(|(tag, _)| tag)
        .or_else(|| tail.rsplit_once('.').map(|(tag, _)| tag)).unwrap_or_default();
    local_caption_language(&tag.to_ascii_lowercase(), source_language)
}

fn caption_export_revision(path: &Path) -> Result<Option<Option<String>>, String> {
    use std::os::windows::fs::MetadataExt;
    match fs::symlink_metadata(path) {
        Ok(info) => Ok(Some(crate::video_files::regular(path).ok().map(|_| {
            format!("{:x}-{:x}-{:x}", info.creation_time(), info.last_write_time(), info.len())
        }))),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(_) => Err("无法检查导出位置，原文件未改动".into()),
    }
}

pub(crate) fn caption_for_export(video: &Path) -> Option<PathBuf> {
    let video_stem = video.file_stem()?.to_str()?.to_lowercase();
    let prefix = format!("{video_stem}.");
    let candidates: Vec<_> = crate::video_files::sidecars(video).into_iter().filter_map(|path| {
        if !crate::video_files::regular(&path).is_ok_and(|metadata| metadata.len() > 0)
            || !path.extension().is_some_and(|ext| ["ass", "srt", "vtt"].iter().any(|s| ext.eq_ignore_ascii_case(s))) {
            return None;
        }
        let name = path.file_name()?.to_string_lossy().to_lowercase();
        let tail = name.strip_prefix(&prefix)?;
        let (tag, index) = crate::video_files::numbered_ass_tail(tail).unwrap_or_else(|| {
            (tail.rsplit_once('.').map_or("", |(tag, _)| tag), 0)
        });
        let rank_tag = if index == 0 { name.rsplitn(3, '.').nth(1).unwrap_or_default() } else { tag };
        let rank = if !name.ends_with(".ass") { 2 } else if crate::polish::is_bilingual_language(rank_tag) { 0 } else { 1 };
        Some((rank, tag.to_owned(), index, path))
    }).collect();
    // Keep the preexisting choice across languages. A regenerated copy
    // also supersedes a retained same-language SRT if its base ASS is gone.
    let preferred = candidates.iter().filter(|entry| entry.2 == 0).min_by_key(|entry| entry.0)
        .or_else(|| candidates.iter().min_by_key(|entry| entry.0))?;
    let latest = candidates.iter().filter(|entry| entry.1 == preferred.1 && entry.2 > preferred.2)
        .max_by_key(|entry| entry.2).unwrap_or(preferred);
    Some(latest.3.clone())
}

pub(crate) fn export(video: &Path, bin: &Path, choice: Option<CaptionExportChoice>, active: impl Fn() -> bool, progress: impl Fn(&str)) -> Result<CaptionExportResult, String> {
    let caption = caption_for_export(video).ok_or("找不到可导出的外挂字幕，请先获取或生成字幕")?;
    export_with_caption(video, &caption, bin, None, choice, active, progress)
}

pub(crate) fn export_with_caption(
    video: &Path, caption: &Path, bin: &Path, source_language: Option<&str>,
    choice: Option<CaptionExportChoice>, active: impl Fn() -> bool, progress: impl Fn(&str),
) -> Result<CaptionExportResult, String> {
    use std::io::{BufRead, BufReader};
    use windows_sys::Win32::Storage::FileSystem::{MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH};
    crate::video_files::regular(video).map_err(|_| "视频文件已移动或无法读取")?;
    crate::video_files::regular(caption).map_err(|_| "外挂字幕已移动或无法读取")?;
    let extension = caption.extension().map(|ext| ext.to_string_lossy().to_ascii_lowercase())
        .filter(|ext| matches!(ext.as_str(), "ass" | "srt" | "vtt")).ok_or("外挂字幕格式不支持压制")?;
    let parent = video.parent().ok_or("找不到视频目录")?;
    let stem = video.file_stem().ok_or("找不到视频名称")?.to_string_lossy();
    let cancelled = || "任务已移除，已取消导出".to_owned();
    if !active() { return Err(cancelled()); }
    let language = caption_export_language(video, caption, || {
        source_language.and_then(normalized_language)
            .or_else(|| detect_language_with_progress(video, bin, Some(&active), &progress))
    });
    let target = parent.join(format!("{stem}.{language}.mp4"));
    let copy = matches!(choice, Some(CaptionExportChoice::Copy));
    let overwrite = match choice.as_ref() {
        Some(CaptionExportChoice::Overwrite { path, revision }) if *path == target => Some(revision.as_str()),
        _ => None,
    };
    if !active() { return Err(cancelled()); }
    if !copy {
        if let Some(existing) = caption_export_revision(&target)? {
            if overwrite.is_none() || overwrite != existing.as_deref() {
                return Ok(CaptionExportResult::Conflict { path: target, revision: existing });
            }
        }
    }
    let scratch = Scratch::new(parent)?;
    let caption_name = format!("caption.{extension}");
    fs::copy(caption, scratch.0.join(&caption_name)).map_err(|_| "无法读取外挂字幕")?;
    let ffmpeg = bin.join("ffmpeg.exe");
    let ffmpeg = if ffmpeg.is_file() { ffmpeg } else { PathBuf::from("ffmpeg.exe") };
    let ffprobe = bin.join("ffprobe.exe");
    let duration = subtitle_jobs::output(Command::new(if ffprobe.is_file() { ffprobe } else { PathBuf::from("ffprobe.exe") })
        .creation_flags(NO_WINDOW).args(["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0"])
        .arg(video)).ok().and_then(|out| String::from_utf8_lossy(&out.stdout).trim().parse::<f64>().ok())
        .or_else(|| {
            let info = subtitle_jobs::output(Command::new(&ffmpeg).creation_flags(NO_WINDOW)
                .args(["-hide_banner", "-nostdin", "-i"]).arg(video)).ok()?;
            let info = String::from_utf8_lossy(&info.stderr);
            let duration = info.split_once("Duration:")?.1.split(',').next()?.trim();
            let mut parts = duration.split(':');
            Some(parts.next()?.parse::<f64>().ok()? * 3600.0 + parts.next()?.parse::<f64>().ok()? * 60.0 + parts.next()?.parse::<f64>().ok()?)
        }).filter(|value| value.is_finite() && *value > 0.0);
    // Same-name/revision preflight and cheap duration inspection happen
    // before acquiring the heavy native slot. Release it before publication.
    let turn = crate::subtitle_cpu::native_while(&active, |reason| {
        progress(match reason {
            crate::subtitle_cpu::WaitReason::Memory => "可用内存不足，等待导出视频…",
            crate::subtitle_cpu::WaitReason::Busy => "等待视频压制资源…",
        });
    }).ok_or_else(cancelled)?;
    if !active() { return Err(cancelled()); }
    let encoder_threads = crate::subtitle_cpu::plan().encoding_threads().to_string();
    let mut child = subtitle_jobs::spawn(Command::new(&ffmpeg)
        .creation_flags(NATIVE_FLAGS).current_dir(&scratch.0)
        .args(["-nostdin", "-v", "error", "-progress", "pipe:1", "-nostats",
            "-filter_threads", "1", "-threads", "1", "-i"]).arg(video)
        .args(["-map", "0:v:0", "-map", "0:a?", "-vf"]).arg(format!("subtitles=filename={caption_name}"))
        .args(["-c:v", "libx264", "-threads:v", &encoder_threads, "-x264-params", "lookahead-threads=1",
            "-preset", "fast", "-crf", "21", "-c:a", "aac", "-threads:a", "1", "-movflags", "+faststart", "export.mp4"])
        .stdout(Stdio::piped()).stderr(Stdio::null())).map_err(|_| "无法启动 FFmpeg，请先安装视频工具")?;
    let mut last = 0;
    if let Some(stdout) = child.stdout.take() {
        for line in BufReader::new(stdout).lines().map_while(Result::ok) {
            if !active() {
                let _ = child.kill();
                let _ = child.wait();
                return Err("任务已移除，已取消导出".into());
            }
            if let Some(percent) = duration.and_then(|length| line.strip_prefix("out_time_us=")
                .and_then(|value| value.parse::<f64>().ok()).map(|us| (us / length / 10_000.0) as u8)) {
                let percent = percent.min(99);
                if percent > last {
                    last = percent;
                    progress(&format!("导出视频 {percent}%"));
                }
            }
        }
    }
    if !child.wait().is_ok_and(|status| status.success()) {
        return Err("FFmpeg 压制字幕失败，请检查视频、字幕或 FFmpeg 的字幕滤镜".into());
    }
    drop(turn);
    let source = scratch.0.join("export.mp4");
    if !crate::video_files::regular(&source).is_ok_and(|metadata| metadata.len() > 0) {
        return Err("导出结果为空".into());
    }
    if copy {
        for index in 1..1000 {
            if !active() { return Err("任务已移除，已取消导出".into()); }
            let path = parent.join(format!("{stem}.{language} ({index}).mp4"));
            match crate::baidu::move_file(&source, &path, MOVEFILE_WRITE_THROUGH) {
                Ok(()) => return Ok(CaptionExportResult::Done { path }),
                Err(_) if caption_export_revision(&path)?.is_some() => continue,
                Err(_) => return Err("无法另存视频，请检查目录权限和可用空间".into()),
            }
        }
        return Err("找不到可用的导出文件名".into());
    }
    if !active() { return Err("任务已移除，已取消导出".into()); }
    // Encoders run concurrently; keep the revision check and final overwrite together.
    static PUBLISH: Mutex<()> = Mutex::new(());
    let _publish = PUBLISH.lock().unwrap_or_else(|error| error.into_inner());
    let existing = caption_export_revision(&target)?;
    let flags = match existing {
        Some(revision) if overwrite.is_some() && overwrite == revision.as_deref() => MOVEFILE_WRITE_THROUGH | MOVEFILE_REPLACE_EXISTING,
        Some(revision) => return Ok(CaptionExportResult::Conflict { path: target, revision }),
        None => MOVEFILE_WRITE_THROUGH,
    };
    match crate::baidu::move_file(&source, &target, flags) {
        Ok(()) => Ok(CaptionExportResult::Done { path: target }),
        Err(_) if flags == MOVEFILE_WRITE_THROUGH => {
            if let Some(revision) = caption_export_revision(&target)? {
                Ok(CaptionExportResult::Conflict { path: target, revision })
            } else {
                Err("无法保存视频，请检查目录权限和可用空间".into())
            }
        }
        Err(_) => Err("无法覆盖已有视频，请检查文件是否正在使用；原文件未改动".into()),
    }
}

fn run(cmd: &mut Command) -> bool {
    run_with_flags(cmd, NO_WINDOW)
}

fn run_with_flags(cmd: &mut Command, flags: u32) -> bool {
    subtitle_jobs::status(cmd.creation_flags(flags).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()))
        .is_ok_and(|s| s.success())
}

fn usable(path: &Path) -> bool {
    !crate::engine::parse_subs(path).is_empty()
}

fn move_subtitle(source: &Path, dest: PathBuf) -> Result<PathBuf, String> {
    if dest.exists() { return Err("原字幕已存在，已保留原文件".into()); }
    fs::rename(source, &dest).map_err(|_| "无法保存提取的字幕")?;
    Ok(dest)
}

#[cfg(test)]
mod tests {
    use super::*;

    // Test helper for jobs with a known final tag.
    fn write_local_caption(
        video: &Path, tag: &str, look: &crate::engine::SubLook,
        build: impl FnOnce(&Path) -> Result<crate::polish::GeneratedSubtitle, String>,
        progress: impl Fn(&str),
    ) -> Result<crate::polish::GeneratedSubtitle, String> {
        let mut output = LocalCaption::new(video, tag, None, false)?;
        output.resolve_source(None)?;
        let generated = build(output.staged_video())?;
        output.publish(generated, look, || Ok(()), progress)
    }

    #[test]
    fn whisper_language_uses_the_result_not_the_input_and_can_fall_back_to_logs() {
        let result = serde_json::json!({"params": {"language": "auto"}, "result": {"language": "JA"}});
        assert_eq!(whisper_json_language(&result).as_deref(), Some("ja"));
        let unknown = serde_json::json!({"params": {"language": "en"}, "result": {"language": "und"}});
        assert_eq!(whisper_json_language(&unknown), None);
        assert_eq!(whisper_log_language("whisper_full_with_state: auto-detected language: ko (p = 0.97)").as_deref(), Some("ko"));
        assert_eq!(whisper_log_language("processing inputs: language: auto"), None);
        assert_eq!(main_audio_language("Stream #0:1(JPN): Audio: test").as_deref(), Some("ja"));
        assert_eq!(main_audio_language("Stream #0:1(zxx): Audio: no linguistic content"), None);
    }

    #[test]
    fn whisper_alignment_splits_pauses_without_dropping_words() {
        let json = serde_json::json!({"transcription":[
            {"text":"First phrase. Next line.","offsets":{"from":0,"to":6000},"tokens":[
                {"text":"[_BEG_]","t_dtw":0},{"text":" First","t_dtw":100},
                {"text":" phrase.","t_dtw":120},{"text":" Next","t_dtw":450},{"text":" line.","t_dtw":490}
            ]},
            {"text":"No timing tokens here.","offsets":{"from":6500,"to":7200}}
        ]});
        let result = whisper_srt(&json).unwrap();
        assert!(result.contains("00:00:00,820 --> 00:00:01,480\nFirst phrase."));
        assert!(result.contains("00:00:04,320 --> 00:00:05,180\nNext line."));
        assert!(result.contains("00:00:06,500 --> 00:00:07,200\nNo timing tokens here."));
        assert!(whisper_srt(&serde_json::json!({"transcription":[{"text":"word","offsets":{"from":0,"to":1000}}]})).is_none());
    }

    #[test]
    #[ignore = "requires installed Whisper and a spoken audio fixture"]
    fn transcribes_a_real_voice_track_before_export() {
        let bin = PathBuf::from(std::env::var_os("SHANDIAN_TEST_WHISPER_BIN").expect("installed tools"));
        let voice = PathBuf::from(std::env::var_os("SHANDIAN_TEST_VOICE").expect("spoken fixture"));
        let scratch = Scratch::new(&std::env::temp_dir()).unwrap();
        let video = scratch.0.join("语音 clip.mp4");
        let ffmpeg = bin.join("ffmpeg.exe");
        assert!(run(Command::new(&ffmpeg).args([
            "-y", "-f", "lavfi", "-i", "color=c=black:s=320x180:r=25", "-i",
        ]).arg(voice).args(["-c:v", "libx264", "-pix_fmt", "yuv420p", "-shortest"]).arg(&video)));

        let before = fs::read(&video).unwrap();
        let subtitle = source(&video, &bin, |_| {}).unwrap();
        let cues = fs::read_to_string(&subtitle).unwrap();
        let transcript = cues.to_lowercase();
        println!("{cues}");
        assert!(transcript.contains("harbor") || transcript.contains("harbour"));
        assert!(transcript.contains("lantern"));
        assert!(cues.matches(" --> ").count() >= 2);

        let CaptionExportResult::Done { path: rendered } = export(&video, &bin, None, || true, |_| {}).unwrap()
            else { panic!("unexpected export conflict"); };
        assert!(rendered.is_file());
        assert_eq!(fs::read(video).unwrap(), before);
    }

    #[test]
    #[ignore = "requires installed Whisper and an English audio fixture"]
    fn local_generation_recovers_language_from_full_whisper() {
        let bin = PathBuf::from(std::env::var_os("SHANDIAN_TEST_WHISPER_BIN").expect("installed tools"));
        let voice = PathBuf::from(std::env::var_os("SHANDIAN_TEST_VOICE").expect("spoken fixture"));
        let scratch = Scratch::new(&std::env::temp_dir()).unwrap();
        let media = scratch.0.join("spoken.wav");
        fs::copy(voice, &media).unwrap();
        assert_eq!(container_language(&media, &bin), None);

        let mut output = LocalCaption::new(&media, "original", None, false).unwrap();
        let source = local_original_source(&media, &bin, output.work(), |_| {}).unwrap();
        assert_eq!(source.language.as_deref(), Some("en"));
        output.resolve_source(source.language).unwrap();
        assert_eq!(output.source_language(), Some("en"));
        let done = output.publish(crate::polish::GeneratedSubtitle { path: source.path, review_skipped: 0, pending_review: None },
            &crate::videos::VideoOptions::default().look(), || Ok(()), |_| {}).unwrap();
        assert_eq!(done.path, media.with_extension("en.ass"));
        assert!(fs::read_to_string(done.path).unwrap().contains("Dialogue:"));
        assert_eq!(fs::read_dir(&scratch.0).unwrap().count(), 2);
    }

    #[test]
    #[ignore = "requires a real ffmpeg at SHANDIAN_TEST_FFMPEG"]
    fn local_generation_keeps_only_the_final_caption() {
        let exe = std::env::var_os("SHANDIAN_TEST_FFMPEG").expect("set SHANDIAN_TEST_FFMPEG");
        let bin = Path::new(&exe).parent().unwrap();
        let scratch = Scratch::new(&std::env::temp_dir()).unwrap();
        let media_dir = scratch.0.join("media");
        fs::create_dir(&media_dir).unwrap();
        let video = media_dir.join("测试 clip.mkv");
        let embedded = scratch.0.join("input.srt");
        fs::write(&embedded, "1\n00:00:00,000 --> 00:00:00,800\n日本語のセリフ\n").unwrap();
        assert!(run(Command::new(&exe).args([
            "-y","-f","lavfi","-i","color=c=black:s=320x180:r=25:d=1",
            "-f","lavfi","-i","sine=frequency=440:duration=1","-i",
        ]).arg(&embedded).args(["-map","0:v","-map","1:a","-map","2:s","-c:v","libx264","-c:a","aac",
            "-c:s","srt","-metadata:s:a:0","language=jpn","-metadata:s:s:0","language=jpn"]).arg(&video)));
        let original = fs::read(&video).unwrap();
        let tag = local_caption_language("zh-original", || detect_language(&video, bin));
        assert_eq!(tag, "zh-ja");
        let look = crate::videos::VideoOptions::default().look();
        let result = write_local_caption(&video, &tag, &look, |staged| {
            let work = staged.parent().unwrap();
            let source = local_original_source(&video, bin, work, |_| {})?;
            assert_eq!(source.language.as_deref(), Some("ja"));
            assert_eq!(source.path, work.join("transcript.srt"));
            assert!(fs::read_to_string(&source.path).unwrap().contains("日本語のセリフ"));
            let path = staged.with_extension("zh-original.ass");
            let (header, primary, secondary) = crate::engine::subtitle_style(1.0, false, "", "");
            fs::write(&path, format!("{header}Dialogue: 0,0:00:00.00,0:00:00.80,Default,,0,0,0,,{primary}测试译文\\N{secondary}日本語のセリフ\n")).unwrap();
            Ok(crate::polish::GeneratedSubtitle { path, review_skipped: 0, pending_review: None })
        }, |_| {}).unwrap();
        assert_eq!(result.path, video.with_extension("zh-ja.ass"));
        let subtitle = fs::read_to_string(&result.path).unwrap();
        let line = subtitle.lines().find(|line| line.starts_with("Dialogue:")).unwrap();
        assert!(line.find("测试译文").unwrap() < line.find("\\N").unwrap());
        assert!(line.find("\\N").unwrap() < line.find("日本語のセリフ").unwrap());
        assert_eq!(fs::read(&video).unwrap(), original);
        assert!(write_local_caption(&video, &tag, &look, |_| panic!("same language must not overwrite"), |_| {}).is_err());
        assert!(write_local_caption(&video, "en-ja", &look, |staged| {
            fs::write(staged.with_extension("transcript.srt"), "test work").unwrap();
            Err("test error".into())
        }, |_| {}).is_err());
        let mut visible: Vec<_> = fs::read_dir(&media_dir).unwrap().map(|e| e.unwrap().path()).collect();
        visible.sort();
        let mut expected = vec![video, result.path];
        expected.sort();
        assert_eq!(visible, expected);
    }

    #[test]
    fn local_caption_resolves_unknown_language_before_atomic_publication() {
        let scratch = Scratch::new(&std::env::temp_dir()).unwrap();
        let video = scratch.0.join("clip.mp4");
        let und = video.with_extension("und.ass");
        fs::write(&und, "keep legacy unknown caption").unwrap();
        let known = video.with_extension("ja.ass");
        fs::write(&known, "keep existing Japanese caption").unwrap();

        {
            let mut output = LocalCaption::new(&video, "original", None, false).unwrap();
            assert!(output.dest.is_none());
            let collision = output.resolve_source(Some("ja".into()));
            assert!(matches!(collision, Err(ref message) if message == CAPTION_CONFLICT));
        }
        assert_eq!(fs::read_to_string(&known).unwrap(), "keep existing Japanese caption");

        let mut output = LocalCaption::new(&video, "original", None, false).unwrap();
        output.resolve_source(Some("ko".into())).unwrap();
        assert_eq!(output.source_language(), Some("ko"));
        let source = output.work().join("voice.srt");
        fs::write(&source, "1\n00:00:00,000 --> 00:00:00,900\n한국어\n").unwrap();
        let original_work = output.work().to_path_buf();
        let generated = crate::polish::GeneratedSubtitle { path: source, review_skipped: 0, pending_review: None };
        let result = output.publish(generated, &crate::videos::VideoOptions::default().look(), || Ok(()), |_| {}).unwrap();
        assert_eq!(result.path, video.with_extension("ko.ass"));
        assert!(fs::read_to_string(result.path).unwrap().contains("한국어"));
        assert_eq!(fs::read_to_string(&und).unwrap(), "keep legacy unknown caption");
        assert!(!original_work.exists());

        let mut translated = LocalCaption::new(&video, "zh-original", None, false).unwrap();
        translated.resolve_source(Some("ko".into())).unwrap();
        assert_eq!(translated.dest.as_deref(), Some(video.with_extension("zh-ko.ass").as_path()));
        assert!(matches!(LocalCaption::new(&video, "original", Some("ja".into()), false),
                         Err(ref message) if message == CAPTION_CONFLICT));
    }

    #[test]
    fn local_caption_regeneration_saves_consecutive_copies_without_replacing_originals() {
        let scratch = Scratch::new(&std::env::temp_dir()).unwrap();
        let video = scratch.0.join("episode.cut.mp4");
        let original = video.with_extension("zh-ja.ass");
        let look = crate::videos::VideoOptions::default().look();
        fs::write(&video, b"original media").unwrap();
        fs::write(&original, b"first subtitle bytes").unwrap();

        let generate = |language: Option<String>, dialogue: &str| {
            let mut output = LocalCaption::new(&video, "zh-original", language, true).unwrap();
            output.resolve_source(Some("ja".into())).unwrap();
            assert_eq!(output.source_language(), Some("ja"));
            let source = output.work().join("new.srt");
            fs::write(&source, format!("1\n00:00:00,000 --> 00:00:00,900\n{dialogue}\n")).unwrap();
            let generated = crate::polish::GeneratedSubtitle { path: source, review_skipped: 2, pending_review: None };
            output.publish(generated, &look, || Ok(()), |_| {}).unwrap()
        };

        let first = generate(Some("ja".into()), "first regenerated caption");
        let second = generate(None, "second regenerated caption");
        assert_eq!(first.path, video.with_extension("zh-ja (1).ass"));
        assert_eq!(second.path, video.with_extension("zh-ja (2).ass"));
        assert_eq!(first.review_skipped, 2);
        assert!(fs::read_to_string(&first.path).unwrap().contains("first regenerated caption"));
        assert!(fs::read_to_string(&second.path).unwrap().contains("second regenerated caption"));
        assert_eq!(caption_export_language(&video, &second.path, || Some("en".into())), "zh-ja");
        assert_eq!(fs::read(&video).unwrap(), b"original media");
        assert_eq!(fs::read(&original).unwrap(), b"first subtitle bytes");
        assert!(matches!(LocalCaption::new(&video, "zh-original", Some("ja".into()), false),
            Err(ref message) if message == CAPTION_CONFLICT));
    }

    #[test]
    fn local_caption_copy_does_not_replace_destination_created_during_generation() {
        let scratch = Scratch::new(&std::env::temp_dir()).unwrap();
        let video = scratch.0.join("clip.mp4");
        let main = video.with_extension("en.ass");
        let numbered = video.with_extension("en (1).ass");
        let look = crate::videos::VideoOptions::default().look();
        let mut output = LocalCaption::new(&video, "en", None, true).unwrap();
        output.resolve_source(None).unwrap();
        let source = output.work().join("voice.srt");
        fs::write(&source, "1\n00:00:00,000 --> 00:00:00,900\nHello\n").unwrap();
        let generated = crate::polish::GeneratedSubtitle { path: source, review_skipped: 0, pending_review: None };
        let result = output.publish(generated, &look, || Ok(()), |_| {
            fs::write(&main, b"concurrent base").unwrap();
            fs::write(&numbered, b"concurrent copy").unwrap();
        }).unwrap();
        assert_eq!(result.path, video.with_extension("en (2).ass"));
        assert_eq!(caption_export_language(&video, &result.path, || None), "en");
        assert_eq!(fs::read(&main).unwrap(), b"concurrent base");
        assert_eq!(fs::read(&numbered).unwrap(), b"concurrent copy");
    }

    #[test]
    fn local_caption_copy_stops_when_removed_between_base_conflict_and_copy() {
        let dir = Scratch::new(&std::env::temp_dir()).unwrap();
        let video = dir.0.join("clip.mkv");
        let base = video.with_extension("en.ass");
        fs::write(&base, b"existing caption").unwrap();
        let mut output = LocalCaption::new(&video, "en", None, true).unwrap();
        output.resolve_source(None).unwrap();
        let source = output.work().join("voice.srt");
        fs::write(&source, "1\n00:00:00,000 --> 00:00:00,900\nHello\n").unwrap();
        let checks = std::cell::Cell::new(0);
        let result = output.publish(crate::polish::GeneratedSubtitle { path: source, review_skipped: 0, pending_review: None },
            &crate::videos::VideoOptions::default().look(), || {
                checks.set(checks.get() + 1);
                if checks.get() == 1 { Ok(()) } else { Err("cancelled".into()) }
            }, |_| {});
        assert!(matches!(result, Err(ref message) if message == "cancelled"));
        assert_eq!(checks.get(), 2);
        assert_eq!(fs::read(&base).unwrap(), b"existing caption");
        assert!(!video.with_extension("en (1).ass").exists());
    }

    #[test]
    fn local_caption_export_prefers_latest_copy_in_the_previously_selected_language() {
        let scratch = Scratch::new(&std::env::temp_dir()).unwrap();
        let video = scratch.0.join("match.part.mkv");
        fs::write(&video, b"media").unwrap();
        let original = video.with_extension("zh-en.ass");
        let older = video.with_extension("zh-en (2).ass");
        let latest = video.with_extension("zh-en (10).ass");
        let other = video.with_extension("en-zh (20).ass");
        let malformed = video.with_extension("zh-en (010).ass");
        let unrelated = video.with_extension("meeting notes (15).ass");
        let misleading = video.with_extension("unknown (12).ass");
        for path in [&original, &older, &latest, &other, &malformed, &unrelated, &misleading] {
            fs::write(path, b"some captions").unwrap();
        }
        let sidecars = crate::video_files::sidecars(&video);
        for path in [&original, &older, &latest, &other] { assert!(sidecars.contains(path)); }
        for path in [&malformed, &unrelated, &misleading] { assert!(!sidecars.contains(path)); }
        assert_eq!(caption_for_export(&video), Some(latest.clone()));
        fs::remove_file(&original).unwrap();
        let retained_source = video.with_extension("zh-en.srt");
        fs::write(&retained_source, b"original format").unwrap();
        assert_eq!(caption_for_export(&video), Some(latest.clone()));
        fs::remove_file(retained_source).unwrap();
        let guessed = caption_for_export(&video).unwrap();
        assert!(guessed == latest || guessed == other);
        assert_eq!(caption_export_language(&video, &latest, || None), "zh-en");
    }

    #[test]
    fn local_caption_rejects_in_flight_same_stem_and_releases_failed_work() {
        let scratch = Scratch::new(&std::env::temp_dir()).unwrap();
        let video = scratch.0.join("same.mp4");
        let other = scratch.0.join("same.mkv");
        let look = crate::videos::VideoOptions::default().look();
        let failed = write_local_caption(&video, "en", &look, |_| {
            let collision = write_local_caption(&other, "en", &look,
                |_| panic!("a second job must not start for the same output"), |_| {});
            assert!(matches!(collision, Err(ref message) if message.contains("正在生成")));
            let separate = write_local_caption(&other, "ja", &look,
                |_| Err("different language ran".into()), |_| {});
            assert!(matches!(separate, Err(ref message) if message == "different language ran"));
            Err("first job failed".into())
        }, |_| {});
        assert!(matches!(failed, Err(ref message) if message == "first job failed"));
        let retry = write_local_caption(&other, "en", &look,
            |_| Err("retry ran".into()), |_| {});
        assert!(matches!(retry, Err(ref message) if message == "retry ran"));
        assert!(fs::read_dir(&scratch.0).unwrap().next().is_none());
    }

    #[test]
    fn export_returns_existing_target_before_starting_native_work() {
        let scratch = Scratch::new(&std::env::temp_dir()).unwrap();
        let video = scratch.0.join("video.mp4");
        let caption = video.with_extension("en.srt");
        let target = video.with_extension("en.mp4");
        fs::write(&video, b"not opened: conflict comes first").unwrap();
        fs::write(&caption, b"not opened either").unwrap();
        fs::write(&target, b"keep existing").unwrap();
        let result = export_with_caption(&video, &caption, &scratch.0, None, None, || true,
            |_| panic!("known collision must not queue or launch a child")).unwrap();
        assert!(matches!(result, CaptionExportResult::Conflict { path, .. } if path == target));
        assert_eq!(fs::read(&target).unwrap(), b"keep existing");
        assert_eq!(fs::read_dir(&scratch.0).unwrap().count(), 3);
    }

    #[test]
    fn export_uses_ordered_subtitle_language_codes() {
        let video = Path::new("video.test.mkv");
        for (suffix, source, expected) in [
            ("zh-en.ass", None, "zh-en"), ("en-zh.ass", None, "en-zh"),
            ("zh-original.ass", Some("JPN"), "zh-ja"), ("original-zh.ass", Some("ja"), "ja-zh"),
            ("en-original.ass", Some("ja"), "en-ja"), ("und.ass", Some("ja"), "ja"),
            ("zh-Hans.srt", None, "zh"), ("en-original.ass", None, "en-und"),
            ("zh-ja.ass", None, "zh-ja"), ("ja-zh.ass", None, "ja-zh"), ("en-ja.ass", None, "en-ja"),
        ] {
            assert_eq!(caption_export_language(video, &video.with_extension(suffix), || source.map(str::to_owned)), expected);
        }
    }

    #[test]
    #[ignore = "requires a real libass-enabled ffmpeg at SHANDIAN_TEST_FFMPEG"]
    fn independent_exports_and_concurrent_overwrite_keep_their_outputs_safe() {
        let exe = PathBuf::from(std::env::var_os("SHANDIAN_TEST_FFMPEG").unwrap());
        let tools = exe.parent().unwrap();
        let scratch = Scratch::new(&std::env::temp_dir()).unwrap();
        let first = scratch.0.join("并发 A.mp4");
        let second = scratch.0.join("并发 B.mp4");
        assert!(run(Command::new(&exe).args([
            "-f","lavfi","-i","color=c=black:s=320x180:r=25:d=1","-c:v","libx264","-pix_fmt","yuv420p",
        ]).arg(&first)));
        fs::copy(&first, &second).unwrap();
        let original = fs::read(&first).unwrap();
        let captions = [first.with_extension("en.srt"), second.with_extension("en.srt")];
        for caption in &captions {
            fs::write(caption, "1\n00:00:00,000 --> 00:00:00,900\nA synthetic test.\n").unwrap();
        }
        std::thread::scope(|scope| {
            let a = scope.spawn(|| export_with_caption(&first, &captions[0], tools, None, None, || true, |_| {}));
            let b = scope.spawn(|| export_with_caption(&second, &captions[1], tools, None, None, || true, |_| {}));
            for (job, expected) in [(a,first.with_extension("en.mp4")), (b,second.with_extension("en.mp4"))] {
                assert!(matches!(job.join().unwrap(), Ok(CaptionExportResult::Done { path }) if path == expected));
            }
        });
        let target = first.with_extension("en.mp4");
        let revision = caption_export_revision(&target).unwrap().flatten().unwrap();
        let replace = || {
            export_with_caption(&first, &captions[0], tools, None,
                Some(CaptionExportChoice::Overwrite { path: target.clone(), revision: revision.clone() }),
                || true, |_| {})
        };
        std::thread::scope(|scope| {
            let a = scope.spawn(&replace);
            let b = scope.spawn(&replace);
            let results = [a.join().unwrap().unwrap(), b.join().unwrap().unwrap()];
            assert_eq!(results.iter().filter(|out| matches!(out, CaptionExportResult::Done { .. })).count(), 1);
            assert_eq!(results.iter().filter(|out| matches!(out, CaptionExportResult::Conflict { .. })).count(), 1);
        });
        assert_eq!(fs::read(&first).unwrap(), original);
        assert_eq!(fs::read(&second).unwrap(), original);
    }

    #[test]
    #[ignore = "requires a real libass-enabled ffmpeg at SHANDIAN_TEST_FFMPEG"]
    fn exports_a_styled_copy_without_overwriting_existing_files() {
        let exe = std::env::var_os("SHANDIAN_TEST_FFMPEG").expect("set SHANDIAN_TEST_FFMPEG");
        let tools = Path::new(&exe).parent().unwrap();
        let scratch = Scratch::new(&std::env::temp_dir()).unwrap();
        let video = scratch.0.join("示例 clip.mp4");
        assert!(run(Command::new(&exe).args([
            "-y","-f","lavfi","-i","color=c=black:s=320x180:r=25:d=1","-c:v","libx264","-pix_fmt","yuv420p"
        ]).arg(&video)));
        let selected = video.with_extension("zh-original.ass");
        let (header, primary, secondary) = crate::engine::subtitle_style(1.0, true, "#F2C25C", "#FFFFFF");
        let caption_content = format!("{header}Dialogue: 0,0:00:00.00,0:00:00.90,Default,,0,0,0,,{primary}测试字幕\\N{secondary}Test caption\n");
        fs::write(&selected, &caption_content).unwrap();
        let other = video.with_extension("zh.srt");
        fs::write(&other, "1\n00:00:00,000 --> 00:00:00,900\nA distinct alternative subtitle\n").unwrap();
        let original = fs::read(&video).unwrap();
        let first = scratch.0.join("示例 clip.zh-en.mp4");
        fs::write(&first, b"keep this").unwrap();
        let previous_copy = scratch.0.join("示例 clip.zh-en (1).mp4");
        fs::write(&previous_copy, b"keep this too").unwrap();
        let updates = std::cell::RefCell::new(Vec::new());
        let CaptionExportResult::Conflict { path: existing, revision: Some(revision) } =
            export_with_caption(&video, &selected, tools, Some("en"), None, || true, |_| panic!("a conflict must stop before encoding")).unwrap()
            else { panic!("expected export conflict"); };
        assert_eq!(existing, first);
        let CaptionExportResult::Done { path } =
            export_with_caption(&video, &selected, tools, Some("en"), Some(CaptionExportChoice::Copy), || true,
                |message| updates.borrow_mut().push(message.to_owned())).unwrap()
            else { panic!("numbered copy must not prompt"); };
        assert_eq!(path.file_name().unwrap(), "示例 clip.zh-en (2).mp4");
        assert_eq!(fs::read(&previous_copy).unwrap(), b"keep this too");
        assert_eq!(fs::read(&first).unwrap(), b"keep this");
        assert_eq!(fs::read(&video).unwrap(), original);
        assert_eq!(fs::read_to_string(&selected).unwrap(), caption_content);
        assert!(updates.borrow().iter().any(|message| message.contains('%')));
        let frame = |path: &Path| Command::new(&exe).args(["-v","error","-ss","0.4","-i"])
            .arg(path).args(["-frames:v","1","-c:v","rawvideo","-threads:v","1","-f","md5","-"]).output().unwrap();
        let plain = frame(&video);
        let burned = frame(&path);
        assert!(plain.status.success() && burned.status.success(), "source: {}; output: {}",
            String::from_utf8_lossy(&plain.stderr), String::from_utf8_lossy(&burned.stderr));
        assert_ne!(plain.stdout, burned.stdout, "the export must contain visible captions");
        let CaptionExportResult::Done { path: overwritten } =
            export_with_caption(&video, &selected, tools, Some("en"),
                Some(CaptionExportChoice::Overwrite { path: first.clone(), revision }), || true, |_| {}).unwrap()
            else { panic!("confirmed overwrite should succeed"); };
        assert_eq!(overwritten, first);
        assert_eq!(burned.stdout, frame(&overwritten).stdout);
        fs::write(&first, b"another process updated the export").unwrap();
        let CaptionExportResult::Conflict { revision: Some(current), .. } =
            export_with_caption(&video, &selected, tools, Some("en"),
                Some(CaptionExportChoice::Overwrite { path: first.clone(), revision: "obsolete".into() }),
                || true, |_| panic!("a changed destination needs a fresh choice")).unwrap()
            else { panic!("stale overwrite permission must be rejected"); };
        assert_ne!(current, "obsolete");
        assert_eq!(fs::read(&first).unwrap(), b"another process updated the export");
        let CaptionExportResult::Done { path: alternative } =
            export_with_caption(&video, &other, tools, None, None, || true, |_| {}).unwrap()
            else { panic!("different subtitle language should not conflict"); };
        assert_eq!(alternative.file_name().unwrap(), "示例 clip.zh.mp4");
        assert_ne!(burned.stdout, frame(&alternative).stdout, "the export must use the task's selected sidecar");
    }

    #[test]
    #[ignore = "requires an ffmpeg executable at SHANDIAN_TEST_FFMPEG"]
    fn extracts_embedded_text_and_preserves_original_video() {
        let exe = std::env::var_os("SHANDIAN_TEST_FFMPEG").expect("set SHANDIAN_TEST_FFMPEG");
        let scratch = Scratch::new(&std::env::temp_dir()).unwrap();
        let bin = scratch.0.join("bin");
        fs::create_dir(&bin).unwrap();
        fs::copy(exe, bin.join("ffmpeg.exe")).unwrap();
        let video = scratch.0.join("sample.mp4");
        let srt = scratch.0.join("input.srt");
        fs::write(&srt, "1\n00:00:00,000 --> 00:00:01,000\nA real embedded text track.\n").unwrap();
        assert!(run(Command::new(bin.join("ffmpeg.exe")).args([
            "-y", "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i", "color=c=black:s=64x64:d=1",
            "-i",
        ]).arg(&srt).args(["-c:v", "mpeg4", "-c:s", "mov_text"]).arg(&video)));
        let before = fs::read(&video).unwrap();
        let extracted = source(&video, &bin, |_| {}).unwrap();
        assert_eq!(extracted, scratch.0.join("sample.und.srt"));
        assert!(fs::read_to_string(extracted).unwrap().contains("A real embedded text track."));
        assert_eq!(fs::read(video).unwrap(), before);
    }
}
