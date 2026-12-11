//! The Rust port of `internal/subfetch/`.

#![forbid(unsafe_code)]

use std::borrow::Cow;

const DEFAULT_MIHOMO_VERSION: &str = "1.10.0";
const ERR_INVALID_PROFILE_PATH: &str = "invalid_profile_path";

fn format_user_agent(raw_version: &str) -> String {
    // Go `strings.TrimSpace` 裁剪 Unicode 空白字符，随后 `strings.TrimPrefix(..., "v")` 只剥离单个小写 `v`。
    let trimmed = raw_version.trim();
    let version = trimmed.strip_prefix('v').unwrap_or(trimmed);
    if version.is_empty() {
        "clash.meta ArkClash".to_string()
    } else {
        format!("clash.meta/{version} ArkClash")
    }
}

fn clean_segments(path: &str) -> (bool, Vec<&str>) {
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
    (rooted, stack)
}

fn join_segments(rooted: bool, segs: &[&str]) -> Cow<'static, str> {
    if rooted {
        if segs.is_empty() {
            return Cow::Borrowed("/");
        }
        let cap: usize = segs.iter().map(|s| s.len() + 1).sum();
        let mut out = String::with_capacity(cap);
        for seg in segs {
            out.push('/');
            out.push_str(seg);
        }
        Cow::Owned(out)
    } else if segs.is_empty() {
        Cow::Borrowed(".")
    } else {
        let cap: usize = segs.iter().map(|s| s.len()).sum::<usize>() + segs.len() - 1;
        let mut out = String::with_capacity(cap);
        for (i, seg) in segs.iter().enumerate() {
            if i > 0 {
                out.push('/');
            }
            out.push_str(seg);
        }
        Cow::Owned(out)
    }
}

fn posix_clean(path: &str) -> Cow<'static, str> {
    if path.is_empty() {
        return Cow::Borrowed(".");
    }
    let (rooted, stack) = clean_segments(path);
    join_segments(rooted, &stack)
}

// 等价于 Go `filepath.Dir(filepath.Clean(path))`，避免先构造完整 clean 字符串再二次切片 clean。
fn posix_dir_of_clean(path: &str) -> Cow<'static, str> {
    if path.is_empty() {
        return Cow::Borrowed(".");
    }
    let (rooted, stack) = clean_segments(path);
    let parent_len = stack.len().saturating_sub(1);
    join_segments(rooted, &stack[..parent_len])
}

/// Port of `DefaultUserAgent` (`internal/subfetch/fetch.go:26`).
pub fn default_user_agent() -> Result<String, String> {
    Ok(format_user_agent(DEFAULT_MIHOMO_VERSION))
}

/// Port of `CheckProfilePath` (`internal/subfetch/fetch.go:69`).
pub fn check_profile_path(home: String, path: String) -> Result<(), String> {
    if home.is_empty() {
        return Err(ERR_INVALID_PROFILE_PATH.to_string());
    }
    let dir = posix_dir_of_clean(&path);
    let home_clean = posix_clean(&home);
    let matches_allowed = match home_clean.as_ref() {
        "/" => dir == "/profiles" || dir == "/profile-work",
        "." => dir == "profiles" || dir == "profile-work",
        base => dir
            .strip_prefix(base)
            .is_some_and(|rest| rest == "/profiles" || rest == "/profile-work"),
    };
    if !matches_allowed {
        return Err(ERR_INVALID_PROFILE_PATH.to_string());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn formats_subscription_user_agent() {
        assert_eq!(
            default_user_agent(),
            Ok("clash.meta/1.10.0 ArkClash".to_string())
        );
        assert_eq!(format_user_agent("v1.19.34"), "clash.meta/1.19.34 ArkClash");
        assert_eq!(format_user_agent("  v  "), "clash.meta ArkClash");
        assert_eq!(format_user_agent(""), "clash.meta ArkClash");
    }

    #[test]
    fn validates_profile_and_work_directories() {
        assert_eq!(
            check_profile_path("/data/files".into(), "/data/files/profiles/a.yaml".into()),
            Ok(())
        );
        assert_eq!(
            check_profile_path(
                "/data/files".into(),
                "/data/files/profile-work/a.yaml.download".into()
            ),
            Ok(())
        );
        assert_eq!(
            check_profile_path(".".into(), "profiles/a.yaml".into()),
            Ok(())
        );
        assert_eq!(
            check_profile_path("a/..".into(), "profiles/a.yaml".into()),
            Ok(())
        );
        assert_eq!(
            check_profile_path("/".into(), "/profiles/a.yaml".into()),
            Ok(())
        );
        for (home, path) in [
            ("", "profiles/a.yaml"),
            ("/data/files", "/data/files/profiles"),
            ("/data/files", "/data/files/profiles/sub/a.yaml"),
            ("/data/files", "/data/files/profiles/.."),
            ("/data/files", "/data/files/other/a.yaml"),
        ] {
            assert_eq!(
                check_profile_path(home.into(), path.into()),
                Err("invalid_profile_path".into()),
                "expected rejection for home={home:?}, path={path:?}"
            );
        }
    }
}
