//! 自定义代理和订阅共用的分享链接编解码器。输入与结果均可能包含凭据，不记录解析错误。

#![forbid(unsafe_code)]

mod decode;
mod encode;
mod subscription;
mod uri;
mod v2ray;

pub use encode::encode;
pub use subscription::{looks_like_share_links, subscription_profile};

use std::borrow::Cow;
use std::collections::HashMap;

use base64::{
    Engine, alphabet,
    engine::{DecodePaddingMode, GeneralPurpose, GeneralPurposeConfig},
};
use serde_json::Value;

// 与 subfetch.Limit 和 config.LocalProxyLimit 对齐，另限制多端口展开和极短链接产生的对象数。
const MAX_DATA: usize = 64 << 20;
const MAX_LINK: usize = 8 << 20;
const MAX_NODES: usize = 32_768;

const fn engine(alphabet: &alphabet::Alphabet, padded: bool) -> GeneralPurpose {
    GeneralPurpose::new(
        alphabet,
        GeneralPurposeConfig::new()
            .with_decode_allow_trailing_bits(true)
            .with_decode_padding_mode(if padded {
                DecodePaddingMode::RequireCanonical
            } else {
                DecodePaddingMode::RequireNone
            }),
    )
}

const STD: GeneralPurpose = engine(&alphabet::STANDARD, true);
const RAW: GeneralPurpose = engine(&alphabet::STANDARD, false);
const URL_RAW: GeneralPurpose = engine(&alphabet::URL_SAFE, false);
const URL_PADDED: GeneralPurpose = engine(&alphabet::URL_SAFE, true);

fn unwrapped(input: &str) -> Cow<'_, str> {
    if input.contains(['\r', '\n']) {
        Cow::Owned(input.replace(['\r', '\n'], ""))
    } else {
        Cow::Borrowed(input)
    }
}

fn base64_text(encoded: &str, url_safe: bool) -> Option<String> {
    let text = unwrapped(encoded);
    let decoder = match (url_safe && text.contains(['-', '_']), text.ends_with('=')) {
        (true, true) => URL_PADDED,
        (true, false) => URL_RAW,
        (false, true) => STD,
        (false, false) => RAW,
    };
    String::from_utf8(decoder.decode(text.as_bytes()).ok()?).ok()
}

fn optional(node: &mut Value, key: &str, value: &str) {
    if !value.is_empty() {
        node[key] = value.into();
    }
}

fn fallback<'a>(value: &'a str, default: &'a str) -> &'a str {
    if value.is_empty() { default } else { value }
}

fn go_bool(value: &str) -> Option<bool> {
    match value {
        "1" | "t" | "T" | "true" | "TRUE" | "True" => Some(true),
        "0" | "f" | "F" | "false" | "FALSE" | "False" => Some(false),
        _ => None,
    }
}

fn alpn(node: &mut Value, value: &str) -> Option<()> {
    if !value.is_empty() {
        // TLS 的 ProtocolNameList 长度只有两个字节。先限长，避免一串逗号放大为数百万个 Value。
        if value.len() >= u16::MAX as usize {
            return None;
        }
        node["alpn"] = Value::Array(value.split(',').map(Value::from).collect());
    }
    Some(())
}

#[derive(Default)]
struct Decoder {
    names: HashMap<String, usize>,
    nodes: Vec<Value>,
    expanded: usize,
}

impl Decoder {
    // 原始解码只给同名链接加序号。配置导入还要处理保留名、截断和序号自身的冲突。
    fn name(&mut self, base: &str) -> String {
        if let Some(index) = self.names.get_mut(base) {
            *index += 1;
            format!("{base}-{index:02}")
        } else {
            self.names.insert(base.to_owned(), 0);
            base.to_owned()
        }
    }
}

/// 解析明文或标准 Base64 的单条链接或列表。跳过无法解析的行，整批超限则不返回部分结果。
pub fn decode(input: &str) -> Vec<Value> {
    if input.len() > MAX_DATA {
        return Vec::new();
    }
    let decoded = if input.contains("://") {
        None
    } else {
        base64_text(input, false)
    };
    let input = decoded.as_deref().unwrap_or(input);
    let mut decoder = Decoder {
        expanded: input.len(),
        ..Default::default()
    };
    for line in input.split('\n') {
        let line = line.trim_end_matches([' ', '\r']);
        if line.len() > MAX_LINK {
            return Vec::new();
        }
        let Some((scheme, body)) = line.split_once("://") else {
            continue;
        };
        if scheme.len() > "hysteria2+realm".len() {
            continue;
        }
        let scheme = scheme.to_ascii_lowercase();
        if let Some(node) = decoder.parse(&scheme, body) {
            if let Some(protocols) = node["alpn"].as_array() {
                decoder.expanded += std::mem::size_of_val(protocols.as_slice());
            }
            decoder.nodes.push(node);
        }
        if decoder.nodes.len() > MAX_NODES || decoder.expanded > MAX_DATA {
            return Vec::new();
        }
    }
    decoder.nodes
}
