//! The Rust port of `internal/backup/store.go`.

#![forbid(unsafe_code)]

use std::fs;

const PROFILES_DIR: &str = "profiles";
const STORE_MARKER: &str = ".backup-store";

// Go `filepath.Join` 在 Unix 下按 `/` 连接首个非空段起的全部元素并执行词法 `filepath.Clean`，
// 不会像 `Path::join` 那样被后段前导 `/` 重置根路径，也会在访问文件系统前消解 `..`。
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

fn marker_path(home: &str) -> String {
    posix_join(&[home, PROFILES_DIR, STORE_MARKER])
}

fn has_store_marker(home: &str) -> bool {
    fs::metadata(marker_path(home)).is_ok()
}

/// Port of `Generation` (`internal/backup/store.go:45`).
pub fn generation(home: String) -> Result<String, String> {
    match fs::read(marker_path(&home)) {
        Ok(bytes) => match String::from_utf8(bytes) {
            Ok(text) => Ok(text),
            Err(err) => Ok(String::from_utf8_lossy(err.as_bytes()).into_owned()),
        },
        Err(_) => Ok(String::new()),
    }
}

/// Port of `InStore` (`internal/backup/store.go:50`).
pub fn in_store(home: String) -> Result<bool, String> {
    Ok(has_store_marker(&home))
}

/// Port of `DataPath` (`internal/backup/store.go:55`).
pub fn data_path(home: String, name: String) -> Result<String, String> {
    if has_store_marker(&home) {
        Ok(posix_join(&[&home, PROFILES_DIR, &name]))
    } else {
        Ok(posix_join(&[&home, &name]))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU64, Ordering};

    static NEXT_ID: AtomicU64 = AtomicU64::new(0);

    struct TempHome(PathBuf);

    impl TempHome {
        fn new() -> Self {
            let seq = NEXT_ID.fetch_add(1, Ordering::Relaxed);
            let dir = std::env::temp_dir().join(format!(
                "arkclash-backup-store-rs-{}-{seq}",
                std::process::id()
            ));
            let _ = fs::remove_dir_all(&dir);
            fs::create_dir_all(&dir).expect("create temp home");
            Self(dir)
        }

        fn path_str(&self) -> String {
            self.0.to_str().expect("utf-8 temp path").to_string()
        }
    }

    impl Drop for TempHome {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn unmigrated_and_migrated_store_paths() {
        let home = TempHome::new();
        let home_str = home.path_str();

        assert_eq!(in_store(home_str.clone()), Ok(false));
        assert_eq!(generation(home_str.clone()), Ok(String::new()));
        assert_eq!(
            data_path(home_str.clone(), "dns-overrides.json".into()),
            Ok(format!("{home_str}/dns-overrides.json"))
        );

        let profiles = home.0.join("profiles");
        fs::create_dir_all(&profiles).expect("create profiles");
        fs::write(profiles.join(".backup-store"), b"b0123456789abcdef01234567")
            .expect("write marker");

        assert_eq!(in_store(home_str.clone()), Ok(true));
        assert_eq!(
            generation(home_str.clone()),
            Ok("b0123456789abcdef01234567".into())
        );
        assert_eq!(
            data_path(home_str.clone(), "dns-overrides.json".into()),
            Ok(format!("{home_str}/profiles/dns-overrides.json"))
        );
        assert_eq!(
            data_path(format!("{home_str}/ghost/.."), "/abs/item.json".into()),
            Ok(format!("{home_str}/profiles/abs/item.json"))
        );
    }

    #[test]
    fn posix_join_matches_go_filepath_join_edges() {
        assert_eq!(data_path(String::new(), String::new()), Ok(String::new()));
        assert_eq!(data_path(String::new(), ".".into()), Ok(".".into()));
        assert_eq!(data_path(".".into(), String::new()), Ok(".".into()));
        assert_eq!(data_path("/".into(), "..".into()), Ok("/".into()));
        assert_eq!(data_path("a\\b\\c".into(), "..".into()), Ok(".".into()));
        assert_eq!(
            data_path("home/sub".into(), "/abs/name.json".into()),
            Ok("home/sub/abs/name.json".into())
        );
    }
}
