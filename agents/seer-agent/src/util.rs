//! Small helpers: atomic file writes and time.

use anyhow::{Context, Result};
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::path::Path;

/// Writes `bytes` to `path` so that a crash leaves the old file or the new file,
/// never a part. It writes a temp file, syncs it, renames it, then syncs the folder.
/// With `private`, the file mode is 0600 on Unix.
pub fn write_atomic(path: &Path, bytes: &[u8], private: bool) -> Result<()> {
    let dir = path.parent().context("path has no parent folder")?;
    fs::create_dir_all(dir)?;
    let name = path
        .file_name()
        .context("path has no file name")?
        .to_string_lossy();
    let tmp = dir.join(format!(".{name}.tmp"));
    {
        let mut o = OpenOptions::new();
        o.write(true).create(true).truncate(true);
        #[cfg(unix)]
        if private {
            use std::os::unix::fs::OpenOptionsExt;
            o.mode(0o600);
        }
        let mut f = o
            .open(&tmp)
            .with_context(|| format!("open {}", tmp.display()))?;
        f.write_all(bytes)?;
        f.sync_all()?;
    }
    #[cfg(not(unix))]
    let _ = private;
    fs::rename(&tmp, path).with_context(|| format!("rename to {}", path.display()))?;
    #[cfg(unix)]
    if let Ok(d) = File::open(dir) {
        let _ = d.sync_all();
    }
    Ok(())
}

/// Takes the single-instance lock of an agent home (`<home>/.lock`). It is held
/// while the returned file is open. A second `run` or `claim` on the same home
/// fails at once, so two processes never write the same outbox or state.
pub fn lock_home(home: &Path) -> Result<File> {
    fs::create_dir_all(home)?;
    let p = home.join(".lock");
    let f = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(&p)
        .with_context(|| format!("open {}", p.display()))?;
    match f.try_lock() {
        Ok(()) => Ok(f),
        Err(fs::TryLockError::WouldBlock) => anyhow::bail!(
            "another seer-agent process uses {} (stop it first)",
            home.display()
        ),
        Err(fs::TryLockError::Error(e)) => Err(e).context("lock the agent home"),
    }
}

/// Unix time now, in seconds.
pub fn now() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// RFC 3339 UTC time for a Unix time.
pub fn rfc3339(ts: u64) -> String {
    time::OffsetDateTime::from_unix_timestamp(ts as i64)
        .ok()
        .and_then(|t| {
            t.format(&time::format_description::well_known::Rfc3339)
                .ok()
        })
        .unwrap_or_default()
}

/// The UTC day of a Unix time, as days since 1970-01-01.
pub fn day(ts: u64) -> u64 {
    ts / 86_400
}

/// Parses a token amount with 6 decimals ("100", "2.5") into base units.
pub fn parse_units6(s: &str) -> Result<u128> {
    let s = s.trim();
    let (int, frac) = s.split_once('.').unwrap_or((s, ""));
    anyhow::ensure!(frac.len() <= 6, "too many decimals in {s}");
    anyhow::ensure!(
        !int.is_empty() && int.chars().all(|c| c.is_ascii_digit()),
        "bad amount {s}"
    );
    anyhow::ensure!(frac.chars().all(|c| c.is_ascii_digit()), "bad amount {s}");
    let f = format!("{frac:0<6}");
    Ok(int.parse::<u128>()? * 1_000_000 + f.parse::<u128>()?)
}

/// Formats base units with 6 decimals.
pub fn fmt_units6(v: u128) -> String {
    let frac = v % 1_000_000;
    if frac == 0 {
        format!("{}", v / 1_000_000)
    } else {
        let s = format!("{}.{:06}", v / 1_000_000, frac);
        s.trim_end_matches('0').to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn units() {
        assert_eq!(parse_units6("100").unwrap(), 100_000_000);
        assert_eq!(parse_units6("2.5").unwrap(), 2_500_000);
        assert!(parse_units6("1.1234567").is_err());
        assert!(parse_units6("-1").is_err());
        assert_eq!(fmt_units6(2_500_000), "2.5");
        assert_eq!(fmt_units6(20_000_000), "20");
    }

    #[test]
    fn home_lock_is_single() {
        let d = tempfile::tempdir().unwrap();
        let a = lock_home(d.path()).unwrap();
        let e = lock_home(d.path()).unwrap_err();
        assert!(format!("{e:#}").contains("another seer-agent process"));
        drop(a);
        lock_home(d.path()).unwrap();
    }

    #[test]
    fn atomic_write_replaces() {
        let d = tempfile::tempdir().unwrap();
        let p = d.path().join("a.json");
        write_atomic(&p, b"one", true).unwrap();
        write_atomic(&p, b"two", true).unwrap();
        assert_eq!(fs::read(&p).unwrap(), b"two");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                fs::metadata(&p).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }
    }
}
