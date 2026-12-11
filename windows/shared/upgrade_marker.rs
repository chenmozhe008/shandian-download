pub type Version = [u32; 3];

pub fn version(text: &str) -> Option<Version> {
    let mut values = text.split('.');
    let mut next = || {
        let part = values.next()?;
        let number = part.parse::<u32>().ok()?;
        (number.to_string() == part).then_some(number)
    };
    let result = [next()?, next()?, next()?];
    values.next().is_none().then_some(result)
}

// First two lines retain the original replaced/installed format. The optional
// third line is an earlier baseline from a chain of consecutive installations.
pub fn read<'a>(text: &'a str, installed: &str) -> Option<(&'a str, Option<&'a str>)> {
    let mut lines = text.lines();
    let replaced = lines.next()?;
    let replaced_version = version(replaced)?;
    if lines.next()? != installed || replaced_version >= version(installed)? {
        return None;
    }
    let earlier = lines.next().filter(|line| version(line).is_some_and(|v| v < replaced_version));
    lines.next().is_none().then_some((replaced, earlier))
}

#[cfg(test)]
mod tests {
    use super::read;

    #[test]
    fn accepts_legacy_and_chained_markers_for_the_installed_version() {
        assert_eq!(read("0.2.46\n0.2.47\n", "0.2.47"), Some(("0.2.46", None)));
        assert_eq!(
            read("0.2.46\r\n0.2.47\r\n0.2.45\r\n", "0.2.47"),
            Some(("0.2.46", Some("0.2.45")))
        );
        assert_eq!(read("0.2.46\n0.2.47\n0.2.48\n", "0.2.47"), Some(("0.2.46", None)));
    }

    #[test]
    fn rejects_stale_and_non_upgrade_markers() {
        assert_eq!(read("0.2.45\n0.2.46\n", "0.2.47"), None);
        assert_eq!(read("0.2.48\n0.2.47\n", "0.2.47"), None);
        assert_eq!(read("0.2.47\n0.2.47\n", "0.2.47"), None);
        assert_eq!(read("0.2.046\n0.2.47\n", "0.2.47"), None);
    }
}
