//! The Rust port of `internal/engine/`.

#![forbid(unsafe_code)]

use std::fs;
use std::io;

use serde_json::{Map, Value};

const PROFILES_DIR: &str = "profiles";
const ERR_SELECTION_READ_FAILED: &str = "selection_read_failed";

fn posix_clean(path: &str) -> String {
    if path.is_empty() {
        return ".".to_string();
    }
    let rooted = path.starts_with('/');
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

fn build_selection_path(home: &str, profile: &str) -> String {
    let filename = format!("{profile}.selected.json");
    posix_join(&[home, PROFILES_DIR, &filename])
}

/// Port of `SelectionPath` (`internal/engine/selection.go:49`).
pub fn selection_path(home: String, profile: String) -> Result<String, String> {
    Ok(build_selection_path(&home, &profile))
}

/// Port of `ReadSelections` (`internal/engine/selection.go:53`).
pub fn read_selections(home: String, profile: String) -> Result<Value, String> {
    let path = build_selection_path(&home, &profile);
    let body = match fs::read(&path) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Value::Object(Map::new())),
        Err(_) => return Err(ERR_SELECTION_READ_FAILED.to_string()),
    };
    let root: Value =
        serde_json::from_slice(&body).map_err(|_| ERR_SELECTION_READ_FAILED.to_string())?;
    let Value::Object(obj) = root else {
        return Err(ERR_SELECTION_READ_FAILED.to_string());
    };
    let mut selected = Map::with_capacity(obj.len());
    for (group, target) in obj {
        match target {
            Value::String(s) => {
                selected.insert(group, Value::String(s));
            }
            // Go `json.Unmarshal` 解码 `map[string]string` 时将 JSON `null` 值映射为空串 `""`。
            Value::Null => {
                selected.insert(group, Value::String(String::new()));
            }
            _ => return Err(ERR_SELECTION_READ_FAILED.to_string()),
        }
    }
    Ok(Value::Object(selected))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU64, Ordering};

    static NEXT_ID: AtomicU64 = AtomicU64::new(0);

    struct TempHome(PathBuf);

    impl TempHome {
        fn new() -> Self {
            let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
            let dir = std::env::temp_dir()
                .join(format!("arkclash-engine-rs-{}-{id}", std::process::id()));
            let _ = fs::remove_dir_all(&dir);
            fs::create_dir_all(dir.join("profiles")).expect("create profiles dir");
            Self(dir)
        }

        fn home(&self) -> String {
            self.0.to_string_lossy().into_owned()
        }
    }

    impl Drop for TempHome {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn builds_selection_paths_like_go_filepath_join() {
        assert_eq!(
            selection_path("/data/files".into(), "default".into()),
            Ok("/data/files/profiles/default.selected.json".into())
        );
        assert_eq!(
            selection_path(String::new(), "p1".into()),
            Ok("profiles/p1.selected.json".into())
        );
        assert_eq!(
            selection_path("/data/files/".into(), "a/../p1".into()),
            Ok("/data/files/profiles/p1.selected.json".into())
        );
    }

    #[test]
    fn reads_and_validates_selection_maps() {
        let tmp = TempHome::new();
        let home = tmp.home();
        assert_eq!(
            read_selections(home.clone(), "missing".into()),
            Ok(json!({}))
        );

        fs::write(
            tmp.0.join("profiles/p1.selected.json"),
            r#"{"Proxy":"HK-01","Fallback":null}"#,
        )
        .expect("write p1");
        assert_eq!(
            read_selections(home.clone(), "p1".into()),
            Ok(json!({ "Proxy": "HK-01", "Fallback": "" }))
        );

        for bad in ["null", "[]", r#"{"Proxy":123}"#, "{"] {
            fs::write(tmp.0.join("profiles/bad.selected.json"), bad).expect("write bad");
            assert_eq!(
                read_selections(home.clone(), "bad".into()),
                Err("selection_read_failed".into())
            );
        }
        assert_eq!(
            read_selections("/dev/null".into(), "p1".into()),
            Err("selection_read_failed".into())
        );
    }
}
