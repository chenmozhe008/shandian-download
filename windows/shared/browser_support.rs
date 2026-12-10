use std::path::{Path, PathBuf};
use serde_json::Value;
use winreg::{enums::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE}, RegKey};

pub fn browser_exe(key: &str) -> Option<PathBuf> {
    let exe = match key { "edge" => "msedge.exe", "chrome" => "chrome.exe", _ => return None };
    let sub = format!(r"Software\Microsoft\Windows\CurrentVersion\App Paths\{exe}");
    [HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE].into_iter().find_map(|root| {
        let value: String = RegKey::predef(root).open_subkey(&sub).ok()?.get_value("").ok()?;
        let path = PathBuf::from(value.trim_matches('"'));
        path.is_file().then_some(path)
    })
}

pub fn browser_order() -> [&'static str; 2] {
    let choice = RegKey::predef(HKEY_CURRENT_USER)
        .open_subkey(r"Software\Microsoft\Windows\Shell\Associations\UrlAssociations\https\UserChoice")
        .and_then(|key| key.get_value::<String, _>("ProgId")).unwrap_or_default().to_lowercase();
    if choice.contains("edge") { ["edge", "chrome"] } else { ["chrome", "edge"] }
}

fn preferences(path: &Path) -> Result<Option<Value>, ()> {
    match std::fs::read(path) {
        Ok(bytes) => serde_json::from_slice(&bytes).map(Some).map_err(|_| ()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(_) => Err(()),
    }
}

fn extension_entry<'a>(prefs: &'a Value, extension_id: &str) -> Result<Option<&'a Value>, ()> {
    let Some(extensions) = prefs.as_object().ok_or(())?.get("extensions") else {
        return Ok(None);
    };
    let Some(settings) = extensions.as_object().ok_or(())?.get("settings") else {
        return Ok(None);
    };
    Ok(settings.as_object().ok_or(())?.get(extension_id))
}

fn extension_enabled(value: &Value) -> Option<bool> {
    let entry = value.as_object()?;
    for (field, enabled_value) in [("state", 1), ("blacklist_state", 0), ("blocklist_state", 0)] {
        if let Some(value) = entry.get(field) {
            if value.as_u64()? != enabled_value { return Some(false); }
        }
    }
    match entry.get("disable_reasons") {
        Some(Value::Array(reasons)) => Some(reasons.is_empty()),
        Some(Value::Number(n)) => Some(n.as_u64()? == 0),
        // Current Chromium removes the empty disable-reasons preference entirely.
        None if entry.contains_key("state") || (value["path"].is_string() && value["location"].as_u64().is_some()) => Some(true),
        _ => None,
    }
}

pub enum ExtensionInventory {
    Enabled(ExtensionProfile),
    Disabled,
    Absent,
    Unknown,
}

/// Read only extension enablement metadata, not browser cookies or login data.
#[derive(Clone)]
pub struct ExtensionProfile {
    pub browser: &'static str,
    pub profile: String,
    pub manifest: PathBuf,
    registered_version: Option<(String, Option<String>)>,
    files: Vec<(PathBuf, Option<(u64, std::time::SystemTime)>)>,
}

fn file_stamp(path: &Path) -> Option<(u64, std::time::SystemTime)> {
    let meta = std::fs::metadata(path).ok()?;
    meta.is_file().then_some((meta.len(), meta.modified().ok()?))
}

pub fn extension_revision(value: &str) -> Option<[u16; 4]> {
    let mut revision = [0; 4];
    for (i, part) in value.split('.').enumerate() {
        if part.is_empty() || part.len() > 5 || !part.bytes().all(|c| c.is_ascii_digit()) { return None; }
        *revision.get_mut(i)? = part.parse().ok()?;
    }
    Some(revision)
}

pub fn manifest_extension_version(manifest: &Value) -> Option<(String, Option<String>)> {
    let version = manifest["version"].as_str()?;
    extension_revision(version)?;
    let label = manifest["version_name"].as_str().filter(|v| extension_revision(v).is_some());
    Some((version.to_owned(), label.map(str::to_owned)))
}

impl ExtensionProfile {
    pub fn version(&self) -> Option<(String, Option<String>)> {
        // Some packed extensions save their registered manifest. Unpacked ones
        // often don't: use their actual registered directory as fallback.
        self.registered_version.clone().or_else(|| {
            let manifest = preferences(&self.manifest).ok()??;
            manifest_extension_version(&manifest)
        })
    }

    // Preferences change when an extension is disabled/uninstalled; an unpacked directory alone
    // is insufficient evidence that it is still installed. No JSON parsing on the unchanged path.
    pub fn is_current(&self) -> bool {
        browser_exe(self.browser).is_some() && self.files_current()
    }
    fn files_current(&self) -> bool {
        !self.files.is_empty() && self.files.iter().all(|(path, stamp)| file_stamp(path) == *stamp)
    }
    pub fn refresh(&self, extension_id: &str) -> Option<Self> {
        if self.is_current() { return Some(self.clone()); }
        remembered_profile(self.browser, &self.profile, extension_id)
    }
}

fn profile_inventory(browser: &'static str, root: &Path, profile: &str, extension_id: &str, state_stamp: Option<(u64, std::time::SystemTime)>) -> ExtensionInventory {
    use ExtensionInventory::*;
    if profile.is_empty() || !profile.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, ' ' | '_' | '-')) {
        return Unknown;
    }
    let dir = root.join(profile);
    let mut files = vec![(root.join("Local State"), state_stamp)];
    for name in ["Secure Preferences", "Preferences"] {
        let path = dir.join(name);
        files.push((path.clone(), file_stamp(&path)));
    }
    // Secure Preferences is authoritative when it contains the record. If an
    // earlier source was unreadable, don't mistake untrusted lower-priority data for absence.
    let mut read_any = false;
    for name in ["Secure Preferences", "Preferences"] {
        match preferences(&dir.join(name)) {
            Ok(None) => continue,
            Err(()) => return Unknown,
            Ok(Some(prefs)) => {
                read_any = true;
                let entry = match extension_entry(&prefs, extension_id) {
                    Ok(Some(entry)) => entry,
                    Ok(None) => continue,
                    Err(()) => return Unknown,
                };
                match extension_enabled(entry) {
                    Some(true) => {}
                    Some(false) => return Disabled,
                    None => return Unknown,
                }
                let Some(path) = entry["path"].as_str().filter(|path| !path.is_empty()) else {
                    return Unknown;
                };
                let path = PathBuf::from(path);
                let extension_dir = if path.is_absolute() { path } else { dir.join("Extensions").join(path) };
                let manifest = extension_dir.join("manifest.json");
                let Some(stamp) = file_stamp(&manifest) else { return Unknown; };
                files.push((manifest.clone(), Some(stamp)));
                let registered_version = manifest_extension_version(&entry["manifest"]);
                return Enabled(ExtensionProfile { browser, profile: profile.into(), manifest, registered_version, files });
            }
        }
    }
    if read_any { Absent } else { Unknown }
}

fn browser_data_root(browser: &str) -> Option<PathBuf> {
    let local = PathBuf::from(std::env::var_os("LOCALAPPDATA")?);
    let relative = match browser {
        "chrome" => "Google/Chrome/User Data",
        "edge" => "Microsoft/Edge/User Data",
        _ => return None,
    };
    Some(local.join(relative))
}

pub fn remembered_profile(browser: &str, profile: &str, extension_id: &str) -> Option<ExtensionProfile> {
    let browser = match browser { "chrome" => "chrome", "edge" => "edge", _ => return None };
    browser_exe(browser)?;
    let root = browser_data_root(browser)?;
    let state_path = root.join("Local State");
    let stamp = file_stamp(&state_path);
    let state = preferences(&state_path).ok()??;
    state["profile"]["info_cache"].as_object()?.get(profile)?;
    match profile_inventory(browser, &root, profile, extension_id, stamp) {
        ExtensionInventory::Enabled(target) => Some(target),
        _ => None,
    }
}

pub fn extension_inventory(browser: &'static str, extension_id: &str) -> ExtensionInventory {
    let Some(root) = browser_data_root(browser) else { return ExtensionInventory::Unknown; };
    inventory_at(browser, &root, extension_id)
}

fn inventory_at(browser: &'static str, root: &Path, extension_id: &str) -> ExtensionInventory {
    use ExtensionInventory::*;
    let local_state = root.join("Local State");
    let state_stamp = file_stamp(&local_state);
    let state = match preferences(&local_state) {
        Ok(Some(state)) => state,
        // A browser that has never initialized its user-data directory has no local profile.
        Ok(None) if matches!(std::fs::metadata(root), Err(e) if e.kind() == std::io::ErrorKind::NotFound) => return Absent,
        _ => return Unknown,
    };
    let Some(profile_cache) = state["profile"]["info_cache"].as_object() else { return Unknown; };
    let mut profiles: Vec<&str> = profile_cache.keys().map(String::as_str).collect();
    let last = state["profile"]["last_used"].as_str().unwrap_or("Default");
    profiles.sort_by_key(|&p| if p == last { 0 } else if p == "Default" { 1 } else { 2 });
    let (mut disabled, mut unknown) = (false, false);
    for profile in profiles {
        match profile_inventory(browser, root, profile, extension_id, state_stamp) {
            enabled @ Enabled(_) => return enabled,
            Disabled => disabled = true,
            Unknown => unknown = true,
            Absent => {}
        }
    }
    if unknown { Unknown } else if disabled { Disabled } else { Absent }
}

pub fn extension_profile(browser: &'static str, extension_id: &str) -> Option<ExtensionProfile> {
    match extension_inventory(browser, extension_id) {
        ExtensionInventory::Enabled(profile) => Some(profile),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn extension_versions_compare_numerically_and_reject_malformed_values() {
        assert!(extension_revision("1.15.9") < extension_revision("1.15.10"));
        assert_eq!(extension_revision("1.15.10"), extension_revision("1.15.10.0"));
        assert_eq!(manifest_extension_version(&json!({"version":"1.15.136","version_name":"0.2.51"})),
            Some(("1.15.136".into(), Some("0.2.51".into()))));
        for invalid in ["", "1..2", "1.2.3.4.5", "1.70000", "bad"] { assert!(extension_revision(invalid).is_none()); }
    }
    #[test]
    fn supports_current_and_legacy_enablement_without_accepting_disabled_extensions() {
        for value in [json!({"state":1}), json!({"disable_reasons":[]}), json!({"state":1,"disable_reasons":0}), json!({"path":"installed-extension","location":4})] {
            assert_eq!(extension_enabled(&value), Some(true));
        }
        for value in [json!({"state":0,"disable_reasons":[]}), json!({"disable_reasons":[1]}), json!({"disable_reasons":4}), json!({"state":1,"blacklist_state":1})] {
            assert_eq!(extension_enabled(&value), Some(false));
        }
        for value in [json!({}), json!({"state":"bad"}), json!({"disable_reasons":"bad"})] {
            assert_eq!(extension_enabled(&value), None);
        }
    }
    #[test]
    fn profile_inventory_distinguishes_absence_disable_and_failed_read() {
        use ExtensionInventory::*;
        let stamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
        let root = std::env::temp_dir().join(format!("shandian-extension-inventory-{}-{stamp}", std::process::id()));
        let scan = || inventory_at("edge", &root, "shandian");
        assert!(matches!(scan(), Absent));
        let default = root.join("Default");
        let other = root.join("Profile 2");
        std::fs::create_dir_all(&default).unwrap();
        std::fs::create_dir(&other).unwrap();
        assert!(matches!(scan(), Unknown));
        let state = root.join("Local State");
        let pref = default.join("Preferences");
        let secure = default.join("Secure Preferences");
        let other_pref = other.join("Preferences");
        std::fs::write(&state, b"{").unwrap();
        assert!(matches!(scan(), Unknown));
        std::fs::write(&state, br#"{"profile":{"info_cache":{"Default":{},"Profile 2":{}}}}"#).unwrap();
        std::fs::write(&pref, b"{}").unwrap();
        assert!(matches!(scan(), Unknown)); // The other registered profile cannot be checked yet.
        std::fs::write(&other_pref, b"{}").unwrap();
        assert!(matches!(scan(), Absent));
        std::fs::write(&secure, br#"{"extensions":{"settings":{"shandian":{"state":0}}}}"#).unwrap();
        assert!(matches!(scan(), Disabled));
        std::fs::write(&secure, b"{").unwrap();
        assert!(matches!(scan(), Unknown));
        std::fs::write(&secure, br#"{"extensions":{"settings":null}}"#).unwrap();
        assert!(matches!(scan(), Unknown));
        std::fs::write(&other_pref, br#"{"extensions":{"settings":{"shandian":{"path":"id/1.0","location":4}}}}"#).unwrap();
        assert!(matches!(scan(), Unknown)); // Saved record but the files are missing.
        let extension = other.join("Extensions").join("id").join("1.0");
        std::fs::create_dir_all(&extension).unwrap();
        let manifest = extension.join("manifest.json");
        std::fs::write(&manifest, b"{}").unwrap();
        assert!(matches!(scan(), Enabled(target) if target.profile == "Profile 2"));
        for file in [state, pref, secure, other_pref, manifest] {
            std::fs::remove_file(file).unwrap();
        }
        for dir in [extension, other.join("Extensions").join("id"), other.join("Extensions"), other, default, root] {
            std::fs::remove_dir(dir).unwrap();
        }
    }

    #[test]
    fn remembered_extension_invalidates_when_preferences_or_manifest_change() {
        let stamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos();
        let root = std::env::temp_dir().join(format!("shandian-extension-cache-{}-{stamp}", std::process::id()));
        std::fs::create_dir(&root).unwrap();
        let prefs = root.join("Secure Preferences");
        let manifest = root.join("manifest.json");
        std::fs::write(&prefs, b"enabled").unwrap(); std::fs::write(&manifest, b"{}").unwrap();
        let mut target = ExtensionProfile { browser:"edge", profile:"Default".into(), manifest:manifest.clone(), registered_version:None, files:vec![(prefs.clone(), file_stamp(&prefs)),(manifest.clone(), file_stamp(&manifest))] };
        assert!(target.files_current());
        std::fs::write(&prefs,b"extension removed or disabled").unwrap();
        assert!(!target.files_current());
        target.files[0].1 = file_stamp(&prefs);
        assert!(target.files_current());
        std::fs::remove_file(&manifest).unwrap(); assert!(!target.files_current());
        std::fs::remove_file(&prefs).unwrap(); std::fs::remove_dir(&root).unwrap();
    }

}
