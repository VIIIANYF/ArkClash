//! The Rust port of `internal/geo/`.

#![forbid(unsafe_code)]

use std::net::Ipv6Addr;

const MAX_URL_LEN: usize = 2048;

#[inline]
fn is_hex(b: u8) -> bool {
    b.is_ascii_hexdigit()
}

#[inline]
fn unhex(b: u8) -> u8 {
    match b {
        b'0'..=b'9' => b - b'0',
        b'a'..=b'f' => b - b'a' + 10,
        b'A'..=b'F' => b - b'A' + 10,
        _ => 0,
    }
}

// 精确对应 Go 1.26 `net/url/gen_encoding_table.go` 中 `shouldEscape(c, encodeHost | encodeZone)`。
#[inline]
fn should_escape_host(c: u8) -> bool {
    !(c.is_ascii_alphanumeric()
        || matches!(
            c,
            b'!' | b'$'
                | b'&'
                | b'\''
                | b'('
                | b')'
                | b'*'
                | b'+'
                | b','
                | b';'
                | b'='
                | b':'
                | b'['
                | b']'
                | b'<'
                | b'>'
                | b'"'
                | b'-'
                | b'_'
                | b'.'
                | b'~'
        ))
}

// 校验 `encodePath` / `encodeFragment` 的百分号转义合法性（非 `%` 字节在预过滤控制字符后均允许）。
fn valid_percent_escapes(bytes: &[u8]) -> bool {
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() || !is_hex(bytes[i + 1]) || !is_hex(bytes[i + 2]) {
                return false;
            }
            i += 3;
        } else {
            i += 1;
        }
    }
    true
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum HostEscapeMode {
    Host,
    Zone,
}

fn unescape_host_bytes(bytes: &[u8], mode: HostEscapeMode) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if b == b'%' {
            if i + 2 >= bytes.len() || !is_hex(bytes[i + 1]) || !is_hex(bytes[i + 2]) {
                return None;
            }
            let hi = unhex(bytes[i + 1]);
            let lo = unhex(bytes[i + 2]);
            let val = (hi << 4) | lo;
            match mode {
                HostEscapeMode::Host => {
                    if hi < 8 && &bytes[i..i + 3] != b"%25" {
                        return None;
                    }
                }
                HostEscapeMode::Zone => {
                    if &bytes[i..i + 3] != b"%25" && val != b' ' && should_escape_host(val) {
                        return None;
                    }
                }
            }
            out.push(val);
            i += 3;
        } else {
            if b < 0x80 && should_escape_host(b) {
                return None;
            }
            out.push(b);
            i += 1;
        }
    }
    Some(out)
}

#[inline]
fn valid_optional_port(colon_port: &[u8]) -> bool {
    colon_port.is_empty()
        || (colon_port[0] == b':' && colon_port[1..].iter().all(u8::is_ascii_digit))
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|w| w == needle)
}

fn valid_http_authority(authority: &[u8]) -> bool {
    // 含 `@` 时 Go `parseAuthority` 要么报错要么返回非 nil `User`，`ValidURL` 要求 `target.User == nil`。
    if authority.is_empty() || authority.contains(&b'@') {
        return false;
    }
    if let Some(open_idx) = authority.iter().rposition(|&b| b == b'[') {
        if open_idx > 0 {
            return false;
        }
        let Some(close_idx) = authority.iter().rposition(|&b| b == b']') else {
            return false;
        };
        let colon_port = &authority[close_idx + 1..];
        if !valid_optional_port(colon_port) {
            return false;
        }
        if unescape_host_bytes(colon_port, HostEscapeMode::Host).is_none() {
            return false;
        }
        let inner = &authority[1..close_idx];
        let unescaped = if let Some(zone_idx) = find_subslice(inner, b"%25") {
            let Some(mut host_part) = unescape_host_bytes(&inner[..zone_idx], HostEscapeMode::Host)
            else {
                return false;
            };
            let Some(zone_part) = unescape_host_bytes(&inner[zone_idx..], HostEscapeMode::Zone)
            else {
                return false;
            };
            host_part.extend_from_slice(&zone_part);
            host_part
        } else {
            let Some(host_part) = unescape_host_bytes(inner, HostEscapeMode::Host) else {
                return false;
            };
            host_part
        };
        let (ip_bytes, has_valid_zone) = match unescaped.iter().position(|&b| b == b'%') {
            Some(idx) => (&unescaped[..idx], idx + 1 < unescaped.len()),
            None => (unescaped.as_slice(), true),
        };
        if !has_valid_zone {
            return false;
        }
        let Ok(ip_str) = std::str::from_utf8(ip_bytes) else {
            return false;
        };
        ip_str.parse::<Ipv6Addr>().is_ok()
    } else {
        let host_only = if let Some(colon_idx) = authority.iter().position(|&b| b == b':') {
            // Go 1.26 对 http/https 严格拒绝非方括号主机名出现多个冒号。
            if !valid_optional_port(&authority[colon_idx..]) {
                return false;
            }
            &authority[..colon_idx]
        } else {
            authority
        };
        !host_only.is_empty() && unescape_host_bytes(authority, HostEscapeMode::Host).is_some()
    }
}

/// Port of `ValidURL` (`internal/geo/settings.go:90`).
pub fn valid_url(source: String) -> Result<bool, String> {
    let bytes = source.as_bytes();
    if bytes.is_empty() || bytes.len() > MAX_URL_LEN {
        return Ok(false);
    }
    if bytes.iter().any(|&b| b <= b' ' || b == 127 || b == b'\\') {
        return Ok(false);
    }
    let (before_frag, frag) = match bytes.iter().position(|&b| b == b'#') {
        Some(idx) => (&bytes[..idx], &bytes[idx + 1..]),
        None => (bytes, &[][..]),
    };
    if !frag.is_empty() && !valid_percent_escapes(frag) {
        return Ok(false);
    }
    let Some(colon_idx) = before_frag.iter().position(|&b| b == b':') else {
        return Ok(false);
    };
    let scheme = &before_frag[..colon_idx];
    if !scheme.eq_ignore_ascii_case(b"http") && !scheme.eq_ignore_ascii_case(b"https") {
        return Ok(false);
    }
    let after_scheme = &before_frag[colon_idx + 1..];
    let before_query = match after_scheme.iter().position(|&b| b == b'?') {
        Some(idx) => &after_scheme[..idx],
        None => after_scheme,
    };
    let Some(after_slashes) = before_query.strip_prefix(b"//") else {
        return Ok(false);
    };
    let (authority, path) = match after_slashes.iter().position(|&b| b == b'/') {
        Some(idx) => (&after_slashes[..idx], &after_slashes[idx..]),
        None => (after_slashes, &[][..]),
    };
    Ok(valid_http_authority(authority) && valid_percent_escapes(path))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_valid_http_and_https_urls() {
        for good in [
            "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.metadb",
            "http://example.com/geoip.dat",
            "HTTPS://example.com:8443/path?x=%zz#ok%20frag",
            "https://[::1]:8080/a",
            "https://[::1%25eth0]/a",
            "https://例子.测试/geo.dat",
            "https://example.com:/a",
        ] {
            assert_eq!(valid_url(good.into()), Ok(true), "expected valid: {good}");
        }
    }

    #[test]
    fn rejects_malformed_or_disallowed_urls() {
        let too_long = format!("https://example.com/{}", "a".repeat(2029));
        assert_eq!(valid_url(too_long), Ok(false));
        for bad in [
            "",
            "ftp://example.com/a",
            "http:example.com/a",
            "http:///missing",
            "https://user:password@example.com/a",
            "https://@example.com/a",
            "https://:8080/a",
            "https://example.com/%zz",
            "https://example.com/#%zz",
            "https://ex%61mple.com/a",
            "https://ex`ample.com/a",
            "https://example.com/a\\b",
            "https://example.com/a b",
            "https://[127.0.0.1]/a",
            "https://[:80]/a",
            "https://a:b:c/d",
        ] {
            assert_eq!(valid_url(bad.into()), Ok(false), "expected invalid: {bad}");
        }
    }
}
