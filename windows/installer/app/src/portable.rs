//! 便携 ZIP 的快捷方式与卸载入口，不需要提升权限，不创建系统卸载项。

use crate::{clear_portable_data, make_lnk, message, Places, APP_EXE, LOADER_DLL, MANIFEST};
use std::ffi::OsStr;
use std::ffi::OsString;
use std::fs;
use std::io::ErrorKind;
use std::os::windows::{ffi::OsStringExt, fs::MetadataExt, process::CommandExt};
use std::path::{Path, PathBuf};
use std::process::Command;
use windows::core::{w, Interface, HSTRING};
use windows::Win32::Foundation::HWND;
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, IPersistFile, CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED,
    STGM_READ,
};
use windows::Win32::UI::Controls::{
    TaskDialogIndirect, TASKDIALOGCONFIG, TASKDIALOG_BUTTON, TDCBF_CANCEL_BUTTON,
    TDF_USE_COMMAND_LINKS,
};
use windows::Win32::UI::Shell::{IShellLinkW, ShellLink, SLGP_RAWPATH};
use windows::Win32::UI::WindowsAndMessaging::{
    MessageBoxW, IDCANCEL, IDYES, MB_DEFBUTTON2, MB_ICONINFORMATION, MB_YESNO,
};
use winreg::enums::{KEY_READ, KEY_SET_VALUE};

const TOOL: &str = "便携版工具.exe";
const LINK: &str = "闪电全能下载（便携版）.lnk";
const CREATE: i32 = 100;
const REMOVE: i32 = 101;
pub(super) enum Launch {
    Other,
    Handled,
    Tools(PathBuf, bool),
    Uninstall(PathBuf),
}

pub(super) fn is_portable_dir(dir: &Path) -> bool {
    dir.is_absolute()
        && dir.parent().is_some()
        && fs::symlink_metadata(dir.join(MANIFEST)).is_err_and(|e| e.kind() == ErrorKind::NotFound)
        && [
            APP_EXE,
            TOOL,
            LOADER_DLL,
            "gopeed.exe",
            "BrowserExtension/manifest.json",
        ]
        .iter()
        .all(|name| {
            fs::symlink_metadata(dir.join(name))
                .is_ok_and(|meta| meta.is_file() && meta.file_attributes() & 0x400 == 0)
        })
}

pub(super) fn launch() -> Launch {
    let Ok(exe) = std::env::current_exe() else {
        return Launch::Other;
    };
    if !exe
        .file_name()
        .is_some_and(|name| name.eq_ignore_ascii_case(TOOL))
    {
        return Launch::Other;
    }
    let Some(dir) = exe.parent().filter(|dir| is_portable_dir(dir)) else {
        message("请从完整解压的便携版文件夹运行此工具。");
        return Launch::Handled;
    };

    let option = std::env::args_os().nth(1);
    match option.as_deref() {
        Some(arg) if arg == OsStr::new("--portable-shortcuts") => Launch::Tools(dir.to_path_buf(), true),
        Some(arg) if arg == OsStr::new("--portable-uninstall") => Launch::Uninstall(dir.to_path_buf()),
        None => Launch::Tools(dir.to_path_buf(), false),
        Some(_) => {
            message("无法识别便携版操作。请双击「便携版工具.exe」。");
            Launch::Handled
        }
    }
}

// 只有统一窗口无法启动时才使用系统对话框。卸载仍必须从原卸载页确认。
pub(super) fn native_tools_fallback(dir: &Path, shortcuts_only: bool) -> bool {
    let action = if shortcuts_only { Ok(CREATE) } else { choose_action() };
    match action {
        Ok(CREATE) => match update_package_shortcuts(&Places::get(false), dir, false) {
            Ok(()) => message("桌面和开始菜单中已有指向这份便携版的快捷方式。"),
            Err(error) => message(&error),
        },
        Ok(REMOVE) => return true,
        Ok(_) => {}
        Err(error) => message(&format!(
            "无法打开便携版工具（{error}）。请查看包内的「使用说明.txt」。"
        )),
    }
    false
}

pub(super) fn update_package_shortcuts(
    places: &Places,
    dir: &Path,
    remove: bool,
) -> Result<(), String> {
    update_shortcuts(
        &[places.desktop.join(LINK), places.programs.join(LINK)],
        dir,
        remove,
    )
}

// The app writes only these quoted forms. Leave ambiguous or other targets alone.
fn registration_points_to(value: &str, suffix: &str, expected: &Path) -> bool {
    let Some((exe, args)) = value.strip_prefix('"').and_then(|v| v.split_once('"')) else {
        return false;
    };
    args == suffix
        && Path::new(exe).is_absolute()
        && fs::canonicalize(exe).is_ok_and(|exe| exe == expected)
}

pub(super) fn clear_package_registrations(places: &Places, dir: &Path) {
    let Ok(expected) = fs::canonicalize(dir.join(APP_EXE)) else {
        return;
    };
    let hk = crate::hkcu();
    let delete_our_value = |key: &str, name: &str, suffix: &str| {
        let key = format!("{}{key}", places.reg_prefix);
        let Ok(reg) = hk.open_subkey_with_flags(key, KEY_READ | KEY_SET_VALUE) else {
            return false;
        };
        reg.get_value::<String, _>(name)
            .is_ok_and(|val| registration_points_to(&val, suffix, &expected))
            && reg.delete_value(name).is_ok()
    };
    delete_our_value(
        r"Software\Microsoft\Windows\CurrentVersion\Run",
        "ShandianDownload",
        "",
    );
    for scheme in ["shandian", "magnet", "ed2k"] {
        // Do not delete the scheme key or any other values a different app may own.
        if delete_our_value(
            &format!(r"Software\Classes\{scheme}\shell\open\command"),
            "",
            " \"%1\"",
        ) {
            delete_our_value(&format!(r"Software\Classes\{scheme}\DefaultIcon"), "", ",0");
        }
    }
}

fn choose_action() -> windows::core::Result<i32> {
    let buttons = [
        TASKDIALOG_BUTTON {
            nButtonID: CREATE,
            pszButtonText: w!("创建快捷方式\n在桌面和开始菜单中添加当前用户的便携版快捷方式。"),
        },
        TASKDIALOG_BUTTON {
            nButtonID: REMOVE,
            pszButtonText: w!("卸载便携版\n打开卸载窗口，可以选择是否同时清除共享的用户数据。"),
        },
    ];
    let cfg = TASKDIALOGCONFIG {
        cbSize: std::mem::size_of::<TASKDIALOGCONFIG>() as u32,
        dwFlags: TDF_USE_COMMAND_LINKS,
        dwCommonButtons: TDCBF_CANCEL_BUTTON,
        pszWindowTitle: w!("闪电全能下载 · 便携版工具"),
        pszMainInstruction: w!("管理这份便携版"),
        cButtons: buttons.len() as u32,
        pButtons: buttons.as_ptr(),
        nDefaultButton: IDCANCEL.0,
        ..Default::default()
    };
    let mut selected = 0;
    unsafe { TaskDialogIndirect(&cfg, Some(&mut selected), None, None)? };
    Ok(selected)
}

pub(super) fn confirm_clear_data(owner: Option<HWND>, uninstall: bool) -> bool {
    let title = w!("确认清除闪电数据");
    let text = if uninstall {
        w!("清除共享的任务、设置、账号和缓存？\n\n安装版和其他便携副本也会失去这些数据，不可恢复。已下载的文件保留。其他闪电仍在运行时不会清除。")
    } else {
        w!("清除共享的任务、设置、账号和缓存？\n\n安装版和其他便携副本也会失去这些数据，不可恢复。已下载的文件保留。请先退出仍在运行的闪电。")
    };
    let answer = unsafe {
        MessageBoxW(
            owner,
            text,
            title,
            MB_YESNO | MB_ICONINFORMATION | MB_DEFBUTTON2,
        )
    };
    answer == IDYES
}

pub(super) fn confirm_data_cleanup() {
    if !confirm_clear_data(None, false) {
        return;
    }
    match clear_portable_data(&Places::get(false)) {
        Ok(()) => {
            message("闪电用户数据已清除。若浏览器仍加载了闪电扩展，可在浏览器的扩展管理中移除。")
        }
        Err(error) => message(&error),
    }
}

pub(super) fn reveal_folder(dir: &Path) -> Result<(), String> {
    Command::new("explorer.exe")
        .raw_arg(format!("/select,\"{}\"", dir.display()))
        .spawn()
        .map(|_| ())
        .map_err(|error| {
            format!(
                "无法打开资源管理器（{error}）。请手动定位解压目录：\n{}",
                dir.display()
            )
        })
}

fn link_target(lnk: &Path) -> windows::core::Result<PathBuf> {
    let mut path = [0u16; 32768];
    unsafe {
        let _ = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
        let link: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER)?;
        let file: IPersistFile = link.cast()?;
        file.Load(&HSTRING::from(lnk.as_os_str()), STGM_READ)?;
        link.GetPath(&mut path, std::ptr::null_mut(), SLGP_RAWPATH.0 as u32)?;
    }
    let n = path.iter().position(|&c| c == 0).unwrap_or(path.len());
    Ok(PathBuf::from(OsString::from_wide(&path[..n])))
}

fn update_shortcuts(links: &[PathBuf; 2], dir: &Path, remove: bool) -> Result<(), String> {
    let app = dir.join(APP_EXE);
    let expected =
        fs::canonicalize(&app).map_err(|error| format!("找不到此便携版的主程序（{error}）。"))?;
    let mut errors = Vec::new();
    for lnk in links {
        let result = if !lnk.is_absolute() {
            Err("找不到快捷方式目录。".into())
        } else {
            match fs::symlink_metadata(lnk) {
                Ok(meta) => {
                    let owned = meta.is_file()
                        && meta.file_attributes() & 0x400 == 0
                        && link_target(lnk)
                            .ok()
                            .filter(|p| p.is_absolute())
                            .and_then(|p| fs::canonicalize(p).ok())
                            .as_ref()
                            == Some(&expected);
                    match (owned, remove) {
                        (true, true) => fs::remove_file(lnk).map_err(|error| error.to_string()),
                        (false, false) => Err("同名文件指向其他位置，已保留。".into()),
                        _ => Ok(()),
                    }
                }
                Err(error) if error.kind() == ErrorKind::NotFound && !remove => {
                    make_lnk(lnk, &app, dir).map_err(|error| error.to_string())
                }
                Err(error) if error.kind() == ErrorKind::NotFound => Ok(()),
                Err(error) => Err(error.to_string()),
            }
        };
        if let Err(error) = result {
            errors.push(format!("{}：{error}", lnk.display()));
        }
    }
    if errors.is_empty() {
        Ok(())
    } else {
        Err(format!(
            "部分或全部快捷方式未{}：\n{}",
            if remove { "移除" } else { "创建" },
            errors.join("\n")
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn portable_shortcuts_do_not_touch_installed_or_other_targets() {
        let n = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!("shandian-lnk-{}-{n}", std::process::id()));
        let dir = base.join("解压 空格");
        let installed = base.join("已安装");
        fs::create_dir_all(dir.join("BrowserExtension")).unwrap();
        fs::create_dir_all(&installed).unwrap();
        let app = dir.join(APP_EXE);
        let installed_app = installed.join(APP_EXE);
        fs::write(&app, b"portable fixture, never executed").unwrap();
        fs::write(&installed_app, b"installed fixture, never executed").unwrap();
        assert!(!is_portable_dir(&dir) && !is_portable_dir(&installed));
        let required = [
            TOOL,
            LOADER_DLL,
            "gopeed.exe",
            "BrowserExtension/manifest.json",
        ];
        for name in required {
            fs::write(dir.join(name), b"portable fixture").unwrap();
        }
        assert!(is_portable_dir(&dir));
        fs::write(dir.join(MANIFEST), b"not a portable package").unwrap();
        assert!(!is_portable_dir(&dir));
        fs::remove_file(dir.join(MANIFEST)).unwrap();

        let expected = fs::canonicalize(&app).unwrap();
        assert!(registration_points_to(
            &format!("\"{}\"", app.display()),
            "",
            &expected
        ));
        assert!(registration_points_to(
            &format!("\"{}\" \"%1\"", app.display()),
            " \"%1\"",
            &expected
        ));
        assert!(!registration_points_to(
            &format!("\"{}\" \"%1\"", installed_app.display()),
            " \"%1\"",
            &expected
        ));
        assert!(!registration_points_to(
            &format!("\"{}\" --unrelated", app.display()),
            "",
            &expected
        ));
        assert!(!registration_points_to(
            &format!("\"{}\"", dir.join("gopeed.exe").display()),
            "",
            &expected
        ));

        let links = [
            base.join("Desktop").join(LINK),
            base.join("Programs").join(LINK),
        ];
        let ordinary_link = links[0].with_file_name("闪电全能下载.lnk");
        make_lnk(&ordinary_link, &installed_app, &installed).unwrap();
        update_shortcuts(&links, &dir, false).unwrap();
        update_shortcuts(&links, &dir, false).unwrap();
        for link in &links {
            assert_eq!(
                fs::canonicalize(link_target(link).unwrap()).unwrap(),
                fs::canonicalize(&app).unwrap()
            );
        }

        make_lnk(&links[0], &installed_app, &installed).unwrap();
        assert!(update_shortcuts(&links, &dir, false).is_err());
        update_shortcuts(&links, &dir, true).unwrap();
        update_shortcuts(&links, &dir, true).unwrap();
        assert!(!links[1].exists());
        assert!(links[0].is_file() && ordinary_link.is_file());
        assert_eq!(
            fs::canonicalize(link_target(&links[0]).unwrap()).unwrap(),
            fs::canonicalize(&installed_app).unwrap()
        );
        assert!(app.is_file() && installed_app.is_file());

        for file in [&app, &installed_app, &links[0], &ordinary_link] {
            fs::remove_file(file).unwrap();
        }
        for name in required {
            fs::remove_file(dir.join(name)).unwrap();
        }
        fs::remove_dir(dir.join("BrowserExtension")).unwrap();
        for folder in [
            &dir,
            &installed,
            &base.join("Desktop"),
            &base.join("Programs"),
            &base,
        ] {
            fs::remove_dir(folder).unwrap();
        }
    }
}
