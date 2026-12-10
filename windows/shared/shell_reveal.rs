use std::os::windows::ffi::OsStrExt;
use std::path::Path;
use std::ptr::null_mut;

use windows::core::PCWSTR;
use windows::Win32::System::Com::{
    CoInitializeEx, CoTaskMemFree, CoUninitialize, COINIT_APARTMENTTHREADED,
};
use windows::Win32::UI::Shell::{
    Common::ITEMIDLIST, SHOpenFolderAndSelectItems, SHParseDisplayName,
};

struct ComApartment;

impl Drop for ComApartment {
    fn drop(&mut self) {
        unsafe { CoUninitialize() };
    }
}

struct ItemIdList(*mut ITEMIDLIST);

impl Drop for ItemIdList {
    fn drop(&mut self) {
        unsafe { CoTaskMemFree(Some(self.0.cast())) };
    }
}

/// 在资源管理器中打开父目录并选中此文件夹。在后台线程调用。
pub fn reveal_directory(dir: &Path) -> Result<(), String> {
    if !dir.is_absolute() || dir.parent().is_none() {
        return Err("文件夹路径不是可定位的绝对路径。".into());
    }
    let mut name: Vec<u16> = dir
        .as_os_str()
        .encode_wide()
        .map(|ch| if ch == u16::from(b'/') { u16::from(b'\\') } else { ch })
        .collect();
    if name.contains(&0) {
        return Err("文件夹路径包含无效字符。".into());
    }
    name.push(0);

    match std::fs::metadata(dir) {
        Ok(meta) if meta.is_dir() => {}
        Ok(_) => return Err("此路径不是文件夹。".into()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Err("此文件夹不存在。".into());
        }
        Err(error) => return Err(format!("无法访问文件夹：{error}")),
    }

    unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED)
            .ok()
            .map_err(|error| format!("无法初始化资源管理器接口：{error}"))?;
        let _apartment = ComApartment;
        let mut item = ItemIdList(null_mut());
        SHParseDisplayName(PCWSTR(name.as_ptr()), None, &mut item.0, 0, None)
            .map_err(|error| format!("资源管理器无法解析此路径：{error}"))?;
        if item.0.is_null() {
            return Err("资源管理器无法解析此路径。".into());
        }
        // 不传相对项目列表时，完整 PIDL 指向要选中的项目，而不是要打开的父目录。
        SHOpenFolderAndSelectItems(item.0, None, 0)
            .map_err(|error| format!("资源管理器无法定位此文件夹：{error}"))
    }
}
