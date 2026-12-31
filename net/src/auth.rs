use std::{
    fs::{self, OpenOptions},
    io::{self, Write},
    path::Path,
    str::FromStr,
};

use anyhow::{Context, Result, anyhow, bail};
use data_encoding::HEXLOWER;
use iroh::{EndpointId, PublicKey, SecretKey, Signature};

/// Canonical user-facing error strings for kiln.
pub const ERR_NO_ANSWER_FROM_RELAY: &str = "no answer from the relay";
pub const ERR_REFUSED_BY_RELAY: &str = "refused by the relay";
pub const ERR_NO_WORKER_CONNECTED: &str = "no worker with this key connected";
pub const ERR_PASS_MISMATCH: &str = "the pass does not match this team";

/// Role signed into a team pass.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Role {
    Client,
    Worker,
}

impl Role {
    pub fn as_str(self) -> &'static str {
        match self {
            Role::Client => "client",
            Role::Worker => "worker",
        }
    }
}

/// Validates a machine name before inserting it into signed text.
///
/// Names must be non-empty and single-line so they cannot collide with the
/// newline-delimited pass format (`kiln member 1\n<role>\n<name>\n<net>\n`).
pub fn validate_name(name: &str) -> Result<()> {
    if name.is_empty() {
        bail!("machine name must not be empty");
    }
    if name.contains(['\n', '\r', '\0']) {
        bail!("machine name must not contain control characters");
    }
    Ok(())
}

/// Exact text signed by the team key for a machine's pass.
pub fn pass_text(role: Role, name: &str, net: &PublicKey) -> Result<String> {
    validate_name(name)?;
    Ok(format!("kiln member 1\n{}\n{name}\n{net}\n", role.as_str()))
}

/// Exact text signed by a client's network key to bind its ephemeral endpoint
/// key to a specific worker's endpoint key (F7).
pub fn binding_text(client_ep: &EndpointId, worker_ep: &EndpointId) -> String {
    format!("kiln tunnel 1\n{client_ep}\n{worker_ep}\n")
}

/// Encodes an Ed25519 signature as 128 lowercase hex characters.
pub fn encode_signature(sig: &Signature) -> String {
    HEXLOWER.encode(&sig.to_bytes())
}

/// Decodes a 128-character lowercase hex Ed25519 signature.
pub fn parse_signature(hex: &str) -> Result<Signature> {
    let hex = hex.trim();
    if hex.len() != Signature::LENGTH * 2 {
        bail!("invalid signature length");
    }
    let mut bytes = [0u8; Signature::LENGTH];
    HEXLOWER
        .decode_mut(hex.as_bytes(), &mut bytes)
        .map_err(|_| anyhow!("invalid signature hex"))?;
    Ok(Signature::from_bytes(&bytes))
}

/// Parses a public key from its canonical hex or base32 representation.
pub fn parse_public_key(s: &str) -> Result<PublicKey> {
    PublicKey::from_str(s.trim()).map_err(|e| anyhow!("invalid public key: {e}"))
}

/// Creates a 32-byte Ed25519 secret key file once with mode 0600, or loads the
/// existing key if the file is already present. Never overwrites an existing key.
///
/// Writes and syncs a private temporary sibling first, then links it into place
/// with `hard_link` so a crash or concurrent caller can never observe a 0-byte file
/// or replace an existing key.
pub fn ensure_key_file(path: &Path) -> Result<SecretKey> {
    if path.exists() {
        return read_key_file(path);
    }
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(parent)
        .with_context(|| format!("failed to create directory {}", parent.display()))?;

    let key = SecretKey::generate();
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("key");
    let tmp_path = parent.join(format!(
        ".{file_name}.tmp.{}.{}",
        std::process::id(),
        key.public().fmt_short()
    ));

    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }

    let write_res = opts
        .open(&tmp_path)
        .and_then(|mut file| file.write_all(&key.to_bytes()).and_then(|()| file.sync_all()));
    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp_path);
        return Err(err)
            .with_context(|| format!("failed to write temporary key file {}", tmp_path.display()));
    }

    let link_res = fs::hard_link(&tmp_path, path);
    let _ = fs::remove_file(&tmp_path);
    match link_res {
        Ok(()) => Ok(key),
        Err(err) if err.kind() == io::ErrorKind::AlreadyExists => read_key_file(path),
        Err(err) => {
            Err(err).with_context(|| format!("failed to install key file {}", path.display()))
        }
    }
}

/// Reads an existing 32-byte Ed25519 secret key file.
pub fn read_key_file(path: &Path) -> Result<SecretKey> {
    let raw =
        fs::read(path).with_context(|| format!("failed to read key file {}", path.display()))?;
    let bytes: [u8; 32] = raw.try_into().map_err(|v: Vec<u8>| {
        anyhow!(
            "invalid key file {}: expected 32 bytes, got {}",
            path.display(),
            v.len()
        )
    })?;
    Ok(SecretKey::from_bytes(&bytes))
}

/// Reads the machine's bearer secret from `<folder>/key`.
pub fn read_bearer_token(folder: &Path) -> Result<String> {
    let key_path = folder.join("key");
    let token = fs::read_to_string(&key_path)
        .with_context(|| format!("failed to read machine key {}", key_path.display()))?
        .trim()
        .to_string();
    if token.is_empty() {
        bail!("machine key {} is empty", key_path.display());
    }
    Ok(token)
}

/// Verifies a team pass for `(role, name, net)` against `team_pub`.
pub fn verify_pass(
    team_pub: &PublicKey,
    role: Role,
    name: &str,
    net: &PublicKey,
    pass_hex: &str,
) -> Result<()> {
    let text = pass_text(role, name, net).map_err(|_| anyhow!(ERR_PASS_MISMATCH))?;
    let sig = parse_signature(pass_hex).map_err(|_| anyhow!(ERR_PASS_MISMATCH))?;
    team_pub
        .verify(text.as_bytes(), &sig)
        .map_err(|_| anyhow!(ERR_PASS_MISMATCH))
}

/// Signs the binding between a client's ephemeral endpoint key and a worker's
/// endpoint key using the client's network secret key.
pub fn sign_binding(
    client_net_key: &SecretKey,
    client_ep: &EndpointId,
    worker_ep: &EndpointId,
) -> String {
    let msg = binding_text(client_ep, worker_ep);
    encode_signature(&client_net_key.sign(msg.as_bytes()))
}

/// Verifies that the peer holding `client_ep` also holds the private key for
/// `client_net` and bound it to `worker_ep`.
pub fn verify_binding(
    client_net: &PublicKey,
    client_ep: &EndpointId,
    worker_ep: &EndpointId,
    proof_hex: &str,
) -> Result<()> {
    let sig = parse_signature(proof_hex).map_err(|_| anyhow!(ERR_PASS_MISMATCH))?;
    let msg = binding_text(client_ep, worker_ep);
    client_net
        .verify(msg.as_bytes(), &sig)
        .map_err(|_| anyhow!(ERR_PASS_MISMATCH))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(tag: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "kiln-net-auth-{tag}-{}-{}",
            std::process::id(),
            iroh::SecretKey::generate().public().fmt_short()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn key_file_is_created_once_with_0600_and_never_overwritten() {
        let dir = temp_dir("key");
        let path = dir.join("nested").join("team.key");

        let k1 = ensure_key_file(&path).unwrap();
        let k2 = ensure_key_file(&path).unwrap();
        assert_eq!(k1.public(), k2.public());
        assert_eq!(k1.to_bytes(), k2.to_bytes());

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }

        // A corrupt file must fail instead of being overwritten.
        let bad = dir.join("corrupt.key");
        fs::write(&bad, b"short").unwrap();
        assert!(ensure_key_file(&bad).is_err());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn pass_verification_enforces_team_role_name_and_key() {
        let team = SecretKey::generate();
        let other_team = SecretKey::generate();
        let worker = SecretKey::generate();
        let other_key = SecretKey::generate();

        let text = pass_text(Role::Worker, "box", &worker.public()).unwrap();
        assert_eq!(
            text,
            format!("kiln member 1\nworker\nbox\n{}\n", worker.public())
        );

        let pass = encode_signature(&team.sign(text.as_bytes()));

        verify_pass(&team.public(), Role::Worker, "box", &worker.public(), &pass).unwrap();
        assert!(verify_pass(&team.public(), Role::Worker, "box", &worker.public(), "").is_err());
        assert!(
            verify_pass(
                &other_team.public(),
                Role::Worker,
                "box",
                &worker.public(),
                &pass
            )
            .is_err()
        );
        assert!(verify_pass(&team.public(), Role::Client, "box", &worker.public(), &pass).is_err());
        assert!(verify_pass(&team.public(), Role::Worker, "den", &worker.public(), &pass).is_err());
        assert!(
            verify_pass(
                &team.public(),
                Role::Worker,
                "box",
                &other_key.public(),
                &pass
            )
            .is_err()
        );
        assert!(pass_text(Role::Worker, "box\nclient", &worker.public()).is_err());
    }

    #[test]
    fn binding_verification_enforces_key_and_both_endpoints() {
        let client_net = SecretKey::generate();
        let other_net = SecretKey::generate();
        let client_ep = SecretKey::generate().public();
        let worker_ep = SecretKey::generate().public();
        let other_worker_ep = SecretKey::generate().public();

        let proof = sign_binding(&client_net, &client_ep, &worker_ep);
        verify_binding(&client_net.public(), &client_ep, &worker_ep, &proof).unwrap();

        assert!(verify_binding(&other_net.public(), &client_ep, &worker_ep, &proof).is_err());
        assert!(verify_binding(&client_net.public(), &client_ep, &other_worker_ep, &proof).is_err());
        assert!(verify_binding(&client_net.public(), &worker_ep, &client_ep, &proof).is_err());
    }
}
