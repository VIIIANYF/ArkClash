use std::io::Read;
use std::net::{IpAddr, Ipv6Addr};

use mahoro_rules::cidr::IpRange;
use mahoro_rules::mrs::{MRS_MAGIC, RuleBehavior};

use crate::{Compiled, ContentError, INPUT_LIMIT, LINE_LIMIT, MAX_LINE_BYTES, OUTPUT_LIMIT};

pub(super) fn read(
    data: &[u8],
    kind: RuleBehavior,
    output: Option<&mut Compiled>,
) -> Result<(), ContentError> {
    if data.len() > INPUT_LIMIT || kind == RuleBehavior::Classical {
        return Err(ContentError);
    }
    let plain = decompress(data)?;
    let mut rest = plain
        .strip_prefix(&MRS_MAGIC)
        .and_then(|b| b.strip_prefix(&[kind.wire_byte()]))
        .ok_or(ContentError)?;
    let count = length(&mut rest)?;
    if count == 0 || count > LINE_LIMIT {
        return Err(ContentError);
    }
    let extra = length(&mut rest)?;
    rest = rest
        .get(extra..)
        .and_then(|b| b.strip_prefix(&[1]))
        .ok_or(ContentError)?;
    if kind == RuleBehavior::IpCidr {
        let ranges = array(&mut rest, 32)?;
        if !rest.is_empty() {
            return Err(ContentError);
        }
        return ip_ranges(ranges, output);
    }
    let leaves = array(&mut rest, 8)?;
    let bitmap = array(&mut rest, 8)?;
    let labels = array(&mut rest, 1)?;
    let nodes = labels.len() + 1;
    if !rest.is_empty()
        || leaves.len() != nodes.div_ceil(64) * 8
        || bitmap.len() != (nodes + labels.len()).div_ceil(64) * 8
    {
        return Err(ContentError);
    }
    let levels = check_tree(bitmap, labels)?;
    if let Some(output) = output {
        domains(levels, bitmap, labels, leaves, output)?;
    }
    Ok(())
}

fn decompress(data: &[u8]) -> Result<Vec<u8>, ContentError> {
    // 窗口和解压后总长分别限制。读到帧尾才会校验校验和，也不能漏掉拼接的下一帧。
    let mut decoder = zstd::Decoder::with_window_limit(data, 32 << 20);
    let mut plain = Vec::new();
    decoder
        .by_ref()
        .take(OUTPUT_LIMIT as u64)
        .read_to_end(&mut plain)
        .map_err(|_| ContentError)?;
    if decoder.read(&mut [0]).map_err(|_| ContentError)? != 0 {
        return Err(ContentError);
    }
    Ok(plain)
}

fn length(rest: &mut &[u8]) -> Result<usize, ContentError> {
    let (field, tail) = rest.split_first_chunk::<8>().ok_or(ContentError)?;
    *rest = tail;
    usize::try_from(u64::from_be_bytes(*field)).map_err(|_| ContentError)
}

fn array<'a>(rest: &mut &'a [u8], size: usize) -> Result<&'a [u8], ContentError> {
    let n = length(rest)?;
    if n == 0 || n > rest.len() / size {
        return Err(ContentError);
    }
    let (field, tail) = rest.split_at(n * size);
    *rest = tail;
    Ok(field)
}

fn ip_ranges(ranges: &[u8], mut output: Option<&mut Compiled>) -> Result<(), ContentError> {
    // MRS 把 IPv4 存成映射地址；还原地址族之后才可比较范围。
    let address = |bytes: &[u8]| {
        IpAddr::V6(Ipv6Addr::from(<[u8; 16]>::try_from(bytes).unwrap())).to_canonical()
    };
    for pair in ranges.as_chunks::<32>().0 {
        let range = match (address(&pair[..16]), address(&pair[16..])) {
            (IpAddr::V4(a), IpAddr::V4(b)) if a <= b => IpRange::V4(a.into(), b.into()),
            (IpAddr::V6(a), IpAddr::V6(b)) if a <= b => IpRange::V6(a.into(), b.into()),
            _ => return Err(ContentError),
        };
        if let Some(out) = output.as_deref_mut() {
            for prefix in range.prefixes() {
                out.push_prefix(prefix)?;
            }
        }
    }
    Ok(())
}

fn bit(words: &[u8], index: usize) -> bool {
    // 每个大端 u64 内从最低位开始编号。
    words[(index / 8) ^ 7] & (1 << (index % 8)) != 0
}

#[derive(Clone, Copy, Default)]
struct Cursor {
    bit: usize,
    edge: usize,
}

impl Cursor {
    // LOUDS 按层存储：每个 0 引入一条子边，1 结束当前节点。边序号加一就是子节点序号。
    fn child(&mut self, bitmap: &[u8], labels: &[u8]) -> Result<Option<u8>, ContentError> {
        let end = bit(bitmap, self.bit);
        self.bit += 1;
        if end {
            return Ok(None);
        }
        let label = *labels.get(self.edge).ok_or(ContentError)?;
        self.edge += 1;
        Ok(Some(label))
    }
}

fn check_tree(bitmap: &[u8], labels: &[u8]) -> Result<Vec<Cursor>, ContentError> {
    let mut levels = Vec::new();
    let mut cursor = Cursor::default();
    let mut width = 1;
    while width != 0 {
        if levels.len() > MAX_LINE_BYTES {
            return Err(ContentError);
        }
        levels.push(cursor);
        let start = cursor.edge;
        for _ in 0..width {
            while cursor.child(bitmap, labels)?.is_some() {}
        }
        width = cursor.edge - start;
    }
    if cursor.edge != labels.len() {
        return Err(ContentError);
    }
    Ok(levels)
}

fn domains(
    mut levels: Vec<Cursor>,
    bitmap: &[u8],
    labels: &[u8],
    leaves: &[u8],
    output: &mut Compiled,
) -> Result<(), ContentError> {
    // Mahoro 的 dump_text 递归收集所有叶子后才写入。这里按层维护游标，深度优先展开，
    // 让 2048 层单支树不占用递归栈，并在共享后缀被重复展开时及时截断。
    let mut path = Vec::with_capacity(levels.len());
    let mut keys = Vec::new();
    let mut expanded = 0;
    loop {
        let cursor = &mut levels[path.len()];
        if let Some(label) = cursor.child(bitmap, labels)? {
            path.push(label);
            if bit(leaves, cursor.edge) {
                let raw = path.strip_suffix(b"+").unwrap_or(&path);
                let name = std::str::from_utf8(raw).map_err(|_| ContentError)?;
                // 一个 +. 规则最多对应两个终点。不能按文件头计数预分配或信任它作为上界。
                expanded += name.len() + 1;
                if expanded > 2 * OUTPUT_LIMIT || keys.len() == 2 * LINE_LIMIT {
                    return Err(ContentError);
                }
                let mut key = String::with_capacity(name.len());
                key.extend(name.chars().rev());
                keys.push(key);
            }
        } else if path.pop().is_none() {
            break;
        }
    }
    fn base(key: &str) -> &str {
        key.strip_prefix('.').unwrap_or(key)
    }
    keys.sort_unstable_by(|a, b| base(a).cmp(base(b)));
    keys.dedup_by(|current, previous| {
        if base(current) != base(previous) {
            return false;
        }
        *previous = format!("+.{}", base(previous));
        true
    });
    keys.sort_unstable();
    for key in keys {
        output.push(RuleBehavior::Domain, &key)?;
    }
    Ok(())
}
