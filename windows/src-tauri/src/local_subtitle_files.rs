use serde::Serialize;
use std::io;
use std::os::windows::fs::MetadataExt;
use std::path::{Component, Path, Prefix};
use windows_sys::Win32::Foundation::{ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND};

const MAX_SOURCE_PATHS: usize = 512;
const MAX_GROUP_ENTRIES: usize = 20_000;

#[derive(Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
enum SourceState {
    Available,
    Missing,
    Unavailable,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalSubtitleSource {
    state: SourceState,
    size_bytes: Option<u64>,
    stamp: Option<String>,
}

impl LocalSubtitleSource {
    fn inaccessible(state: SourceState) -> Self {
        Self {
            state,
            size_bytes: None,
            stamp: None,
        }
    }
}

fn absolute_file_path(path: &Path) -> bool {
    // Allow normal Windows paths, including UNC and long file paths, but not device names.
    path.is_absolute()
        && matches!(
            path.components().next(),
            Some(Component::Prefix(prefix)) if matches!(
                prefix.kind(),
                Prefix::Disk(_) | Prefix::UNC(..) | Prefix::VerbatimDisk(_) | Prefix::VerbatimUNC(..)
            )
        )
}

fn source(path: &Path) -> LocalSubtitleSource {
    use crate::subtitle_transcribe::{AUDIO_EXTENSIONS, VIDEO_EXTENSIONS};
    let supported = path
        .extension()
        .and_then(|ext| ext.to_str())
        .is_some_and(|ext| {
            VIDEO_EXTENSIONS
                .iter()
                .chain(AUDIO_EXTENSIONS)
                .any(|known| known.eq_ignore_ascii_case(ext))
        });
    if !supported || !absolute_file_path(path) {
        return LocalSubtitleSource::inaccessible(SourceState::Unavailable);
    }
    match crate::video_files::regular(path) {
        Ok(info) => LocalSubtitleSource {
            state: SourceState::Available,
            size_bytes: Some(info.len()),
            stamp: Some(format!(
                "{}:{}:{}",
                info.len(),
                info.creation_time(),
                info.last_write_time()
            )),
        },
        // A missing name/parent is different from denied access, a disconnected share,
        // or a directory/link replacing a regular file at this path.
        Err(error)
            if error.kind() == io::ErrorKind::NotFound
                && error.raw_os_error().is_some_and(|code| {
                    code as u32 == ERROR_FILE_NOT_FOUND || code as u32 == ERROR_PATH_NOT_FOUND
                }) =>
        {
            LocalSubtitleSource::inaccessible(SourceState::Missing)
        }
        Err(_) => LocalSubtitleSource::inaccessible(SourceState::Unavailable),
    }
}

#[tauri::command]
pub async fn local_subtitle_sources(
    paths: Vec<String>,
) -> Result<Vec<LocalSubtitleSource>, String> {
    if paths.len() > MAX_SOURCE_PATHS {
        return Err(format!("一次最多检查 {MAX_SOURCE_PATHS} 个字幕源文件"));
    }
    tauri::async_runtime::spawn_blocking(move || {
        paths.iter().map(|path| source(Path::new(path))).collect()
    })
    .await
    .map_err(|_| "无法检查字幕源文件".to_owned())
}

fn group_artwork(folder: &Path) -> Option<String> {
    if !absolute_file_path(folder) || crate::video_files::check_stage(folder).is_err() {
        return None;
    }
    let mut images = Vec::new();
    for (index, entry) in std::fs::read_dir(folder).ok()?.enumerate() {
        if index >= MAX_GROUP_ENTRIES {
            // A partial listing cannot establish that there is only one image.
            return None;
        }
        let path = entry.ok()?.path();
        if crate::thumbs::is_torrent_image(&path) && crate::video_files::regular(&path).is_ok() {
            images.push(path);
        }
    }
    images.sort_unstable();
    crate::thumbs::from_local_image(crate::thumbs::pick_torrent_image(&images)?)
}

#[tauri::command]
pub async fn local_subtitle_group_artwork(folder: String) -> Result<Option<String>, String> {
    tauri::async_runtime::spawn_blocking(move || group_artwork(Path::new(&folder)))
        .await
        .map_err(|_| "无法读取字幕合集封面".to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, path::PathBuf};

    const PNG: &[u8] = &[
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44,
        0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x90,
        0x77, 0x53, 0xde, 0x00, 0x00, 0x00, 0x0c, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0x50,
        0x58, 0xf0, 0x1f, 0x00, 0x02, 0xa3, 0x01, 0xc0, 0x10, 0x00, 0x36, 0x34, 0x00, 0x00, 0x00,
        0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
    ];
    const PNG_URI: &str = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNQWPAfAAKjAcAQADY0AAAAAElFTkSuQmCC";

    struct Fixture(PathBuf);

    impl Fixture {
        fn new() -> Self {
            let path = std::env::temp_dir().join(format!(
                "shandian-subtitle-files-{:016x}",
                rand::random::<u64>()
            ));
            fs::create_dir(&path).unwrap();
            Self(path)
        }
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn source_command_reports_renamed_files_in_request_order() {
        let fixture = Fixture::new();
        let old = fixture.0.join("原文件.MP4");
        let new = fixture.0.join("修改后.MP4");
        fs::write(&old, b"clip").unwrap();
        fs::rename(&old, &new).unwrap();
        let saved = tauri::async_runtime::block_on(local_subtitle_sources(vec![
            old.to_string_lossy().into_owned(),
            new.to_string_lossy().into_owned(),
            "relative.mp4".into(),
        ]))
        .unwrap();
        let result = serde_json::to_value(saved).unwrap();
        assert_eq!(
            result[0],
            serde_json::json!({"state": "missing", "sizeBytes": null, "stamp": null})
        );
        assert_eq!(result[1]["state"], "available");
        assert_eq!(result[1]["sizeBytes"], 4);
        assert!(result[1]["stamp"].is_string());
        assert_eq!(result[2]["state"], "unavailable");

        // Replacing the old path with a directory is not an available media source.
        fs::create_dir(&old).unwrap();
        assert_eq!(source(&old).state, SourceState::Unavailable);
    }

    #[test]
    fn artwork_command_prefers_named_cover_but_does_not_guess_from_multiple_images() {
        let fixture = Fixture::new();
        let nested = fixture.0.join("nested");
        fs::create_dir(&nested).unwrap();
        fs::write(nested.join("poster.png"), PNG).unwrap();
        fs::write(fixture.0.join("clip.mkv"), b"clip").unwrap();
        assert!(group_artwork(&fixture.0).is_none());
        assert!(group_artwork(&fixture.0.join("clip.mkv")).is_none());
        assert!(group_artwork(Path::new("relative-folder")).is_none());

        fs::write(fixture.0.join("still-1.png"), PNG).unwrap();
        assert_eq!(group_artwork(&fixture.0).as_deref(), Some(PNG_URI));
        fs::write(fixture.0.join("still-2.png"), PNG).unwrap();
        assert!(group_artwork(&fixture.0).is_none());

        let cover = fixture.0.join("封面.PNG");
        fs::write(&cover, PNG).unwrap();
        let result = tauri::async_runtime::block_on(local_subtitle_group_artwork(
            fixture.0.to_string_lossy().into_owned(),
        ))
        .unwrap();
        assert_eq!(result.as_deref(), Some(PNG_URI));
        assert_eq!(fs::read(&cover).unwrap(), PNG);
        fs::write(&cover, b"not an image").unwrap();
        assert!(group_artwork(&fixture.0).is_none());
        fs::File::create(&cover)
            .unwrap()
            .set_len(4 * 1024 * 1024 + 1)
            .unwrap();
        assert!(group_artwork(&fixture.0).is_none());
    }
}
