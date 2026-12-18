//! 托管规则集的名称约定和内存编译器。任何坏行都使整份候选失效，不沿用 provider 跳过坏行的策略。

#![forbid(unsafe_code)]

mod mrs;
mod yaml;

use std::fmt::{self, Write};
use std::sync::LazyLock;

use mahoro_rules::cidr::IpPrefix;
use mahoro_rules::mrs::RuleBehavior;
use mahoro_rules::rule::parser::{parse_rule_payload, parse_rule_with_subrules};
use mahoro_rules::trie::valid_and_split_domain;
use regex::{Regex, bytes::Regex as BytesRegex};

pub const INPUT_LIMIT: usize = 8 << 20;
pub const OUTPUT_LIMIT: usize = 16 << 20;
pub const LINE_LIMIT: usize = 300_000;
const MAX_LINE_BYTES: usize = 2048;
const MANAGED_PREFIX: &str = "__arkclash_ruleset_";
const UTF8_BOM: &[u8] = b"\xef\xbb\xbf";

// Go RE2 的 \s 只含这五个 ASCII 字符，但 (?i) 仍然使用 Unicode 简单大小写折叠。
static NON_PORTABLE_CHILD: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)\([\t\n\f\r ]*(RULE-SET|SUB-RULE|UID|PROCESS-[A-Z-]+)[\t\n\f\r ]*,").unwrap()
});
static YAML_HEADER: LazyLock<BytesRegex> =
    LazyLock::new(|| BytesRegex::new(r"(?m-u)^[\t ]*(payload|rules)[\t ]*:").unwrap());
static DOMAIN: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^[\pL\pM\pN_.+*\-]+$").unwrap());

pub fn valid_id(id: &str) -> bool {
    (1..=80).contains(&id.len())
        && !id.starts_with('-')
        && id
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

pub fn managed_name(id: &str) -> String {
    let mut name = String::with_capacity(MANAGED_PREFIX.len() + id.len());
    name.push_str(MANAGED_PREFIX);
    name.push_str(id);
    name
}

pub fn is_managed_name(name: &str) -> bool {
    name.starts_with(MANAGED_PREFIX)
}

pub fn has_non_portable_child(line: &str) -> bool {
    NON_PORTABLE_CHILD.is_match(line)
}

/// 只嗅探格式；MRS 魔数必须在第一个字节，文本才允许 BOM 和前导空白。
pub fn detect_format(data: &[u8]) -> &'static str {
    if data.starts_with(b"\x28\xb5\x2f\xfd") {
        return "mrs";
    }
    let data = data.strip_prefix(UTF8_BOM).unwrap_or(data);
    // 首个非法 UTF-8 字节会阻断 TrimSpace，但后面的行仍可匹配 YAML 表头。
    let prefix = data.utf8_chunks().next().map_or("", |chunk| chunk.valid());
    let trimmed = &data[prefix.len() - prefix.trim_start().len()..];
    if trimmed.starts_with(b"{") || YAML_HEADER.is_match(trimmed) {
        "yaml"
    } else {
        "text"
    }
}

/// 解析器的原始错误可能包含订阅正文，不得放进控制面错误信封。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ContentError;

impl fmt::Display for ContentError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("rule_set_content")
    }
}

impl std::error::Error for ContentError {}

/// 仅核对 MRS 结构和资源上限；运行中的 provider 可直接用原始二进制，不必展开文本。
pub fn validate_mrs(data: &[u8], behavior: RuleBehavior) -> bool {
    mrs::read(data, behavior, None).is_ok()
}

/// 返回可直接保存的 Text 内容和实际行数。MRS 去重、合并后的行数不一定等于头中声明的条数。
pub fn compile(
    data: &[u8],
    behavior: &str,
    format: &str,
) -> Result<(Vec<u8>, usize), ContentError> {
    if data.is_empty() || data.len() > INPUT_LIMIT {
        return Err(ContentError);
    }
    let kind = RuleBehavior::parse(behavior).map_err(|_| ContentError)?;
    let mut output = Compiled::default();
    if format == "mrs" {
        mrs::read(data, kind, Some(&mut output))?;
    } else {
        let text = std::str::from_utf8(data.strip_prefix(UTF8_BOM).unwrap_or(data))
            .map_err(|_| ContentError)?;
        if text.contains('\0') {
            return Err(ContentError);
        }
        match format {
            "yaml" => yaml::lines(text, |line| output.push(kind, line.trim()))?,
            "text" => {
                for line in text.split('\n').map(str::trim).filter(|s| !ignored(s)) {
                    output.push(kind, line)?;
                }
            }
            _ => return Err(ContentError),
        }
    }
    if output.count == 0 {
        return Err(ContentError);
    }
    Ok((output.text.into_bytes(), output.count))
}

fn ignored(line: &str) -> bool {
    line.is_empty() || line.starts_with('#') || line.starts_with("//")
}

#[derive(Default)]
struct Compiled {
    text: String,
    count: usize,
}

impl Compiled {
    fn push(&mut self, kind: RuleBehavior, line: &str) -> Result<(), ContentError> {
        if self.count == LINE_LIMIT
            || line.len() > MAX_LINE_BYTES
            || line.contains(['\0', '\r', '\n'])
            || ignored(line)
        {
            return Err(ContentError);
        }
        match kind {
            RuleBehavior::Domain => {
                if !DOMAIN.is_match(line) || valid_and_split_domain(line).is_err() {
                    return Err(ContentError);
                }
            }
            RuleBehavior::IpCidr => {
                return self.push_prefix(line.parse().map_err(|_| ContentError)?);
            }
            RuleBehavior::Classical => validate_classical(line)?,
        }
        if self.text.len() + line.len() + 1 > OUTPUT_LIMIT {
            return Err(ContentError);
        }
        self.text.push_str(line);
        self.text.push('\n');
        self.count += 1;
        Ok(())
    }

    fn push_prefix(&mut self, prefix: IpPrefix) -> Result<(), ContentError> {
        if self.count == LINE_LIMIT {
            return Err(ContentError);
        }
        let network = prefix.to_range().from_addr();
        writeln!(self.text, "{network}/{}", prefix.bits()).map_err(|_| ContentError)?;
        if self.text.len() > OUTPUT_LIMIT {
            return Err(ContentError);
        }
        self.count += 1;
        Ok(())
    }
}

fn validate_classical(line: &str) -> Result<(), ContentError> {
    let (kind, payload, target, params) = parse_rule_payload(line, false);
    if matches!(kind.as_str(), "MATCH" | "RULE-SET" | "SUB-RULE" | "UID")
        || kind.starts_with("PROCESS-")
        || has_non_portable_child(line)
    {
        return Err(ContentError);
    }
    // Mahoro 的逻辑规则递归构造子规则。进入解析器之前先给嵌套括号设上限，避免耗尽原生线程栈。
    if matches!(kind.as_str(), "AND" | "OR" | "NOT") {
        let mut depth = 0usize;
        for byte in payload.bytes() {
            match byte {
                b'(' if depth == 64 => return Err(ContentError),
                b'(' => depth += 1,
                b')' => depth = depth.checked_sub(1).ok_or(ContentError)?,
                _ => {}
            }
        }
    }
    parse_rule_with_subrules(&kind, &payload, &target, &params, None).map_err(|_| ContentError)?;
    Ok(())
}
