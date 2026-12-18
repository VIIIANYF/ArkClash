use std::borrow::Cow;

use fancy_regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::Value;

pub const LOCAL_PROXY_LIMIT: usize = 8 << 20;
pub const LOCAL_PROXY_COUNT: usize = 5000;
pub const FILTER_LIMIT: usize = 8 << 10;
const INPUT: &str = "local_proxy_input";

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProxyFilterRequest {
    pub expression: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProxyFilterResult {
    pub invalid_part: usize,
}

pub fn valid_expression(s: &str) -> bool {
    s.len() <= 4096 && !s.trim().is_empty() && !s.contains(['\0', '\r', '\n'])
}

fn quantifier(s: &str) -> bool {
    let tail = s.trim_start_matches(|c: char| c.is_ascii_digit());
    tail.len() != s.len()
        && (tail.starts_with('}')
            || tail.strip_prefix(',').is_some_and(|max| {
                max.trim_start_matches(|c: char| c.is_ascii_digit())
                    .starts_with('}')
            }))
}

// regexp2 把不构成量词的左花括号当成普通字符。转义和字符类保留原语义。
fn pattern(part: &str) -> Cow<'_, str> {
    if !part.contains('{') {
        return Cow::Borrowed(part);
    }
    let mut result = String::new();
    let mut start = 0;
    let mut class = None;
    let mut chars = part.char_indices().peekable();
    while let Some((i, c)) = chars.next() {
        if c == '\\' {
            if let Some((_, 'p' | 'P' | 'x' | 'u' | 'k')) = chars.next() {
                chars.next_if(|(_, c)| *c == '{');
            }
        } else if let Some(first) = class {
            if c == ']' && i > first {
                class = None;
            }
        } else if c == '[' {
            class = Some(i + 1 + usize::from(part[i + 1..].starts_with('^')));
        } else if c == '{' && !quantifier(&part[i + 1..]) {
            result.push_str(&part[start..i]);
            result.push('\\');
            start = i;
        }
    }
    if result.is_empty() {
        return Cow::Borrowed(part);
    }
    result.push_str(&part[start..]);
    Cow::Owned(result)
}

pub fn invalid_part(expression: &str) -> usize {
    expression
        .split('`')
        .position(|s| Regex::new(&pattern(s)).is_err())
        .map_or(0, |i| i + 1)
}

impl ProxyFilterRequest {
    pub fn validate(&self) -> Result<ProxyFilterResult, &'static str> {
        if !valid_expression(&self.expression) {
            return Err("profile_settings_invalid");
        }
        Ok(ProxyFilterResult {
            invalid_part: invalid_part(&self.expression),
        })
    }
}

#[derive(Default, Deserialize)]
#[serde(default)]
pub struct LocalProxyBody {
    definitions: Vec<Value>,
    lines: Vec<String>,
}

impl LocalProxyBody {
    pub fn parse(bytes: &[u8]) -> Result<Self, &'static str> {
        if bytes.len() > LOCAL_PROXY_LIMIT {
            return Err(INPUT);
        }
        let body: Self = serde_json::from_slice(bytes).map_err(|_| INPUT)?;
        if body.definitions.len() > LOCAL_PROXY_COUNT
            || body.lines.len() > LOCAL_PROXY_COUNT
            || body
                .definitions
                .iter()
                .any(|d| !d.is_object() && !d.is_null())
        {
            return Err(INPUT);
        }
        Ok(body)
    }

    pub fn validate(&self) -> Vec<&'static str> {
        self.definitions
            .iter()
            .map(|d| {
                if accepts(d) {
                    ""
                } else {
                    "local_proxy_rejected"
                }
            })
            .collect()
    }

    pub fn encode(&self) -> Vec<String> {
        ark_proxylink::encode(&self.definitions)
    }

    pub fn decode(&self) -> Result<Vec<Vec<Value>>, &'static str> {
        let mut remaining = LOCAL_PROXY_COUNT;
        self.lines
            .iter()
            .map(|line| {
                let nodes = ark_proxylink::decode(line);
                remaining = remaining.checked_sub(nodes.len()).ok_or(INPUT)?;
                Ok(nodes)
            })
            .collect()
    }
}

fn accepts(definition: &Value) -> bool {
    // 每项独立检查，避免同名节点互相影响。原生组网协议只验证参数，不分配持久目录。
    #[derive(Serialize)]
    struct Profile<'a> {
        proxies: [&'a Value; 1],
    }
    let Ok(bytes) = serde_json::to_vec(&Profile {
        proxies: [definition],
    }) else {
        return false;
    };
    let Ok(candidate) = mahoro_core::config::parse_and_validate(&bytes) else {
        return false;
    };
    if matches!(
        definition["type"].as_str(),
        Some("tailscale" | "zerotier" | "easytier")
    ) {
        return true;
    }
    candidate
        .raw
        .proxies
        .first()
        .is_some_and(|proxy| mahoro_outbound::outbound::parse_proxy(proxy).is_ok())
}
