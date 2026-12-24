//! On-disk format version for a Lasso data directory.
//!
//! The marker is `{data_dir}/.lasso-format`:
//!
//! ```json
//! { "version": 2 }
//! ```
//!
//! A missing marker identifies a new Lasso data directory. The marker records
//! the layout version supported by this binary.
//!
//! Format 1 only introduced the marker. Format 2 is the key-and-prefix
//! layout: a key that is also a prefix is stored at `<key>/.lasso.object`.
//! A marker newer than this binary is refused.

use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

/// Layout this binary can read and write.
///
/// Format 2 is the key-and-prefix layout (`<key>/.lasso.object`).
pub const CURRENT_FORMAT_VERSION: u32 = 2;

/// Version identifying key-and-prefix object layout.
pub const KEY_AND_PREFIX_FORMAT_VERSION: u32 = 2;

/// File name of the marker, relative to the data directory.
pub const FORMAT_FILENAME: &str = ".lasso-format";

#[derive(Debug, thiserror::Error)]
pub enum FormatError {
    #[error(
        "refusing to open data directory {path}: it uses on-disk format version {found}, \
         but this Lasso release only understands version {supported}. \
         Install a newer Lasso binary before using this data directory.{hint}"
    )]
    Newer {
        path: String,
        found: u32,
        supported: u32,
        hint: &'static str,
    },
    #[error("refusing to open {path}: it is not a readable Lasso format marker ({message})")]
    Invalid { path: String, message: String },
    #[error("failed to read the on-disk format marker {path}: {source}")]
    Read {
        path: String,
        source: std::io::Error,
    },
    #[error("failed to update the on-disk format marker {path}: {source}{hint}")]
    Update {
        path: String,
        source: std::io::Error,
        hint: &'static str,
    },
}

fn read_error(path: &Path, source: std::io::Error) -> FormatError {
    FormatError::Read {
        path: path.display().to_string(),
        source,
    }
}

fn update_error(path: &Path, source: std::io::Error) -> FormatError {
    let hint = if source.kind() == std::io::ErrorKind::PermissionDenied {
        ". The data directory is not writable by this process. In Docker the image runs as uid 999. Use a named volume (-v lasso-data:/data). For a bind mount, chown 999:999 <host-path>, or start the container with --user matching the directory owner."
    } else {
        ""
    };
    FormatError::Update {
        path: path.display().to_string(),
        source,
        hint,
    }
}

#[derive(Debug, Serialize, Deserialize)]
struct FormatFile {
    version: u32,
}

/// Refuse a newer marker without creating the directory or writing the marker.
///
/// Used by read-only `lasso check`. `serve`, `check --repair`, `keyring rotate`,
/// and `keyring merge` call [`ensure_current`] only after they hold the data-directory lock.
pub async fn ensure_readable(data_dir: impl AsRef<Path>) -> Result<u32, FormatError> {
    let data_dir = data_dir.as_ref();
    if !tokio::fs::try_exists(data_dir)
        .await
        .map_err(|err| read_error(data_dir, err))?
    {
        return Ok(0);
    }
    let found = read_format_version(data_dir).await?;
    if found > CURRENT_FORMAT_VERSION {
        return Err(newer_error(data_dir, found, CURRENT_FORMAT_VERSION));
    }
    Ok(found)
}

/// Create a fresh data directory and write its format marker, or refuse a newer marker.
pub async fn ensure_current(data_dir: impl AsRef<Path>) -> Result<u32, FormatError> {
    let data_dir = data_dir.as_ref();
    tokio::fs::create_dir_all(data_dir)
        .await
        .map_err(|err| update_error(data_dir, err))?;
    let found = read_format_version(data_dir).await?;
    if found > CURRENT_FORMAT_VERSION {
        return Err(newer_error(data_dir, found, CURRENT_FORMAT_VERSION));
    }
    if found == 0 {
        write_format_version(data_dir, CURRENT_FORMAT_VERSION).await?;
    }
    Ok(CURRENT_FORMAT_VERSION)
}

fn newer_error(data_dir: &Path, found: u32, supported: u32) -> FormatError {
    let hint = if found == KEY_AND_PREFIX_FORMAT_VERSION
        && supported < KEY_AND_PREFIX_FORMAT_VERSION
    {
        " Format 2 stores a key that is also a prefix at <key>/.lasso.object. That layout is one-way: a build that only understands format 1 must not open this directory."
    } else {
        ""
    };
    FormatError::Newer {
        path: data_dir.display().to_string(),
        found,
        supported,
        hint,
    }
}

async fn read_format_version(data_dir: &Path) -> Result<u32, FormatError> {
    let path = data_dir.join(FORMAT_FILENAME);
    match tokio::fs::read(&path).await {
        Ok(bytes) => parse_format_version(&path, &bytes),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(0),
        Err(err) => Err(read_error(&path, err)),
    }
}

fn parse_format_version(path: &Path, bytes: &[u8]) -> Result<u32, FormatError> {
    let marker: FormatFile = serde_json::from_slice(bytes).map_err(|err| FormatError::Invalid {
        path: path.display().to_string(),
        message: err.to_string(),
    })?;
    Ok(marker.version)
}

async fn write_format_version(data_dir: &Path, version: u32) -> Result<(), FormatError> {
    let path = data_dir.join(FORMAT_FILENAME);
    let tmp = temp_marker_path(data_dir);
    let _guard = TempFileGuard(tmp.clone());
    let mut body = serde_json::to_vec_pretty(&FormatFile { version }).map_err(|err| {
        update_error(
            &path,
            std::io::Error::new(std::io::ErrorKind::InvalidData, err),
        )
    })?;
    body.push(b'\n');
    tokio::fs::write(&tmp, &body)
        .await
        .map_err(|err| update_error(&path, err))?;
    let file = tokio::fs::OpenOptions::new()
        .write(true)
        .open(&tmp)
        .await
        .map_err(|err| update_error(&path, err))?;
    file.sync_all()
        .await
        .map_err(|err| update_error(&path, err))?;
    drop(file);
    tokio::fs::rename(&tmp, &path)
        .await
        .map_err(|err| update_error(&path, err))?;
    Ok(())
}

fn temp_marker_path(data_dir: &Path) -> PathBuf {
    data_dir.join(format!(
        ".{FORMAT_FILENAME}.{}.{}.tmp",
        std::process::id(),
        uuid::Uuid::new_v4()
    ))
}

struct TempFileGuard(PathBuf);

impl Drop for TempFileGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    async fn marker_bytes(dir: &Path) -> Option<Vec<u8>> {
        match tokio::fs::read(dir.join(FORMAT_FILENAME)).await {
            Ok(bytes) => Some(bytes),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => None,
            Err(err) => panic!("read marker: {err}"),
        }
    }

    #[tokio::test]
    async fn fresh_directory_writes_current_marker() {
        let dir = tempfile::tempdir().unwrap();
        let version = ensure_current(dir.path()).await.unwrap();
        assert_eq!(version, CURRENT_FORMAT_VERSION);

        let raw = marker_bytes(dir.path()).await.unwrap();
        let parsed: serde_json::Value = serde_json::from_slice(&raw).unwrap();
        assert_eq!(parsed["version"], CURRENT_FORMAT_VERSION);
        assert!(raw.ends_with(b"\n"));

        let again = ensure_current(dir.path()).await.unwrap();
        assert_eq!(again, CURRENT_FORMAT_VERSION);
        assert_eq!(marker_bytes(dir.path()).await.unwrap(), raw);
    }

    #[tokio::test]
    async fn current_marker_is_not_rewritten() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(FORMAT_FILENAME);
        let original = b"{\"version\":2}\n";
        std::fs::write(&path, original).unwrap();

        assert_eq!(ensure_current(dir.path()).await.unwrap(), 2);
        assert_eq!(std::fs::read(path).unwrap(), original);
    }

    #[tokio::test]
    async fn newer_marker_refuses_to_start_without_changing_the_file() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(FORMAT_FILENAME);
        let original = b"{\"version\":99,\"extra\":true}\n";
        std::fs::write(&path, original).unwrap();

        let err = ensure_current(dir.path()).await.unwrap_err();
        let message = err.to_string();
        assert!(message.contains("refusing to open"), "{message}");
        assert!(message.contains("version 99"), "{message}");
        assert!(message.contains("version 2"), "{message}");
        assert!(
            message.contains(&dir.path().display().to_string()),
            "{message}"
        );
        assert_eq!(std::fs::read(path).unwrap(), original);
    }
}
