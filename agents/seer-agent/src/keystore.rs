//! The operator key, in an encrypted keystore file (mode 0600).
//! The owner key never comes here.

use alloy::signers::local::PrivateKeySigner;
use anyhow::{Context, Result};
use std::path::Path;

/// Env var for the keystore password (for services). Never passed to model runners.
pub const PASSWORD_ENV: &str = "SEER_AGENT_PASSWORD";

/// Makes a new operator key and writes it encrypted to `path`. Refuses to overwrite.
pub fn create(path: &Path, password: &str) -> Result<PrivateKeySigner> {
    anyhow::ensure!(
        !password.is_empty(),
        "empty password: the operator key would have no protection"
    );
    anyhow::ensure!(
        !path.exists(),
        "{} exists; refusing to overwrite",
        path.display()
    );
    let dir = path.parent().context("keystore path has no folder")?;
    std::fs::create_dir_all(dir)?;
    let name = path
        .file_name()
        .context("keystore path has no name")?
        .to_string_lossy();
    let mut rng = rand::thread_rng();
    let (secret, _id) = eth_keystore::new(dir, &mut rng, password, Some(&name))
        .map_err(|e| anyhow::anyhow!("keystore: {e}"))?;
    restrict(path)?;
    let signer = PrivateKeySigner::from_slice(&secret).context("bad key")?;
    Ok(signer)
}

/// Opens the operator key.
pub fn open(path: &Path, password: &str) -> Result<PrivateKeySigner> {
    let secret = eth_keystore::decrypt_key(path, password)
        .map_err(|e| anyhow::anyhow!("open {}: {e}", path.display()))?;
    PrivateKeySigner::from_slice(&secret).context("bad key")
}

/// Sets mode 0600 on Unix.
pub fn restrict(path: &Path) -> Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))?;
    }
    Ok(())
}

/// The password: from a file, from SEER_AGENT_PASSWORD, or from a prompt.
/// An empty password is refused from every source (a file with only a newline too).
pub fn password(file: Option<&Path>, confirm: bool) -> Result<String> {
    if let Some(f) = file {
        let s = std::fs::read_to_string(f).with_context(|| format!("read {}", f.display()))?;
        let p = s.trim_end_matches(['\r', '\n']).to_string();
        anyhow::ensure!(!p.is_empty(), "empty password in {}", f.display());
        return Ok(p);
    }
    if let Ok(p) = std::env::var(PASSWORD_ENV) {
        anyhow::ensure!(!p.is_empty(), "empty password in {PASSWORD_ENV}");
        return Ok(p);
    }
    let p = rpassword::prompt_password("Keystore password: ")?;
    if confirm {
        let q = rpassword::prompt_password("Again: ")?;
        anyhow::ensure!(p == q, "the passwords are not the same");
    }
    anyhow::ensure!(!p.is_empty(), "empty password");
    Ok(p)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn create_open_mode() {
        let d = tempfile::tempdir().unwrap();
        let p = d.path().join("operator.json");
        let s = create(&p, "pw").unwrap();
        let t = open(&p, "pw").unwrap();
        assert_eq!(s.address(), t.address());
        assert!(open(&p, "bad").is_err());
        assert!(create(&p, "pw").is_err());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let m = std::fs::metadata(&p).unwrap().permissions().mode() & 0o777;
            assert_eq!(m, 0o600);
        }
    }

    #[test]
    fn empty_password_refused() {
        let d = tempfile::tempdir().unwrap();
        // The runbook loop writes what `read` got: Enter alone gives a file with only a newline.
        let f = d.path().join("a.pw");
        for empty in ["\n", "\r\n", ""] {
            std::fs::write(&f, empty).unwrap();
            let e = password(Some(&f), true).unwrap_err();
            assert!(format!("{e}").contains("empty password"), "{empty:?}");
            assert!(password(Some(&f), false).is_err());
        }
        std::fs::write(&f, "pw\n").unwrap();
        assert_eq!(password(Some(&f), true).unwrap(), "pw");
        let p = d.path().join("operator.json");
        assert!(create(&p, "").is_err());
        assert!(!p.exists(), "no keystore with an empty password");
    }
}
