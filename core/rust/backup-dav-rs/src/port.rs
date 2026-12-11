//! The Rust port of `internal/backup/dav.go`.

#![forbid(unsafe_code)]

const BACKUP_PREFIX: &str = "backup-";
const ARCHIVE_NAME: &str = "archive.zip";
const ERR_IO: &str = "backup_io";

fn valid_id(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 120
        && !s.starts_with('.')
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
}

// Go `filepath.Join` 在 Unix 下按 `/` 连接首个非空段起的全部元素并执行词法 `filepath.Clean`，
// 不会像 `Path::join` 那样被后段前导 `/` 重置根路径，也会消解 `..` 与尾随 `/`。
fn posix_clean(path: &str) -> String {
    if path.is_empty() {
        return ".".to_string();
    }
    let rooted = path.as_bytes()[0] == b'/';
    let mut stack: Vec<&str> = Vec::new();
    for seg in path.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            if stack.last().is_some_and(|&top| top != "..") {
                stack.pop();
            } else if !rooted {
                stack.push("..");
            }
        } else {
            stack.push(seg);
        }
    }
    if rooted {
        if stack.is_empty() {
            return "/".to_string();
        }
        let mut out = String::with_capacity(path.len());
        for seg in stack {
            out.push('/');
            out.push_str(seg);
        }
        out
    } else if stack.is_empty() {
        ".".to_string()
    } else {
        stack.join("/")
    }
}

fn posix_join(elems: &[&str]) -> String {
    let Some(first) = elems.iter().position(|e| !e.is_empty()) else {
        return String::new();
    };
    posix_clean(&elems[first..].join("/"))
}

/// Port of `WorkspaceArchive` (`internal/backup/dav.go:365`).
pub fn workspace_archive(home: String, id: String) -> Result<String, String> {
    if !valid_id(&id) || !id.starts_with(BACKUP_PREFIX) {
        return Err(ERR_IO.to_string());
    }
    Ok(posix_join(&[&home, &id, ARCHIVE_NAME]))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_backup_workspace_ids() {
        assert_eq!(
            workspace_archive("/data/files".into(), "backup-1".into()),
            Ok("/data/files/backup-1/archive.zip".into())
        );
        assert_eq!(
            workspace_archive("/data/files".into(), "backup-".into()),
            Ok("/data/files/backup-/archive.zip".into())
        );
        assert_eq!(
            workspace_archive("/data/files".into(), "backup-..".into()),
            Ok("/data/files/backup-../archive.zip".into())
        );

        let max_id = format!("backup-{}", "a".repeat(113));
        assert_eq!(max_id.len(), 120);
        assert!(workspace_archive("/data".into(), max_id).is_ok());

        let too_long = format!("backup-{}", "a".repeat(114));
        assert_eq!(
            workspace_archive("/data".into(), too_long),
            Err("backup_io".into())
        );
        for bad in [
            "",
            "backup",
            "Backup-1",
            ".backup-1",
            "backup-1/2",
            "backup-1\\2",
            "backup-中文",
            "backup-İ",
            "backup-ſ",
        ] {
            assert_eq!(
                workspace_archive("/data".into(), bad.into()),
                Err("backup_io".into()),
                "expected ErrIO for id={bad:?}"
            );
        }
    }

    #[test]
    fn cleans_home_paths_like_go_filepath_join() {
        assert_eq!(
            workspace_archive(String::new(), "backup-1".into()),
            Ok("backup-1/archive.zip".into())
        );
        assert_eq!(
            workspace_archive(".".into(), "backup-1".into()),
            Ok("backup-1/archive.zip".into())
        );
        assert_eq!(
            workspace_archive("..".into(), "backup-1".into()),
            Ok("../backup-1/archive.zip".into())
        );
        assert_eq!(
            workspace_archive("/..".into(), "backup-1".into()),
            Ok("/backup-1/archive.zip".into())
        );
        assert_eq!(
            workspace_archive("a/..".into(), "backup-1".into()),
            Ok("backup-1/archive.zip".into())
        );
        assert_eq!(
            workspace_archive("/a/b/../c//".into(), "backup-1".into()),
            Ok("/a/c/backup-1/archive.zip".into())
        );
    }
}
