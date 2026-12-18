use std::collections::{HashMap, HashSet};
use std::fmt;

use serde::Serialize;
use serde_json::Value;

use crate::{MAX_DATA, decode};

/// 只探测前缀。候选 Base64 和未知 scheme 还要经过实际解码，不能先覆盖原配置。
pub fn looks_like_share_links(head: &[u8]) -> bool {
    let raw = head.strip_prefix(b"\xef\xbb\xbf").unwrap_or(head);
    let Some(start) = raw
        .iter()
        .position(|b| !matches!(b, b' ' | b'\t' | b'\r' | b'\n'))
    else {
        return false;
    };
    let text = &raw[start..];
    if text[0].is_ascii_alphabetic() {
        let scheme_len = text
            .iter()
            .take_while(|&&c| c.is_ascii_alphanumeric() || matches!(c, b'+' | b'.' | b'-'))
            .count();
        if text[scheme_len..].starts_with(b"://") {
            return true;
        }
    }
    text.iter().all(|&c| {
        c.is_ascii_alphanumeric()
            || matches!(
                c,
                b'+' | b'/' | b'=' | b'-' | b'_' | b'\r' | b'\n' | b' ' | b'\t'
            )
    })
}

#[derive(Serialize)]
struct Profile<'a> {
    proxies: &'a [Value],
    #[serde(rename = "proxy-groups")]
    groups: [Group<'a>; 1],
    rules: [&'static str; 1],
}

#[derive(Serialize)]
struct Group<'a> {
    name: &'static str,
    r#type: &'static str,
    proxies: Vec<&'a str>,
}

struct Output(Vec<u8>);

impl fmt::Write for Output {
    fn write_str(&mut self, s: &str) -> fmt::Result {
        if s.len() > MAX_DATA - self.0.len() {
            return Err(fmt::Error);
        }
        self.0.extend_from_slice(s.as_bytes());
        Ok(())
    }
}

/// 生成单个 PROXY 选择组的 Clash YAML；没有可用节点或超限时由调用方透传原文。
pub fn subscription_profile(data: &[u8]) -> Option<Vec<u8>> {
    if data.len() > MAX_DATA || !looks_like_share_links(data) {
        return None;
    }
    let mut nodes = decode(std::str::from_utf8(data).ok()?);
    if nodes.is_empty() {
        return None;
    }
    assign_names(&mut nodes);
    let profile = Profile {
        proxies: &nodes,
        groups: [Group {
            name: "PROXY",
            r#type: "select",
            proxies: nodes
                .iter()
                .map(|node| node["name"].as_str().unwrap_or_default())
                .collect(),
        }],
        rules: ["MATCH,PROXY"],
    };
    let mut out = Output(Vec::new());
    let options = serde_saphyr::ser_options! { prefer_block_scalars: false };
    serde_saphyr::to_fmt_writer_with_options(&mut out, &profile, options).ok()?;
    Some(out.0)
}

fn imported_name(node: &Value) -> String {
    let mut name = node["name"].as_str().unwrap_or_default().trim();
    if name.is_empty()
        || name
            .strip_prefix('-')
            .is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
    {
        name = node["server"]
            .as_str()
            .filter(|server| !server.is_empty())
            .or_else(|| node["type"].as_str())
            .unwrap_or_default();
    }
    name.chars()
        .take(255)
        .map(|c| match c {
            ',' | '\0' | '\r' | '\n' => '-',
            _ => c,
        })
        .collect()
}

fn assign_names(nodes: &mut [Value]) {
    let mut taken = HashSet::with_capacity(nodes.len() + 8);
    taken.extend(
        [
            "DIRECT",
            "REJECT",
            "REJECT-DROP",
            "COMPATIBLE",
            "PASS",
            "PASS-RULE",
            "GLOBAL",
            "PROXY",
        ]
        .map(str::to_owned),
    );
    // 很多无名节点可回落到同一主机。按截断后的前缀缓存序号，避免每次从 01 开始扫描。
    let mut next = HashMap::<String, usize>::new();
    for node in nodes {
        let mut name = imported_name(node);
        if taken.contains(&name) {
            let prefix: String = name.chars().take(252).collect();
            let index = next.entry(prefix).or_insert(1);
            loop {
                let ending = format!("-{index:02}");
                *index += 1;
                let mut candidate: String = name.chars().take(255 - ending.len()).collect();
                candidate.push_str(&ending);
                if !taken.contains(&candidate) {
                    name = candidate;
                    break;
                }
            }
        }
        taken.insert(name.clone());
        node["name"] = name.into();
    }
}
