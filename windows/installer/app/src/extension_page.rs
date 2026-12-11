use crate::browser_support::{browser_exe, extension_profile};
use std::{
    os::windows::ffi::OsStrExt,
    path::Path,
    process::Command,
};
use windows::{
    core::{Interface, BSTR},
    Win32::{
        Foundation::{GlobalFree, HWND},
        System::{
            DataExchange::{CloseClipboard, EmptyClipboard, OpenClipboard, SetClipboardData},
            Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE},
            Com::{CoCreateInstance, CoInitializeEx, CoUninitialize, IDispatch, IServiceProvider, CLSCTX_LOCAL_SERVER, COINIT_APARTMENTTHREADED},
            Variant::VARIANT,
        },
        UI::Shell::{
            IShellBrowser, IShellDispatch2, IShellFolderViewDual, IShellWindows, ShellWindows,
            SID_STopLevelBrowser, SVGIO_BACKGROUND, SWC_DESKTOP, SWFO_NEEDDISPATCH,
        },
    },
};

#[path = "../../../shared/extension_page_bridge.rs"]
mod extension_page_bridge;

pub(super) fn open(browser: &'static str) -> Result<bool, String> {
    let exe = browser_exe(browser).ok_or("未找到所选浏览器")?;
    let Some(profile) = extension_profile(browser, extension_page_bridge::extension_id()) else {
        return Ok(false);
    };
    extension_page_bridge::open(|page| {
        if crate::is_admin() {
            let arguments = format!("--profile-directory=\"{}\" {page}", profile.profile);
            open_from_desktop(&exe, &arguments).map_err(|e| format!("无法打开浏览器：{e}"))
        } else {
            Command::new(exe)
                .arg(format!("--profile-directory={}", profile.profile))
                .arg(page)
                .spawn()
                .map(|_| ())
                .map_err(|e| format!("无法打开浏览器：{e}"))
        }
    })
}

pub(super) fn copy_address(hwnd: HWND, address: &str) -> windows::core::Result<()> {
    let text: Vec<u16> = address.encode_utf16().chain(Some(0)).collect();
    let size = std::mem::size_of_val(text.as_slice());
    unsafe {
        let data = GlobalAlloc(GMEM_MOVEABLE, size)?;
        let result = (|| {
            let dest = GlobalLock(data);
            if dest.is_null() { return Err(windows::core::Error::from_win32()); }
            std::ptr::copy_nonoverlapping(text.as_ptr().cast::<u8>(), dest.cast::<u8>(), size);
            let _ = GlobalUnlock(data);
            OpenClipboard(Some(hwnd))?;
            let result = EmptyClipboard().and_then(|_| {
                SetClipboardData(13 /* CF_UNICODETEXT */, Some(windows::Win32::Foundation::HANDLE(data.0)))
                    .map(|_| ())
            });
            let _ = CloseClipboard();
            result
        })();
        // Only a successful SetClipboardData transfers ownership to the clipboard.
        if result.is_err() { let _ = GlobalFree(Some(data)); }
        result
    }
}

pub(super) fn extension_id() -> &'static str {
    extension_page_bridge::extension_id()
}

// Explorer launches the browser with the desktop user's permissions even after installer elevation.
fn open_from_desktop(exe: &Path, arguments: &str) -> windows::core::Result<()> {
    struct Apartment;
    impl Drop for Apartment {
        fn drop(&mut self) {
            unsafe { CoUninitialize() };
        }
    }
    unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED).ok()?;
        let _apartment = Apartment;
        let windows: IShellWindows = CoCreateInstance(&ShellWindows, None, CLSCTX_LOCAL_SERVER)?;
        let empty = VARIANT::default();
        let mut hwnd = 0;
        let desktop = windows.FindWindowSW(&VARIANT::from(0i32), &empty, SWC_DESKTOP, &mut hwnd, SWFO_NEEDDISPATCH)?;
        let services: IServiceProvider = desktop.cast()?;
        let browser: IShellBrowser = services.QueryService(&SID_STopLevelBrowser)?;
        // The desktop view exposes its background object via IDispatch; requesting
        // IShellFolderViewDual from GetItemObject itself can return E_NOINTERFACE.
        let view = browser.QueryActiveShellView()?;
        let background: IDispatch = view.GetItemObject(SVGIO_BACKGROUND)?;
        let folder: IShellFolderViewDual = background.cast()?;
        let shell: IShellDispatch2 = folder.Application()?.cast()?;
        let file = BSTR::from_wide(&exe.as_os_str().encode_wide().collect::<Vec<_>>());
        shell.ShellExecute(&file, &VARIANT::from(arguments), &empty, &empty, &VARIANT::from(1i32))
    }
}
