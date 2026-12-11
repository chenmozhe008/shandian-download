/// Browser contact is scoped per browser; a saved extension record is not a live connection.
pub(crate) const BROWSERS: [&str; 2] = ["chrome", "edge"];
pub(crate) const CONTACT_MAX_AGE_MS: u64 = 11 * 60 * 1000;

#[derive(Clone)]
pub(crate) struct Contact {
    pub last_seen: u64,
    version_seen: u64,
    version: Option<String>,
    version_name: Option<String>,
}

impl Contact {
    pub const fn new() -> Self {
        Self { last_seen: 0, version_seen: 0, version: None, version_name: None }
    }

    pub fn note(&mut self, at: u64, report: Option<(&str, Option<&str>)>) {
        self.last_seen = self.last_seen.max(at);
        if let Some((version, label)) = report.filter(|_| at >= self.version_seen) {
            self.version = manifest_version(version).map(|_| version.to_string());
            self.version_name = self.version.as_ref()
                .and_then(|_| label.and_then(version_label)).map(str::to_owned);
            self.version_seen = at;
        }
    }

    /// The bundle label is safe for an older extension protocol only when
    /// that browser reports the same internal build as the bundle.
    pub fn display_version<'a>(&'a self, live: Option<&str>, bundled: Option<&str>,
        bundled_label: Option<&'a str>,
    ) -> Option<&'a str> {
        let live = manifest_version(live?)?;
        self.version_name.as_deref().or_else(|| {
            (bundled.and_then(manifest_version) == Some(live)).then_some(bundled_label).flatten()
        })
    }
}

pub(crate) fn browser_index(ua: &str, brands: &str) -> Option<usize> {
    if ua.contains("Edg/") || brands.contains("\"Microsoft Edge\"") {
        Some(1)
    } else if brands.contains("\"Google Chrome\"")
        || (brands.is_empty() && ua.contains("Chrome/")
            && !["OPR/", "Vivaldi/", "YaBrowser/", "Brave/"].iter().any(|token| ua.contains(token)))
    {
        Some(0)
    } else {
        None
    }
}

fn manifest_version(value: &str) -> Option<[u16; 4]> {
    let mut result = [0; 4];
    for (i, part) in value.split('.').enumerate() {
        if i == result.len() || part.is_empty() || part.len() > 5
            || !part.bytes().all(|b| b.is_ascii_digit())
        {
            return None;
        }
        result[i] = part.parse().ok()?;
    }
    Some(result)
}

pub(crate) fn version_label(value: &str) -> Option<&str> {
    let value = value.trim();
    manifest_version(value).map(|_| value)
}

pub(crate) fn recent(now: u64, last_seen: u64) -> bool {
    last_seen != 0 && now.saturating_sub(last_seen) < CONTACT_MAX_AGE_MS
}

pub(crate) enum LocalStatus {
    Enabled,
    Disabled,
    Absent,
    Unknown,
    BrowserMissing,
}

pub(crate) fn summarize<'a>(
    contact: &'a Contact, local: LocalStatus, expected: Option<&str>, now: u64,
) -> (&'static str, Option<&'a str>) {
    use LocalStatus::*;
    // A heartbeat may still be fresh after the user disables or removes an extension.
    // Only readback of local enablement permits reporting it as currently connected.
    match local {
        Disabled => return ("disabled", None),
        Absent => return ("notDetected", None),
        Unknown => return ("unavailable", None),
        BrowserMissing => return ("browserMissing", None),
        Enabled if !recent(now, contact.last_seen) => return ("enabled", None),
        Enabled => {}
    }
    let version = contact.version.as_deref().filter(|_| recent(now, contact.version_seen));
    let older = version.and_then(manifest_version).zip(expected.and_then(manifest_version))
        .is_some_and(|(live, expected)| live < expected);
    (if older { "older" } else { "connected" }, version)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn identifies_browsers_without_assigning_unknown_contacts_to_chrome() {
        assert_eq!(browser_index("Chrome/132.0 Edg/132.0", ""), Some(1));
        assert_eq!(browser_index("Chrome/132.0", "\"Google Chrome\", \"Chromium\""), Some(0));
        assert_eq!(browser_index("Chrome/132.0", ""), Some(0));
        assert_eq!(browser_index("Chrome/132.0 OPR/125.0", ""), None);
        assert_eq!(browser_index("Chrome/132.0", "\"Chromium\""), None);
        assert_eq!(browser_index("", ""), None);
    }

    #[test]
    fn distinguishes_enabled_from_connected_and_compares_real_reported_versions() {
        let mut contacts = [Contact::new(), Contact::new()];
        contacts[0].note(5, Some(("1.15.9", None)));
        assert_eq!(summarize(&contacts[0], LocalStatus::Enabled, Some("1.15.10"), 6), ("older", Some("1.15.9")));
        assert_eq!(summarize(&contacts[1], LocalStatus::Enabled, Some("1.15.10"), 6), ("enabled", None));
        assert_eq!(summarize(&contacts[1], LocalStatus::Absent, Some("1.15.10"), 6), ("notDetected", None));
        assert_eq!(summarize(&contacts[1], LocalStatus::BrowserMissing, None, 6), ("browserMissing", None));
        contacts[0].note(7, Some(("1.15.10", None)));
        assert_eq!(summarize(&contacts[0], LocalStatus::Enabled, Some("1.15.10.0"), 8), ("connected", Some("1.15.10")));
        assert_eq!(summarize(&contacts[0], LocalStatus::Enabled, Some("1.15.9"), 8), ("connected", Some("1.15.10")));
        assert_eq!(summarize(&contacts[0], LocalStatus::Enabled, None, 7 + CONTACT_MAX_AGE_MS), ("enabled", None));
    }

    #[test]
    fn status_displays_release_label_without_using_it_for_update_comparison() {
        let mut contact = Contact::new();
        let bundle = Some("1.15.136");
        let label = Some("0.2.51");
        let status = |contact: &Contact, now| {
            let (state, live) = summarize(contact, LocalStatus::Enabled, bundle, now);
            (state, contact.display_version(live, bundle, label).map(str::to_owned))
        };
        contact.note(5, Some(("1.15.136", None)));
        assert_eq!(status(&contact, 6), ("connected", Some("0.2.51".into())));
        contact.note(7, Some(("1.15.135", None)));
        assert_eq!(status(&contact, 8), ("older", None));
        contact.note(9, Some(("1.15.135", Some("0.2.51"))));
        assert_eq!(status(&contact, 10), ("older", Some("0.2.51".into())));
        contact.note(11, Some(("1.15.137", Some("0.2.52"))));
        contact.note(10, Some(("1.15.135", Some("0.2.50"))));
        assert_eq!(status(&contact, 12), ("connected", Some("0.2.52".into())));
        contact.note(12 + CONTACT_MAX_AGE_MS, None);
        assert_eq!(status(&contact, contact.last_seen), ("connected", None));
        contact.note(13 + CONTACT_MAX_AGE_MS, Some(("1.15.135", Some("bad\\r\\nlabel"))));
        assert_eq!(status(&contact, contact.last_seen), ("older", None));
    }

    #[test]
    fn recent_contact_cannot_hide_disabled_removed_or_unreadable_preferences() {
        let mut contact = Contact::new();
        contact.note(10, Some(("1.15.9", None)));
        for (local, state) in [
            (LocalStatus::Disabled, "disabled"),
            (LocalStatus::Absent, "notDetected"),
            (LocalStatus::Unknown, "unavailable"),
            (LocalStatus::BrowserMissing, "browserMissing"),
        ] {
            assert_eq!(summarize(&contact, local, Some("1.15.10"), 11), (state, None));
        }
    }

    #[test]
    fn activity_without_a_fresh_version_does_not_prompt_to_reload() {
        let mut contact = Contact::new();
        contact.note(10, Some(("1.15.9", None)));
        contact.note(10 + CONTACT_MAX_AGE_MS, None);
        assert_eq!(summarize(&contact, LocalStatus::Enabled, Some("1.15.10"), contact.last_seen), ("connected", None));
        for invalid in ["", "1.2beta", "1..3", "1.2.3.4.5", "66666"] {
            contact.note(contact.last_seen + 1, Some((invalid, None)));
            assert_eq!(summarize(&contact, LocalStatus::Enabled, Some("1.15.10"), contact.last_seen), ("connected", None));
        }
    }
}
