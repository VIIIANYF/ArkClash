use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64_STD;
use rustls::crypto::CryptoProvider;
use serde::Deserialize;
use ureq::Agent;
use ureq::config::Config;
use ureq::tls::{RootCerts, TlsConfig, TlsProvider};
use url::Url;

use crate::archive::MAX_ARCHIVE;
use crate::error::{StoreError, StoreResult};
use crate::store::{revision, valid_id};

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct DavSettings {
    pub address: String,
    pub username: String,
    pub password: String,
    pub file_name: String,
}

pub fn workspace_archive(home: &str, id: &str) -> StoreResult<PathBuf> {
    if !valid_id(id) || !id.starts_with("backup-") {
        return Err(StoreError::Io);
    }
    Ok(Path::new(home).join(id).join("archive.zip"))
}

fn valid_dav_url(u: &Url) -> bool {
    matches!(u.scheme(), "http" | "https") && u.host_str().is_some_and(|h| !h.is_empty())
}

fn dav_url(settings: &DavSettings) -> StoreResult<Url> {
    if settings.address.len() > 2048
        || settings.username.len() > 128
        || settings.password.len() > 4096
        || settings.username.is_empty()
        || settings.password.is_empty()
        || settings.file_name.is_empty()
        || settings.file_name.len() > 255
        || settings.username.contains([':', '\r', '\n'])
        || settings.file_name.contains([
            '/', '\\', ':', '*', '?', '"', '<', '>', '|', '\0', '\r', '\n',
        ])
        || settings.file_name == "."
        || settings.file_name == ".."
    {
        return Err(StoreError::DavSettings);
    }
    let parsed = Url::parse(&settings.address).map_err(|_| StoreError::DavSettings)?;
    if !valid_dav_url(&parsed)
        || !parsed.username().is_empty()
        || parsed.password().is_some()
        || parsed.query().is_some()
        || parsed.fragment().is_some()
        || has_empty_userinfo(&settings.address)
    {
        return Err(StoreError::DavSettings);
    }
    Ok(parsed)
}

fn has_empty_userinfo(raw: &str) -> bool {
    if let Some((_, rest)) = raw.split_once("://") {
        let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
        return authority.contains('@');
    }
    false
}

/// 按 Go `url.PathEscape` 规则编码单个路径段（保留非转义字符，其余字节转大写 `%XX`）。
fn path_escape(segment: &str) -> String {
    let mut out = String::with_capacity(segment.len());
    for &b in segment.as_bytes() {
        let unescaped = b.is_ascii_alphanumeric()
            || matches!(
                b,
                b'-' | b'_' | b'.' | b'~' | b'$' | b'&' | b'+' | b',' | b':' | b';' | b'=' | b'@'
            );
        if unescaped {
            out.push(b as char);
        } else {
            out.push('%');
            let hi = b >> 4;
            let lo = b & 0x0f;
            out.push(hex_upper(hi));
            out.push(hex_upper(lo));
        }
    }
    out
}

fn hex_upper(nibble: u8) -> char {
    match nibble {
        0..=9 => (b'0' + nibble) as char,
        10..=15 => (b'A' + (nibble - 10)) as char,
        _ => '0',
    }
}

fn build_agent() -> StoreResult<Agent> {
    // 显式使用 ring 避免 OHOS NDK 交叉编译引入 aws-lc-rs 的 CMake/汇编构建链。
    #[expect(
        deprecated,
        reason = "ring keeps OHOS NDK cross-compile free of aws-lc-rs CMake"
    )]
    let provider: Arc<CryptoProvider> = Arc::new(rustls::crypto::ring::default_provider());
    let tls = TlsConfig::builder()
        .provider(TlsProvider::Rustls)
        .root_certs(RootCerts::WebPki)
        .unversioned_rustls_crypto_provider(provider)
        .build();
    let config = Config::builder()
        .proxy(None)
        .allow_non_standard_methods(true)
        .max_redirects(0)
        .http_status_as_error(false)
        .timeout_connect(Some(Duration::from_secs(8)))
        .timeout_recv_response(Some(Duration::from_secs(60)))
        .timeout_global(Some(Duration::from_secs(128)))
        .tls_config(tls)
        .build();
    Ok(Agent::new_with_config(config))
}

pub fn dav(settings: &DavSettings, action: &str, file: &Path) -> StoreResult<()> {
    let base = dav_url(settings)?;
    let agent = build_agent()?;

    let mut folder = base.clone();
    let trimmed_base_path = base.path().trim_end_matches('/');
    folder.set_path(&format!("{trimmed_base_path}/ArkClash"));

    let mut target = folder.clone();
    let escaped_file = path_escape(&settings.file_name);
    target.set_path(&format!("{}/{escaped_file}", folder.path()));

    match action {
        "probe" => {
            let resp = dav_request(&agent, settings, "OPTIONS", &base, None)?;
            finish_dav(resp, &[200, 204])
        }
        "upload" => {
            let resp = dav_request(&agent, settings, "MKCOL", &folder, None)?;
            finish_dav(resp, &[200, 201, 204, 405])?;
            let resp = dav_request(&agent, settings, "PUT", &target, Some(file))?;
            finish_dav(resp, &[200, 201, 204])
        }
        "download" => {
            let resp = dav_request(&agent, settings, "GET", &target, None)?;
            let code = resp.status().as_u16();
            if code != 200 && code != 206 {
                return Err(StoreError::DavHttp(code));
            }
            save_dav(resp, file)
        }
        _ => Err(StoreError::DavSettings),
    }
}

fn finish_dav(resp: ureq::http::Response<ureq::Body>, accepted: &[u16]) -> StoreResult<()> {
    let code = resp.status().as_u16();
    if accepted.contains(&code) {
        Ok(())
    } else {
        Err(StoreError::DavHttp(code))
    }
}

fn save_dav(mut resp: ureq::http::Response<ureq::Body>, dest: &Path) -> StoreResult<()> {
    let code = resp.status().as_u16();
    if let Some(cl) = resp
        .headers()
        .get("content-length")
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.parse::<u64>().ok())
        && cl >= MAX_ARCHIVE
    {
        return Err(StoreError::Limit);
    }

    let mut expected: Option<u64> = None;
    if code == 206 {
        let range = resp
            .headers()
            .get("content-range")
            .and_then(|v| v.to_str().ok())
            .unwrap_or("");
        let parsed = parse_full_range(range).ok_or(StoreError::DavResponse)?;
        expected = Some(parsed);
    }

    let mut out = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(dest)
        .map_err(|_| StoreError::Io)?;

    let mut reader = resp.body_mut().as_reader().take(MAX_ARCHIVE);
    let copy_res = io::copy(&mut reader, &mut out);
    let sync_res = out.sync_all();
    drop(out);

    let result = match (copy_res, sync_res) {
        (Ok(n), _) if n >= MAX_ARCHIVE => Err(StoreError::Limit),
        (Ok(n), Ok(())) => {
            if expected.is_some_and(|exp| n != exp) {
                Err(StoreError::DavResponse)
            } else {
                Ok(())
            }
        }
        (Err(_), _) => Err(StoreError::DavResponse),
        (Ok(_), Err(_)) => Err(StoreError::Io),
    };
    if result.is_err() {
        let _ = fs::remove_file(dest);
    }
    result
}

fn parse_full_range(header: &str) -> Option<u64> {
    let rest = header.strip_prefix("bytes 0-")?;
    let (end_s, total_s) = rest.split_once('/')?;
    let end: u64 = end_s.parse().ok()?;
    let total: u64 = total_s.parse().ok()?;
    if total < 1 || end != total - 1 {
        return None;
    }
    if header != format!("bytes 0-{end}/{total}") {
        return None;
    }
    Some(total)
}

fn origin(u: &Url) -> String {
    let port = u
        .port()
        .unwrap_or_else(|| if u.scheme() == "https" { 443 } else { 80 });
    let host = u.host_str().unwrap_or("").to_ascii_lowercase();
    if host.contains(':') {
        format!("{}://[{host}]:{port}", u.scheme())
    } else {
        format!("{}://{host}:{port}", u.scheme())
    }
}

fn request_uri(u: &Url) -> String {
    match u.query() {
        Some(q) => format!("{}?{q}", u.path()),
        None => u.path().to_string(),
    }
}

fn start_dav_request(
    agent: &Agent,
    method: &str,
    target: &Url,
    auth: &str,
    source: Option<&Path>,
) -> StoreResult<ureq::http::Response<ureq::Body>> {
    let parsed_method =
        ureq::http::Method::from_bytes(method.as_bytes()).map_err(|_| StoreError::DavSettings)?;
    let mut builder = ureq::http::Request::builder()
        .method(parsed_method)
        .uri(target.as_str())
        .header("Connection", "close");
    if !auth.is_empty() {
        builder = builder.header("Authorization", auth);
    }
    if let Some(src) = source {
        let file = File::open(src).map_err(|_| StoreError::Io)?;
        let size = file.metadata().map_err(|_| StoreError::Io)?.len();
        builder = builder
            .header("Content-Type", "application/octet-stream")
            .header("Content-Length", size.to_string());
        let req = builder
            .body(ureq::SendBody::from_owned_reader(file))
            .map_err(|_| StoreError::DavSettings)?;
        agent.run(req).map_err(|_| StoreError::DavNetwork)
    } else {
        let req = builder
            .body(ureq::SendBody::none())
            .map_err(|_| StoreError::DavSettings)?;
        agent.run(req).map_err(|_| StoreError::DavNetwork)
    }
}

fn dav_request(
    agent: &Agent,
    settings: &DavSettings,
    method: &str,
    initial_target: &Url,
    source: Option<&Path>,
) -> StoreResult<ureq::http::Response<ureq::Body>> {
    let basic = format!(
        "Basic {}",
        BASE64_STD.encode(format!("{}:{}", settings.username, settings.password))
    );
    let mut target = initial_target.clone();
    let mut auth = basic.clone();
    let mut allow_auth = true;
    let mut retried = false;

    for _ in 0..5 {
        let resp = start_dav_request(agent, method, &target, &auth, source)?;
        match resp.status().as_u16() {
            401 => {
                if allow_auth && !retried {
                    let challenges: Vec<&str> = resp
                        .headers()
                        .get_all("www-authenticate")
                        .iter()
                        .filter_map(|v| v.to_str().ok())
                        .collect();
                    if let Some(digest) =
                        digest_header(&challenges, settings, method, &request_uri(&target))?
                    {
                        auth = digest;
                        retried = true;
                        continue;
                    }
                }
                return Ok(resp);
            }
            301 | 302 | 303 | 307 | 308 => {
                let loc = resp
                    .headers()
                    .get("location")
                    .and_then(|v| v.to_str().ok())
                    .ok_or(StoreError::DavResponse)?;
                let next = target.join(loc).map_err(|_| StoreError::DavResponse)?;
                if !valid_dav_url(&next)
                    || !next.username().is_empty()
                    || next.password().is_some()
                    || has_empty_userinfo(loc)
                {
                    return Err(StoreError::DavResponse);
                }
                allow_auth = allow_auth && origin(&target) == origin(&next);
                target = next;
                auth = if allow_auth {
                    basic.clone()
                } else {
                    String::new()
                };
            }
            _ => return Ok(resp),
        }
    }
    Err(StoreError::DavResponse)
}

fn is_ascii_ws(b: u8) -> bool {
    matches!(b, b'\t' | b'\n' | 0x0c | b'\r' | b' ')
}

fn parse_digest_params(input: &str) -> BTreeMap<String, String> {
    let bytes = input.as_bytes();
    let len = bytes.len();
    let mut params = BTreeMap::new();
    let mut i = 0;
    while i < len {
        if !bytes[i].is_ascii_alphabetic() {
            i += 1;
            continue;
        }
        let key_start = i;
        let mut j = i + 1;
        while j < len && (bytes[j].is_ascii_alphanumeric() || bytes[j] == b'_' || bytes[j] == b'-')
        {
            j += 1;
        }
        let key_end = j;
        while j < len && is_ascii_ws(bytes[j]) {
            j += 1;
        }
        if j >= len || bytes[j] != b'=' {
            i += 1;
            continue;
        }
        j += 1;
        while j < len && is_ascii_ws(bytes[j]) {
            j += 1;
        }
        if j >= len {
            break;
        }
        let val_start = j;
        if bytes[j] == b'"' {
            j += 1;
            let mut closed = false;
            while j < len {
                if bytes[j] == b'\\' && j + 1 < len {
                    j += 2;
                } else if bytes[j] == b'"' {
                    j += 1;
                    closed = true;
                    break;
                } else {
                    j += 1;
                }
            }
            if !closed {
                i += 1;
                continue;
            }
        } else {
            while j < len && bytes[j] != b',' && !is_ascii_ws(bytes[j]) {
                j += 1;
            }
            if j == val_start {
                i += 1;
                continue;
            }
        }
        let key = input[key_start..key_end].to_ascii_lowercase();
        let val = unquote_digest(&input[val_start..j]);
        params.insert(key, val);
        i = j;
    }
    params
}

fn digest_header(
    challenges: &[&str],
    settings: &DavSettings,
    method: &str,
    uri: &str,
) -> StoreResult<Option<String>> {
    for &value in challenges {
        if value.len() < 7 || value.len() > 16384 || !value[..7].eq_ignore_ascii_case("Digest ") {
            continue;
        }
        let params = parse_digest_params(&value[7..]);
        if let Some(header) = build_digest(&params, settings, method, uri)? {
            return Ok(Some(header));
        }
    }
    Ok(None)
}

fn unquote_digest(s: &str) -> String {
    if let Some(inner) = s.strip_prefix('"').and_then(|rest| rest.strip_suffix('"')) {
        inner.replace(r#"\""#, "\"").replace(r"\\", r"\")
    } else {
        s.to_string()
    }
}

fn quote_digest(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str(r#"\""#),
            '\\' => out.push_str(r"\\"),
            '\r' => out.push_str(r"\r"),
            '\n' => out.push_str(r"\n"),
            '\t' => out.push_str(r"\t"),
            c if c.is_control() => {
                out.push_str(&format!("\\u{:04x}", c as u32));
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

const RFC2617_SHIFT: [u32; 64] = [
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9,
    14, 20, 5, 9, 14, 20, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 6, 10, 15,
    21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
];

const RFC2617_TABLE: [u32; 64] = [
    0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
    0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
    0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
    0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
    0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
    0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
    0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
    0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
];

/// WebDAV HTTP Digest（RFC 2617）挑战响应固定要求使用 MD5 计算 H(A1)/H(A2)，并非密码存储哈希。
pub fn digest_md5(s: &str) -> String {
    let mut msg = s.as_bytes().to_vec();
    let bit_len = (msg.len() as u64).wrapping_mul(8);
    msg.push(0x80);
    while msg.len() % 64 != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_le_bytes());

    let mut a0: u32 = 0x67452301;
    let mut b0: u32 = 0xefcdab89;
    let mut c0: u32 = 0x98badcfe;
    let mut d0: u32 = 0x10325476;
    let mut m = [0u32; 16];

    for chunk in msg.as_chunks::<64>().0 {
        for (i, word) in m.iter_mut().enumerate() {
            let off = i * 4;
            *word =
                u32::from_le_bytes([chunk[off], chunk[off + 1], chunk[off + 2], chunk[off + 3]]);
        }
        let (mut a, mut b, mut c, mut d) = (a0, b0, c0, d0);
        for i in 0..64 {
            let (f, g) = if i < 16 {
                ((b & c) | (!b & d), i)
            } else if i < 32 {
                ((d & b) | (!d & c), (5 * i + 1) % 16)
            } else if i < 48 {
                (b ^ c ^ d, (3 * i + 5) % 16)
            } else {
                (c ^ (b | !d), (7 * i) % 16)
            };
            let f = f
                .wrapping_add(a)
                .wrapping_add(RFC2617_TABLE[i])
                .wrapping_add(m[g]);
            a = d;
            d = c;
            c = b;
            b = b.wrapping_add(f.rotate_left(RFC2617_SHIFT[i]));
        }
        a0 = a0.wrapping_add(a);
        b0 = b0.wrapping_add(b);
        c0 = c0.wrapping_add(c);
        d0 = d0.wrapping_add(d);
    }
    let mut out = [0u8; 16];
    out[0..4].copy_from_slice(&a0.to_le_bytes());
    out[4..8].copy_from_slice(&b0.to_le_bytes());
    out[8..12].copy_from_slice(&c0.to_le_bytes());
    out[12..16].copy_from_slice(&d0.to_le_bytes());
    hex::encode(out)
}

fn build_digest(
    params: &BTreeMap<String, String>,
    settings: &DavSettings,
    method: &str,
    uri: &str,
) -> StoreResult<Option<String>> {
    let realm = params.get("realm").map(String::as_str).unwrap_or("");
    let nonce = params.get("nonce").map(String::as_str).unwrap_or("");
    let algorithm = params.get("algorithm").map(String::as_str).unwrap_or("");
    if realm.is_empty()
        || nonce.is_empty()
        || (!algorithm.is_empty() && !algorithm.eq_ignore_ascii_case("MD5"))
    {
        return Ok(None);
    }
    let qop_raw = params.get("qop").map(String::as_str).unwrap_or("");
    let auth = qop_raw.split(',').any(|q| q.trim() == "auth");
    if !qop_raw.is_empty() && !auth {
        return Ok(None);
    }
    let mut parts = vec![
        format!("username={}", quote_digest(&settings.username)),
        format!("realm={}", quote_digest(realm)),
        format!("nonce={}", quote_digest(nonce)),
        format!("uri={}", quote_digest(uri)),
        "algorithm=MD5".to_string(),
    ];
    let ha1 = digest_md5(&format!(
        "{}:{realm}:{}",
        settings.username, settings.password
    ));
    let mut data = format!("{ha1}:{nonce}:");
    if auth {
        let cnonce = revision()?;
        data.push_str(&format!("00000001:{cnonce}:auth:"));
        parts.push("qop=auth".to_string());
        parts.push("nc=00000001".to_string());
        parts.push(format!("cnonce={}", quote_digest(&cnonce)));
    }
    if let Some(opaque) = params.get("opaque").filter(|s| !s.is_empty()) {
        parts.push(format!("opaque={}", quote_digest(opaque)));
    }
    let ha2 = digest_md5(&format!("{method}:{uri}"));
    let response = digest_md5(&format!("{data}{ha2}"));
    parts.push(format!("response={}", quote_digest(&response)));
    Ok(Some(format!("Digest {}", parts.join(", "))))
}
