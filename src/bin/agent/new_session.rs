//! Create a new detached tmux session over the allowlisted SSH forced command.
use anyhow::{Context, Result, bail, ensure};
use serde::Deserialize;
use serde_json::json;
use std::{
    env,
    io::{self, Read},
    path::{Path, PathBuf},
    process::Command,
};

#[derive(Debug, Default, Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    #[serde(default)]
    name: Option<String>,
    #[serde(default)]
    directory: Option<String>,
}

#[derive(Debug, PartialEq, Eq)]
struct ValidatedRequest {
    name: Option<String>,
    directory: Option<PathBuf>,
}

fn expand_directory(raw: &str, home: Option<&Path>) -> Result<PathBuf> {
    ensure!(
        !raw.is_empty() && raw.len() <= 2048 && !raw.chars().any(char::is_control),
        "invalid directory"
    );
    if raw == "~" {
        return home.map(Path::to_path_buf).context("directory not found");
    }
    if let Some(rest) = raw.strip_prefix("~/") {
        let base = home.context("directory not found")?;
        return Ok(base.join(rest));
    }
    let path = PathBuf::from(raw);
    if path.is_relative()
        && let Some(base) = home
    {
        return Ok(base.join(path));
    }
    Ok(path)
}

fn parse_request(bytes: &[u8], home: Option<&Path>) -> Result<ValidatedRequest> {
    ensure!(
        bytes.len() <= tmux_link::MAX_NEW_SESSION_REQUEST,
        "invalid new session request"
    );
    let trimmed = std::str::from_utf8(bytes)
        .context("invalid new session request")?
        .trim();
    let req: Request = if trimmed.is_empty() {
        Request::default()
    } else {
        serde_json::from_str(trimmed).context("invalid new session request")?
    };

    let name = match req.name.as_deref().map(str::trim) {
        None | Some("") => None,
        Some(value) => {
            ensure!(tmux_link::valid_session_name(value), "invalid session name");
            Some(value.to_owned())
        }
    };

    let directory = match req.directory.as_deref().map(str::trim) {
        None | Some("") => None,
        Some(value) => {
            let resolved = expand_directory(value, home)?;
            ensure!(resolved.is_dir(), "directory not found");
            Some(resolved)
        }
    };

    Ok(ValidatedRequest { name, directory })
}

fn create_on_tmux(req: &ValidatedRequest, socket_name: Option<&str>) -> Result<serde_json::Value> {
    let nonce = getrandom::u64().map_err(|e| anyhow::anyhow!("new session framing: {e}"))?;
    let sep = format!("tmux-link-new-{nonce:016x}-");
    let format = format!(
        "#{{session_id}} #{{pid}}-#{{session_created}}-#{{pane_id}}-#{{pane_pid}}{sep}#{{session_name}}{sep}#{{pane_current_path}}"
    );

    let mut cmd = Command::new("tmux");
    cmd.arg("-u");
    if let Some(socket) = socket_name {
        cmd.args(["-L", socket]);
    }
    cmd.args(["new-session", "-d", "-P", "-F", &format]);
    if let Some(ref name) = req.name {
        cmd.args(["-s", name]);
    }
    if let Some(ref dir) = req.directory {
        cmd.arg("-c").arg(dir);
    }

    let output = cmd.output().context("failed to invoke tmux")?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        if stderr.contains("duplicate session") {
            bail!("duplicate session");
        }
        let reason = stderr.trim();
        if reason.is_empty() {
            bail!("tmux new-session failed");
        }
        bail!("tmux new-session failed: {reason}");
    }

    let stdout = String::from_utf8_lossy(&output.stdout);
    let record = stdout.trim_end_matches(['\r', '\n']);
    let mut parts = record.splitn(3, &sep);
    let fields: Vec<_> = parts.next().unwrap_or("").split(' ').collect();
    let (Some(name), Some(path)) = (parts.next(), parts.next()) else {
        bail!("unexpected tmux new-session output");
    };
    let id = fields
        .first()
        .and_then(|s| s.strip_prefix('$'))
        .and_then(|s| s.parse::<u64>().ok())
        .context("invalid tmux session ID")?;
    let instance = fields
        .get(1)
        .copied()
        .filter(|s| tmux_link::valid_managed_instance(s));

    let mut item = json!({
        "id": id,
        "name": name,
        "touchPaging": true,
        "activity": "idle",
        "directory": (!path.is_empty()).then_some(path),
        "snapshot": true,
        "snapshotVersion": 2,
        "managedVersion": 2,
        "managedInstance": instance,
        "agentContextVersion": 1,
    });
    if instance.is_some()
        && path.starts_with('/')
        && !(matches!(stdout, std::borrow::Cow::Owned(_))
            && path.contains(char::REPLACEMENT_CHARACTER))
    {
        item["uploadVersion"] = 1.into();
    }
    Ok(item)
}

pub(super) fn create() -> Result<()> {
    let mut body = Vec::new();
    io::stdin()
        .take(tmux_link::MAX_NEW_SESSION_REQUEST as u64 + 1)
        .read_to_end(&mut body)?;
    let home = env::var_os("HOME").map(PathBuf::from);
    let req = parse_request(&body, home.as_deref())?;
    let session = create_on_tmux(&req, None)?;
    println!("{}", serde_json::to_string(&session)?);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_empty_named_and_tilde_directory_requests() {
        let tmp = env::temp_dir();
        let home = env::var_os("HOME").map(PathBuf::from);

        let empty = parse_request(b"", home.as_deref()).unwrap();
        assert_eq!(empty.name, None);
        assert_eq!(empty.directory, None);

        let named = parse_request(
            format!(r#"{{"name":" dev-1 ","directory":"{}"}}"#, tmp.display()).as_bytes(),
            home.as_deref(),
        )
        .unwrap();
        assert_eq!(named.name.as_deref(), Some("dev-1"));
        assert_eq!(named.directory.as_deref(), Some(tmp.as_path()));

        if let Some(ref h) = home
            && h.is_dir()
        {
            let tilde = parse_request(br#"{"directory":"~"}"#, Some(h)).unwrap();
            assert_eq!(tilde.directory.as_deref(), Some(h.as_path()));
        }
    }

    #[test]
    fn rejects_invalid_names_control_chars_and_missing_directories() {
        let err = parse_request(br#"{"name":"bad:name"}"#, None).unwrap_err();
        assert!(err.to_string().contains("invalid session name"));

        let err = parse_request(br#"{"name":"bad.name"}"#, None).unwrap_err();
        assert!(err.to_string().contains("invalid session name"));

        let err =
            parse_request(br#"{"directory":"/nonexistent-tmux-link-dir-xyz"}"#, None).unwrap_err();
        assert!(err.to_string().contains("directory not found"));

        let err = parse_request(br#"{"unknown":1}"#, None).unwrap_err();
        assert!(err.to_string().contains("invalid new session request"));
    }

    #[test]
    fn creates_detached_session_and_detects_duplicates_on_isolated_tmux_server() {
        let Ok(check) = Command::new("tmux").arg("-V").output() else {
            return;
        };
        if !check.status.success() {
            return;
        }
        let nonce = getrandom::u64().unwrap_or(42);
        let socket = format!("tmux-link-test-{}-{nonce:x}", std::process::id());
        let dir = env::temp_dir();

        struct Cleanup(String);
        impl Drop for Cleanup {
            fn drop(&mut self) {
                let _ = Command::new("tmux")
                    .args(["-L", &self.0, "kill-server"])
                    .status();
            }
        }
        let _cleanup = Cleanup(socket.clone());

        let first = create_on_tmux(
            &ValidatedRequest {
                name: Some("alpha".into()),
                directory: Some(dir.clone()),
            },
            Some(&socket),
        )
        .unwrap();
        assert_eq!(first["name"], "alpha");
        assert!(first["id"].as_u64().is_some());
        assert_eq!(first["touchPaging"], true);
        assert_eq!(first["uploadVersion"], 1);
        assert!(first["managedInstance"].as_str().is_some());

        let dup = create_on_tmux(
            &ValidatedRequest {
                name: Some("alpha".into()),
                directory: None,
            },
            Some(&socket),
        )
        .unwrap_err();
        assert!(dup.to_string().contains("duplicate session"));

        let auto = create_on_tmux(
            &ValidatedRequest {
                name: None,
                directory: None,
            },
            Some(&socket),
        )
        .unwrap();
        assert!(auto["id"].as_u64().is_some());
        assert_ne!(auto["id"], first["id"]);
    }
}
