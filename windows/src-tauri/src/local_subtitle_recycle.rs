use serde::Serialize;
use std::{
    collections::HashSet,
    fs::{self, OpenOptions},
    io,
    os::windows::{ffi::{OsStrExt, OsStringExt}, fs::OpenOptionsExt, io::AsRawHandle},
    path::{Component, Path, PathBuf, Prefix},
    sync::{Arc, Mutex},
};
use windows::{
    core::{implement, Error, Ref, Result as WinResult, HRESULT, PCWSTR},
    Win32::{
        Foundation::{E_ABORT, E_NOTIMPL},
        System::Com::{CoCreateInstance, CoInitializeEx, CoTaskMemFree, CoUninitialize, CLSCTX_ALL, COINIT_APARTMENTTHREADED},
        UI::Shell::{
            FileOperation, IFileOperation, IFileOperationProgressSink, IFileOperationProgressSink_Impl,
            IShellItem, SHCreateItemFromParsingName, FOFX_EARLYFAILURE, FOFX_RECYCLEONDELETE,
            FOF_ALLOWUNDO, FOF_NOCONFIRMATION, FOF_NOERRORUI, FOF_NORECURSION, FOF_SILENT, SIGDN_FILESYSPATH,
            TSF_DELETE_RECYCLE_IF_POSSIBLE,
        },
    },
};
use windows_sys::Win32::{
    Foundation::{ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND},
    Storage::FileSystem::{
        GetDriveTypeW, GetFileInformationByHandle, BY_HANDLE_FILE_INFORMATION, FILE_ATTRIBUTE_DIRECTORY,
        FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_OPEN_REPARSE_POINT, FILE_READ_ATTRIBUTES,
    },
};

const MAX_SUBTITLES: usize = 32;
const NOT_ATTEMPTED: &str = "有文件无法安全回收，未移动此文件";

#[derive(Debug, Serialize)]
#[serde(rename_all = "lowercase")]
enum RecycleStatus {
    Recycled,
    Missing,
    Failed,
}

#[derive(Debug, Serialize)]
struct RecycleItem {
    path: String,
    status: RecycleStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct RecycleReport {
    items: Vec<RecycleItem>,
}

fn valid_name(name: &str) -> bool {
    if name.is_empty()
        || name.ends_with(['.', ' '])
        || name.chars().any(|c| c.is_control() || matches!(c, '<' | '>' | ':' | '"' | '|' | '?' | '*'))
    {
        return false;
    }
    let base = name.split('.').next().unwrap_or_default().trim_end().to_ascii_uppercase();
    !matches!(base.as_str(), "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$")
        && !base.strip_prefix("COM").or_else(|| base.strip_prefix("LPT"))
            .is_some_and(|n| matches!(n, "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9" | "¹" | "²" | "³"))
}

fn windows_path(value: &str, directory: bool) -> Result<PathBuf, String> {
    let mut path = value.replace('/', "\\");
    // Shell parsing uses ordinary DOS and UNC paths. Strip the verbatim prefix only for
    // those two forms and only when the remaining path obeys the ordinary name rules.
    if let Some(tail) = path.strip_prefix(r"\\?\") {
        path = match tail.split_once('\\') {
            Some((prefix, rest)) if prefix.eq_ignore_ascii_case("UNC") => format!("\\\\{rest}"),
            Some((drive, _)) if drive.len() == 2 && drive.ends_with(':') => tail.to_owned(),
            _ => return Err("不支持设备路径".into()),
        };
    }
    if path.encode_utf16().count() >= 260 {
        return Err("文件路径过长，暂不支持通过此菜单操作".into());
    }
    let (root, tail) = if path.starts_with(r"\\") {
        let mut parts = path[2..].splitn(3, '\\');
        let server = parts.next().unwrap_or_default();
        let share = parts.next().unwrap_or_default();
        if !valid_name(server) || !valid_name(share) {
            return Err("网络共享路径无效".into());
        }
        (2 + server.len() + 1 + share.len(), parts.next().unwrap_or_default())
    } else {
        let bytes = path.as_bytes();
        if bytes.len() < 3 || !bytes[0].is_ascii_alphabetic() || &bytes[1..3] != b":\\" {
            return Err("需要完整的 Windows 文件路径".into());
        }
        (3, &path[3..])
    };
    let tail = if directory { tail.trim_end_matches('\\') } else { tail };
    if (!directory || !tail.is_empty()) && !tail.split('\\').all(valid_name) {
        return Err("路径包含不安全的文件名或路径段".into());
    }
    if directory && tail.is_empty() {
        path.truncate(root);
    } else if directory {
        path.truncate(path.trim_end_matches('\\').len());
    }
    Ok(PathBuf::from(path))
}

fn media_extensions() -> impl Iterator<Item = &'static str> {
    use crate::subtitle_transcribe::{AUDIO_EXTENSIONS, VIDEO_EXTENSIONS};
    VIDEO_EXTENSIONS.iter().chain(AUDIO_EXTENSIONS).copied()
}

fn media_path(value: &str) -> Result<PathBuf, String> {
    let path = windows_path(value, false)?;
    if !path.extension().and_then(|ext| ext.to_str())
        .is_some_and(|ext| media_extensions().any(|known| known.eq_ignore_ascii_case(ext)))
    {
        return Err("只支持字幕任务中的音频或视频文件".into());
    }
    Ok(path)
}

#[tauri::command]
pub async fn local_subtitle_open_source(path: String) -> Result<(), String> {
    tauri::async_runtime::spawn_blocking(move || {
        let path = media_path(&path)?;
        crate::video_files::regular(&path).map_err(|e| format!("打开源文件失败：{e}"))?;
        crate::engine::shell_open(&path)
    }).await.map_err(|_| "打开源文件失败".to_owned())?
}

#[tauri::command]
pub async fn local_subtitle_open_folder(path: String, directory: Option<bool>) -> Result<(), String> {
    tauri::async_runtime::spawn_blocking(move || {
        let folder = if directory.unwrap_or(false) {
            windows_path(&path, true)?
        } else {
            media_path(&path)?.parent().ok_or("找不到源文件所在文件夹")?.to_owned()
        };
        let info = fs::metadata(&folder).map_err(|e| format!("打开文件夹失败：{e}"))?;
        if !info.is_dir() {
            return Err("指定路径不是文件夹".into());
        }
        crate::engine::shell_open(&folder)
    }).await.map_err(|_| "打开文件夹失败".to_owned())?
}

fn caption_of(media: &Path, caption: &Path) -> bool {
    let Some(media_stem) = media.file_stem().and_then(|x| x.to_str()) else { return false };
    caption.parent() == media.parent()
        && caption.file_name().and_then(|x| x.to_str())
            .and_then(|name| name.strip_prefix(media_stem)?.strip_prefix('.'))
            .is_some_and(crate::video_files::is_subtitle_tail)
}

fn fixed_drive(path: &Path) -> Result<(), String> {
    const DRIVE_FIXED: u32 = 3; // GetDriveTypeW return value
    let Some(Component::Prefix(prefix)) = path.components().next() else {
        return Err("需要完整的 Windows 文件路径".into());
    };
    let Prefix::Disk(drive) = prefix.kind() else {
        return Err("网络共享不支持安全回收，文件未移动".into());
    };
    let root = [u16::from(drive), b':' as u16, b'\\' as u16, 0];
    if unsafe { GetDriveTypeW(root.as_ptr()) } != DRIVE_FIXED {
        return Err("此磁盘不支持安全回收，文件未移动".into());
    }
    Ok(())
}

fn not_found(err: &io::Error) -> bool {
    matches!(err.raw_os_error().map(|x| x as u32), Some(ERROR_FILE_NOT_FOUND | ERROR_PATH_NOT_FOUND))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct FileStamp([u32; 9]);

fn inspect(path: &Path) -> Result<Option<FileStamp>, String> {
    fixed_drive(path)?;
    let parent = path.parent().ok_or("找不到文件所在目录")?;
    let parents: Vec<_> = parent.ancestors().collect();
    for p in parents.into_iter().rev() {
        if p.file_name().is_some_and(|n| n.eq_ignore_ascii_case("$Recycle.Bin")) {
            return Err("不会操作回收站内的文件".into());
        }
        match crate::video_files::check_stage(p) {
            Ok(()) => (),
            Err(e) if not_found(&e) => return Ok(None),
            Err(_) => return Err("父目录无法访问，或包含链接、挂载点等特殊目录".into()),
        }
    }
    let file = match OpenOptions::new().access_mode(FILE_READ_ATTRIBUTES)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT).open(path)
    {
        Ok(file) => file,
        Err(e) if not_found(&e) => return Ok(None),
        Err(e) => return Err(format!("无法访问文件，请检查权限或关闭占用它的程序：{e}")),
    };
    let mut info = BY_HANDLE_FILE_INFORMATION::default();
    if unsafe { GetFileInformationByHandle(file.as_raw_handle(), &mut info) } == 0 {
        return Err("无法确认文件身份，文件未移动".into());
    }
    if info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
        return Err("只回收普通文件，文件夹或链接未移动".into());
    }
    if info.nNumberOfLinks != 1 {
        return Err("文件存在其他硬链接，文件未移动".into());
    }
    Ok(Some(FileStamp([
        info.dwVolumeSerialNumber, info.nFileIndexHigh, info.nFileIndexLow,
        info.ftCreationTime.dwHighDateTime, info.ftCreationTime.dwLowDateTime,
        info.ftLastWriteTime.dwHighDateTime, info.ftLastWriteTime.dwLowDateTime,
        info.nFileSizeHigh, info.nFileSizeLow,
    ])))
}

// A sidecar can also belong to a neighboring media file of the same basename (A.mp4
// and A.mkv) or of the language-qualified basename (A.mp4 and A.zh.mp4). Only
// probe the possible exact media names. Never enumerate or infer files to recycle.
fn check_caption_ownership(media: &Path, caption: &Path) -> Result<(), String> {
    let Some((parent, media_stem)) = media.parent().zip(media.file_stem().and_then(|x| x.to_str()))
    else { return Err("无法确认字幕所属的源文件".into()) };
    let caption_stem = caption.file_stem().and_then(|x| x.to_str()).ok_or("字幕文件名无效")?;
    for stem in [media_stem, caption_stem] {
        for ext in media_extensions() {
            if stem == media_stem && media.extension().is_some_and(|x| x.eq_ignore_ascii_case(ext)) {
                continue;
            }
            let neighbor = parent.join(format!("{stem}.{ext}"));
            match fs::symlink_metadata(neighbor) {
                Ok(meta) if meta.is_dir() => (),
                Err(e) if not_found(&e) => (),
                _ => return Err("可能还有同名媒体使用这份字幕，请先检查该文件夹".into()),
            }
        }
    }
    Ok(())
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum CallbackResult {
    Pending,
    Allowed,
    NotRecyclable,
    Changed,
    Unconfirmed,
    Recycled,
    ShellError(HRESULT),
}

#[implement(IFileOperationProgressSink)]
struct RecycleSink {
    path: PathBuf,
    stamp: FileStamp,
    result: Arc<Mutex<CallbackResult>>,
}

fn item_matches(item: Ref<IShellItem>, path: &Path) -> bool {
    let Ok(item) = item.ok() else { return false };
    let Ok(wide) = (unsafe { item.GetDisplayName(SIGDN_FILESYSPATH) }) else { return false };
    if wide.is_null() {
        return false;
    }
    let actual = PathBuf::from(std::ffi::OsString::from_wide(unsafe { wide.as_wide() }));
    unsafe { CoTaskMemFree(Some(wide.0.cast())) };
    fs::canonicalize(actual).ok().zip(fs::canonicalize(path).ok())
        .is_some_and(|(a, b)| a == b)
}

impl IFileOperationProgressSink_Impl for RecycleSink_Impl {
    fn PreDeleteItem(&self, flags: u32, item: Ref<IShellItem>) -> WinResult<()> {
        // This is the veto used by Qt and Electron: reject a permanent-delete transfer.
        let value = if flags & TSF_DELETE_RECYCLE_IF_POSSIBLE.0 as u32 == 0 {
            CallbackResult::NotRecyclable
        } else if !item_matches(item, &self.path) || inspect(&self.path) != Ok(Some(self.stamp)) {
            CallbackResult::Changed
        } else {
            CallbackResult::Allowed
        };
        *self.result.lock().unwrap_or_else(|e| e.into_inner()) = value;
        if value == CallbackResult::Allowed { Ok(()) } else { Err(Error::from_hresult(E_ABORT)) }
    }

    fn PostDeleteItem(&self, _: u32, _: Ref<IShellItem>, hr: HRESULT, recycled: Ref<IShellItem>) -> WinResult<()> {
        let mut state = self.result.lock().unwrap_or_else(|e| e.into_inner());
        if *state == CallbackResult::Allowed {
            *state = if hr.is_err() { CallbackResult::ShellError(hr) }
                else if recycled.is_null() { CallbackResult::Unconfirmed }
                else { CallbackResult::Recycled };
        }
        Ok(())
    }

    fn StartOperations(&self) -> WinResult<()> { Ok(()) }
    fn FinishOperations(&self, _: HRESULT) -> WinResult<()> { Ok(()) }
    fn UpdateProgress(&self, _: u32, _: u32) -> WinResult<()> { Ok(()) }
    fn ResetTimer(&self) -> WinResult<()> { Ok(()) }
    fn PauseTimer(&self) -> WinResult<()> { Ok(()) }
    fn ResumeTimer(&self) -> WinResult<()> { Ok(()) }
    fn PreRenameItem(&self, _: u32, _: Ref<IShellItem>, _: &PCWSTR) -> WinResult<()> { Err(Error::from_hresult(E_NOTIMPL)) }
    fn PostRenameItem(&self, _: u32, _: Ref<IShellItem>, _: &PCWSTR, _: HRESULT, _: Ref<IShellItem>) -> WinResult<()> { Ok(()) }
    fn PreMoveItem(&self, _: u32, _: Ref<IShellItem>, _: Ref<IShellItem>, _: &PCWSTR) -> WinResult<()> { Err(Error::from_hresult(E_NOTIMPL)) }
    fn PostMoveItem(&self, _: u32, _: Ref<IShellItem>, _: Ref<IShellItem>, _: &PCWSTR, _: HRESULT, _: Ref<IShellItem>) -> WinResult<()> { Ok(()) }
    fn PreCopyItem(&self, _: u32, _: Ref<IShellItem>, _: Ref<IShellItem>, _: &PCWSTR) -> WinResult<()> { Err(Error::from_hresult(E_NOTIMPL)) }
    fn PostCopyItem(&self, _: u32, _: Ref<IShellItem>, _: Ref<IShellItem>, _: &PCWSTR, _: HRESULT, _: Ref<IShellItem>) -> WinResult<()> { Ok(()) }
    fn PreNewItem(&self, _: u32, _: Ref<IShellItem>, _: &PCWSTR) -> WinResult<()> { Err(Error::from_hresult(E_NOTIMPL)) }
    fn PostNewItem(&self, _: u32, _: Ref<IShellItem>, _: &PCWSTR, _: &PCWSTR, _: u32, _: HRESULT, _: Ref<IShellItem>) -> WinResult<()> { Ok(()) }
}

fn recycle_file(path: &Path, stamp: FileStamp) -> Result<(), String> {
    let result = Arc::new(Mutex::new(CallbackResult::Pending));
    let operation_result = (|| unsafe {
        let operation: IFileOperation = CoCreateInstance(&FileOperation, None, CLSCTX_ALL)?;
        // The app already confirmed the recycle request. Only suppress the duplicate
        // prompt together with our mandatory per-item veto of non-recyclable transfers.
        operation.SetOperationFlags(FOF_ALLOWUNDO | FOFX_RECYCLEONDELETE | FOF_NOCONFIRMATION | FOF_SILENT
            | FOF_NOERRORUI | FOFX_EARLYFAILURE | FOF_NORECURSION)?;
        let wide: Vec<u16> = path.as_os_str().encode_wide().chain(std::iter::once(0)).collect();
        let item: IShellItem = SHCreateItemFromParsingName(PCWSTR(wide.as_ptr()), None)?;
        let sink: IFileOperationProgressSink = RecycleSink {
            path: path.to_owned(),
            stamp,
            result: result.clone(),
        }.into();
        operation.DeleteItem(&item, &sink)?;
        operation.PerformOperations()?;
        operation.GetAnyOperationsAborted()
    })();
    let callback_result = *result.lock().unwrap_or_else(|e| e.into_inner());
    match callback_result {
        CallbackResult::Recycled => Ok(()),
        CallbackResult::NotRecyclable => Err("系统无法将文件移入回收站，文件未移动".into()),
        CallbackResult::Changed => Err("文件已变化或无法确认，文件未移动".into()),
        CallbackResult::ShellError(hr) => Err(format!("无法移入回收站，请检查占用及磁盘设置（{}）", Error::from_hresult(hr))),
        _ => match operation_result {
            Err(e) => Err(format!("系统未确认文件已回收，请检查文件和回收站（{e}）")),
            Ok(_) => Err("系统未确认文件已回收，请检查文件和回收站".into()),
        },
    }
}

type Candidate = Result<Option<(PathBuf, FileStamp)>, String>;

fn recycle_batch(
    files: Vec<(String, Candidate)>,
    mut recheck: impl FnMut(&Path) -> Result<Option<FileStamp>, String>,
    mut recycle: impl FnMut(&Path, FileStamp) -> Result<(), String>,
) -> RecycleReport {
    let mut blocked = files.iter().any(|(_, candidate)| candidate.is_err());
    let work: Vec<_> = files.into_iter().map(Some).collect();
    let mut items: Vec<Option<RecycleItem>> = (0..work.len()).map(|_| None).collect();
    // The original media is the last file to move. If a caption cannot be moved,
    // retain the media and any subtitles we have not attempted yet.
    let order = (1..work.len()).chain(std::iter::once(0));
    let mut work = work;
    for index in order {
        let (path, candidate) = work[index].take().expect("each file considered once");
        let (status, error) = match candidate {
            Ok(None) => (RecycleStatus::Missing, None),
            Err(error) => (RecycleStatus::Failed, Some(error)),
            Ok(Some(_)) if blocked => (RecycleStatus::Failed, Some(NOT_ATTEMPTED.into())),
            Ok(Some((candidate, expected))) => {
                let result = match recheck(&candidate) {
                    Ok(None) => Ok(RecycleStatus::Missing),
                    Ok(Some(stamp)) if stamp == expected => recycle(&candidate, stamp).map(|_| RecycleStatus::Recycled),
                    Ok(Some(_)) => Err("文件在检查后发生变化，文件未移动".into()),
                    Err(error) => Err(error),
                };
                match result {
                    Ok(status) => (status, None),
                    Err(error) => { blocked = true; (RecycleStatus::Failed, Some(error)) }
                }
            }
        };
        items[index] = Some(RecycleItem { path, status, error });
    }
    RecycleReport { items: items.into_iter().flatten().collect() }
}

fn run_recycle(media_name: String, subtitle_paths: Vec<String>) -> Result<RecycleReport, String> {
    let media = media_path(&media_name)?;
    let mut seen = HashSet::new();
    let mut files = vec![(media_name, inspect(&media).map(|stamp| stamp.map(|s| (media.clone(), s))))];
    for raw in subtitle_paths {
        let validated = (|| {
            let caption = windows_path(&raw, false)?;
            if !caption_of(&media, &caption) {
                return Err("只允许回收同目录下、与源文件同名的明确字幕输出".into());
            }
            if !seen.insert(caption.to_string_lossy().to_lowercase()) {
                return Err("字幕路径重复，文件未移动".into());
            }
            let stamp = inspect(&caption)?;
            if stamp.is_some() {
                check_caption_ownership(&media, &caption)?;
            }
            Ok(stamp.map(|s| (caption, s)))
        })();
        files.push((raw, validated));
    }
    // This function runs on a fresh STA thread. Keep the apartment alive through all operations.
    struct Apartment;
    impl Drop for Apartment {
        fn drop(&mut self) { unsafe { CoUninitialize() } }
    }
    unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED) }.ok()
        .map_err(|e| format!("无法连接 Windows 回收站：{e}"))?;
    let _apartment = Apartment;
    Ok(recycle_batch(files, inspect, recycle_file))
}

#[tauri::command]
pub async fn local_subtitle_recycle(media_path: String, subtitle_paths: Vec<String>) -> Result<RecycleReport, String> {
    if subtitle_paths.len() > MAX_SUBTITLES {
        return Err(format!("一次最多回收 {MAX_SUBTITLES} 个字幕"));
    }
    tauri::async_runtime::spawn_blocking(move || {
        std::thread::Builder::new().name("subtitle-recycle".into())
            .spawn(move || run_recycle(media_path, subtitle_paths))
            .map_err(|e| format!("无法启动回收操作：{e}"))?
            .join().map_err(|_| "回收操作未完成，请检查文件和回收站".to_owned())?
    }).await.map_err(|_| "回收操作未完成，请检查文件和回收站".to_owned())?
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_paths_with_win32_aliases_or_escape_segments() {
        for path in [
            r"video.mp4", r"C:video.mp4", r"\video.mp4",
            r"C:\media\..\video.mp4", r"C:\media\.\video.mp4", r"C:\media\video.mp4 ",
            r"C:\media\video.mp4:stream.srt", r"C:\media\CON.mp4", r"C:\media\*.mp4",
            r"\\.\C:\media\video.mp4", r"\\?\GLOBALROOT\Device\video.mp4",
        ] {
            assert!(windows_path(path, false).is_err(), "{path} should be rejected");
        }
        assert_eq!(media_path(r"\\?\C:\字幕 示例\video.MKV").unwrap(), Path::new(r"C:\字幕 示例\video.MKV"));
        assert!(media_path(r"\\server\share\video.mp4").is_ok());
        assert!(fixed_drive(Path::new(r"\\server\share\video.mp4")).is_err());
        assert!(media_path(r"C:\media\shortcut.lnk").is_err());
    }

    #[test]
    fn accepts_only_caption_names_matching_the_requested_media() {
        let media = Path::new(r"C:\media\clip.v2.mp4");
        for name in [r"C:\media\clip.v2.zh-en.ass", r"C:\media\clip.v2.srt"] {
            assert!(caption_of(media, Path::new(name)), "{name}");
        }
        for name in [
            r"C:\other\clip.v2.zh-en.ass", r"C:\media\clip.v20.zh-en.ass", r"C:\media\clip.v2.mp4",
            r"C:\media\clip.v2.zh-en.ass.original.bak", r"C:\media\clip.v2.clip.zh-en.ass",
        ] {
            assert!(!caption_of(media, Path::new(name)), "{name}");
        }
    }

    #[test]
    fn a_blocked_file_prevents_recycling_any_files_during_validation() {
        let files = vec![
            ("media".into(), Ok(Some((PathBuf::from("unused"), FileStamp([0; 9]))))),
            ("bad caption".into(), Err("wrong folder".into())),
            ("missing caption".into(), Ok(None)),
        ];
        let report = recycle_batch(files, |_| panic!("must not touch files"), |_, _| panic!("must not recycle any file"));
        assert!(matches!(report.items[0].status, RecycleStatus::Failed));
        assert_eq!(report.items[1].error.as_deref(), Some("wrong folder"));
        assert!(matches!(report.items[2].status, RecycleStatus::Missing));
    }

    #[test]
    fn reports_each_result_and_retains_media_on_partial_failure() {
        let stamp = FileStamp([0; 9]);
        let files = ["media", "missing", "first", "locked", "untouched"].into_iter()
            .map(|name| (name.to_owned(), Ok(Some((PathBuf::from(name), stamp))))).collect();
        let report = recycle_batch(files, |path| Ok((path != Path::new("missing")).then_some(stamp)), |path, _| {
            match path.to_str().unwrap() {
                "first" => Ok(()),
                "locked" => Err("locked".into()),
                _ => panic!("must not touch {path:?}"),
            }
        });
        assert_eq!(report.items[0].error.as_deref(), Some(NOT_ATTEMPTED));
        assert!(matches!(report.items[1].status, RecycleStatus::Missing));
        assert!(matches!(report.items[2].status, RecycleStatus::Recycled));
        assert_eq!(report.items[3].error.as_deref(), Some("locked"));
        assert_eq!(report.items[4].error.as_deref(), Some(NOT_ATTEMPTED));
    }
}
