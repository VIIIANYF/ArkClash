use std::borrow::Cow;
use std::collections::BTreeMap;

use percent_encoding::{AsciiSet, NON_ALPHANUMERIC, percent_decode_str, utf8_percent_encode};

use crate::fallback;

const QUERY: &AsciiSet = &NON_ALPHANUMERIC
    .remove(b'-')
    .remove(b'_')
    .remove(b'.')
    .remove(b'~');
const USER: &AsciiSet = &QUERY
    .remove(b'$')
    .remove(b'&')
    .remove(b'+')
    .remove(b',')
    .remove(b';')
    .remove(b'=');
const FRAGMENT: &AsciiSet = &USER
    .remove(b'/')
    .remove(b':')
    .remove(b'?')
    .remove(b'@')
    .remove(b'!')
    .remove(b'(')
    .remove(b')')
    .remove(b'*');
const HOST: &AsciiSet = &USER
    .remove(b':')
    .remove(b'[')
    .remove(b']')
    .remove(b'!')
    .remove(b'\'')
    .remove(b'(')
    .remove(b')')
    .remove(b'*')
    .remove(b'<')
    .remove(b'>')
    .remove(b'"');

pub(crate) fn userinfo(user: &str, password: Option<&str>) -> String {
    let mut result = utf8_percent_encode(user, USER).to_string();
    if let Some(pass) = password {
        result.push(':');
        result.extend(utf8_percent_encode(pass, USER));
    }
    result
}

pub(crate) fn share(
    scheme: &str,
    user: Option<String>,
    server: &str,
    port: Option<&str>,
    query: &Query<'_>,
    name: &str,
) -> String {
    let mut url = format!("{scheme}://");
    if let Some(user) = user {
        url.push_str(&user);
        url.push('@');
    }
    let ipv6 = server.contains(':');
    if ipv6 {
        url.push('[');
    }
    url.extend(utf8_percent_encode(server, HOST));
    if ipv6 {
        url.push(']');
    }
    if let Some(port) = port {
        url.push(':');
        url.extend(utf8_percent_encode(port, HOST));
    }
    query.append_to(&mut url);
    if !name.is_empty() {
        url.push('#');
        url.extend(utf8_percent_encode(name, FRAGMENT));
    }
    url
}

fn valid_escapes(text: &str) -> bool {
    text.split('%')
        .skip(1)
        .all(|part| part.len() >= 2 && part.as_bytes()[..2].iter().all(u8::is_ascii_hexdigit))
}

fn unescape(text: &str) -> Option<Cow<'_, str>> {
    if !valid_escapes(text) {
        return None;
    }
    percent_decode_str(text).decode_utf8().ok()
}

fn query_field(text: &str) -> Option<Cow<'_, str>> {
    if text.contains('+') {
        Some(Cow::Owned(unescape(&text.replace('+', " "))?.into_owned()))
    } else {
        unescape(text)
    }
}

fn append_query_field(out: &mut String, text: &str) {
    for part in utf8_percent_encode(text, QUERY) {
        out.push_str(if part == "%20" { "+" } else { part });
    }
}

#[derive(Default)]
pub(crate) struct Query<'a>(BTreeMap<Cow<'a, str>, Vec<Cow<'a, str>>>);

impl<'a> Query<'a> {
    // net/url 的 Query 跳过单个坏参数；SSR 使用 ParseQuery，整行失败。
    pub fn parse(raw: &'a str, strict: bool) -> Option<Self> {
        let mut result = Self::default();
        for (index, pair) in raw.split('&').filter(|p| !p.is_empty()).enumerate() {
            if index >= 16_384 {
                return None;
            }
            let (key, value) = pair.split_once('=').unwrap_or((pair, ""));
            if !pair.contains(';')
                && let (Some(key), Some(value)) = (query_field(key), query_field(value))
            {
                result.0.entry(key).or_default().push(value);
            } else if strict {
                return None;
            }
        }
        Some(result)
    }

    pub fn all(&self, key: &str) -> &[Cow<'a, str>] {
        self.0.get(key).map_or(&[], Vec::as_slice)
    }

    pub fn get(&self, key: &str) -> &str {
        self.all(key).first().map_or("", Cow::as_ref)
    }

    pub fn or<'b>(&'b self, key: &str, default: &'b str) -> &'b str {
        fallback(self.get(key), default)
    }

    pub fn set(&mut self, key: &'static str, value: impl Into<Cow<'a, str>>) {
        self.0.insert(Cow::Borrowed(key), vec![value.into()]);
    }

    pub fn optional(&mut self, key: &'static str, value: impl Into<Cow<'a, str>>) {
        let value = value.into();
        if !value.is_empty() {
            self.set(key, value);
        }
    }

    fn append_to(&self, out: &mut String) {
        let mut separator = '?';
        for (key, values) in &self.0 {
            for value in values {
                out.push(separator);
                separator = '&';
                append_query_field(out, key);
                out.push('=');
                append_query_field(out, value);
            }
        }
    }
}

// v2rayN 把 ed 放在 WebSocket 路径里，而非链接自身的查询串。
pub(crate) fn early_data_path(
    path: &str,
    set: Option<&str>,
) -> Option<(String, Option<i64>, String)> {
    let (path, fragment) = path
        .split_once('#')
        .map_or((path, ""), |(p, _)| (p, &path[p.len()..]));
    let (path, raw) = path.split_once('?').unwrap_or((path, ""));
    if !valid_escapes(path) || !valid_escapes(fragment) {
        return None;
    }
    let mut query = Query::parse(raw, false)?;
    let early = query.get("ed").parse().ok();
    let header = query.get("eh").to_owned();
    let mut result = path.to_owned();
    if let Some(value) = set {
        query.set("ed", value);
    } else if early.is_some() {
        query.0.remove("ed");
    } else {
        if !raw.is_empty() {
            result.push('?');
            result.push_str(raw);
        }
        result.push_str(fragment);
        return Some((result, None, header));
    }
    query.append_to(&mut result);
    result.push_str(fragment);
    Some((result, early, header))
}

// 保留显式默认端口、IPv6 区域标识和主机原文；浏览器 URL 规范化会丢失这些信息。
pub(crate) struct Link<'a> {
    pub user: Cow<'a, str>,
    pub password: Option<Cow<'a, str>>,
    pub server: Cow<'a, str>,
    pub port: &'a str,
    pub ports: &'a str,
    pub path: &'a str,
    pub name: Cow<'a, str>,
    pub query: Query<'a>,
}

impl<'a> Link<'a> {
    pub fn parse(body: &'a str, hopping: bool) -> Option<Self> {
        let (body, fragment) = body.split_once('#').unwrap_or((body, ""));
        if body.bytes().any(|b| b.is_ascii_control()) {
            return None;
        }
        let (body, raw) = body.split_once('?').unwrap_or((body, ""));
        let (authority, path) = body.split_at(body.find('/').unwrap_or(body.len()));
        let (auth, remote) = authority.rsplit_once('@').unwrap_or(("", authority));
        if !valid_escapes(path)
            || !auth
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"-._:~!$&'()*+,;=%@".contains(&c))
        {
            return None;
        }
        let (user, password) = match auth.split_once(':') {
            Some((user, password)) => (user, Some(unescape(password)?)),
            None => (auth, None),
        };
        let (host, port) = if let Some(host) = remote.strip_prefix('[') {
            let (host, rest) = host.rsplit_once(']')?;
            (
                host,
                if rest.is_empty() {
                    ""
                } else {
                    rest.strip_prefix(':')?
                },
            )
        } else {
            remote.rsplit_once(':').unwrap_or((remote, ""))
        };
        let (port, ports) = if hopping
            && !remote.contains(']')
            && let Some(i) = port.find([',', '-'])
            && i > 0
        {
            (&port[..i], port)
        } else {
            (port, "")
        };
        if !port.bytes().all(|b| b.is_ascii_digit())
            || !host.bytes().all(|c| {
                !c.is_ascii()
                    || c.is_ascii_alphanumeric()
                    || b"-._:~!$&'()*+,;=%[]<>\"".contains(&c)
            })
        {
            return None;
        }
        if host.split('%').skip(1).any(|part| {
            part.as_bytes().first().is_some_and(|c| *c < b'8') && !part.starts_with("25")
        }) {
            return None;
        }
        Some(Self {
            user: unescape(user)?,
            password,
            server: unescape(host)?,
            port,
            ports,
            path,
            name: unescape(fragment)?,
            query: Query::parse(raw, false)?,
        })
    }

    pub fn realm_id(&self) -> Cow<'_, str> {
        percent_decode_str(self.path.strip_prefix('/').unwrap_or(self.path)).decode_utf8_lossy()
    }
}
