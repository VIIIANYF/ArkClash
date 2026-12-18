use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Cursor, Read, Seek, SeekFrom, Write};
use std::os::unix::fs::{FileExt, OpenOptionsExt};
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

use crate::error::{StoreError, StoreResult};
use crate::store::{
    MAX_FILE, REQUIRED_FILES, SETTING_FILES, create_dir_all_0700, json_assign, read_object,
    valid_id,
};

pub const MAX_ARCHIVE: u64 = 256 << 20;
pub const MAX_TOTAL: u64 = 1 << 30;
pub const MAX_ENTRIES: usize = 10_000;
pub const MANIFEST: &str = "manifest.json";

#[derive(Debug, Serialize, Deserialize)]
struct ArchiveEntry {
    path: String,
    bytes: i64,
    sha256: String,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ArchiveIndex {
    product: String,
    format_version: i32,
    schema_version: i32,
    revision: String,
    files: Vec<ArchiveEntry>,
}

pub fn legal_path(name: &str) -> bool {
    if name.is_empty()
        || name.starts_with('/')
        || name.ends_with('/')
        || name.contains(['\\', ':', '\0'])
    {
        return false;
    }
    for part in name.split('/') {
        if part.is_empty() || part.starts_with('.') || part.len() > 255 {
            return false;
        }
    }
    true
}

pub fn portable_path(name: &str) -> bool {
    if name == "profile-views.json"
        || REQUIRED_FILES.contains(&name)
        || SETTING_FILES.contains(&name)
    {
        return true;
    }
    if let Some(rest) = name.strip_prefix("rule-sets/") {
        if let Some(stem) = rest.strip_suffix(".source") {
            return legal_path(stem) && !stem.contains('/');
        }
        return false;
    }
    for suffix in [".yaml", ".selected.json", ".state.json"] {
        if let Some(id) = name.strip_suffix(suffix) {
            return valid_id(id);
        }
    }
    false
}

/// 按字典序遍历目录下所有普通文件，返回相对 POSIX 路径，语义与 Go `filepath.WalkDir` 一致。
pub fn scan_files(root: &Path) -> StoreResult<Vec<String>> {
    let mut names = Vec::new();
    walk_sorted(root, root, &mut names)?;
    Ok(names)
}

fn walk_sorted(root: &Path, dir: &Path, names: &mut Vec<String>) -> StoreResult<()> {
    let mut entries: Vec<(String, std::path::PathBuf)> = fs::read_dir(dir)
        .map_err(|e| StoreError::os("open", e))?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| StoreError::os("read", e))?
        .into_iter()
        .map(|entry| {
            let name = entry.file_name().to_string_lossy().into_owned();
            (name, entry.path())
        })
        .collect();
    entries.sort_by(|a, b| a.0.cmp(&b.0));

    for (_, path) in entries {
        let meta = fs::symlink_metadata(&path).map_err(|e| StoreError::os("lstat", e))?;
        if meta.is_dir() {
            walk_sorted(root, &path, names)?;
            continue;
        }
        let rel = path
            .strip_prefix(root)
            .ok()
            .and_then(|p| p.to_str())
            .ok_or(StoreError::Invalid)?;
        if !legal_path(rel) || !meta.file_type().is_file() {
            return Err(StoreError::Invalid);
        }
        names.push(rel.to_string());
        if names.len() + 1 >= MAX_ENTRIES {
            return Err(StoreError::Limit);
        }
    }
    Ok(())
}

struct BudgetWriter<W> {
    inner: W,
    left: u64,
    limit_hit: Arc<AtomicBool>,
}

impl<W> BudgetWriter<W> {
    fn new(inner: W, left: u64, limit_hit: Arc<AtomicBool>) -> Self {
        Self {
            inner,
            left,
            limit_hit,
        }
    }
}

impl<W: Write> Write for BudgetWriter<W> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if buf.len() as u64 >= self.left {
            self.limit_hit.store(true, Ordering::Relaxed);
            return Err(io::Error::other("backup_limit"));
        }
        let n = self.inner.write(buf)?;
        self.left -= n as u64;
        Ok(n)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }
}

impl<W: Seek> Seek for BudgetWriter<W> {
    fn seek(&mut self, pos: SeekFrom) -> io::Result<u64> {
        self.inner.seek(pos)
    }
}

struct RemoveOnDrop<'a> {
    path: &'a Path,
    armed: bool,
}

impl Drop for RemoveOnDrop<'_> {
    fn drop(&mut self) {
        if self.armed {
            let _ = fs::remove_file(self.path);
        }
    }
}

pub fn pack(root: &Path, target: &Path, revision: &str) -> StoreResult<()> {
    let names = scan_files(root)?;
    let out = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(target)
        .map_err(|e| StoreError::os("open", e))?;
    let mut cleanup = RemoveOnDrop {
        path: target,
        armed: true,
    };

    let limit_hit = Arc::new(AtomicBool::new(false));
    let mut archive = ZipWriter::new(BudgetWriter::new(out, MAX_ARCHIVE, Arc::clone(&limit_hit)));
    let mut content = ArchiveIndex {
        product: "ArkClash".to_string(),
        format_version: 1,
        schema_version: 1,
        revision: revision.to_string(),
        files: Vec::new(),
    };
    let mut total: u64 = 0;

    let file_opts = SimpleFileOptions::default()
        .compression_method(CompressionMethod::Deflated)
        .unix_permissions(0o600);

    for name in &names {
        if !portable_path(name) {
            return Err(StoreError::Invalid);
        }
        archive.start_file(name, file_opts).map_err(|e| {
            if limit_hit.load(Ordering::Relaxed) {
                StoreError::Limit
            } else {
                map_zip_write_err(e)
            }
        })?;
        let (size, digest) = pack_file(root, name, &mut archive)?;
        total = total.saturating_add(size);
        if total >= MAX_TOTAL {
            return Err(StoreError::Limit);
        }
        content.files.push(ArchiveEntry {
            path: name.clone(),
            bytes: size as i64,
            sha256: digest,
        });
    }

    let manifest_opts = SimpleFileOptions::default()
        .compression_method(CompressionMethod::Stored)
        .unix_permissions(0o600);
    archive.start_file(MANIFEST, manifest_opts).map_err(|e| {
        if limit_hit.load(Ordering::Relaxed) {
            StoreError::Limit
        } else {
            map_zip_write_err(e)
        }
    })?;
    let data = serde_json::to_vec(&content).map_err(|_| StoreError::Invalid)?;
    if total.saturating_add(data.len() as u64) >= MAX_TOTAL {
        return Err(StoreError::Limit);
    }
    archive.write_all(&data).map_err(|e| {
        if limit_hit.load(Ordering::Relaxed) {
            StoreError::Limit
        } else {
            StoreError::os("write", e)
        }
    })?;

    let writer = archive.finish().map_err(map_zip_write_err)?;
    if limit_hit.load(Ordering::Relaxed) {
        return Err(StoreError::Limit);
    }
    let file = writer.inner;
    if file
        .metadata()
        .map_err(|e| StoreError::os("stat", e))?
        .len()
        >= MAX_ARCHIVE
    {
        return Err(StoreError::Limit);
    }
    file.sync_all().map_err(|e| StoreError::os("sync", e))?;
    cleanup.armed = false;
    Ok(())
}

fn map_zip_write_err(err: zip::result::ZipError) -> StoreError {
    match err {
        zip::result::ZipError::Io(io_err) => {
            if io_err.to_string().contains("backup_limit") {
                StoreError::Limit
            } else {
                StoreError::os("write", io_err)
            }
        }
        _ => StoreError::Io,
    }
}

fn pack_file<W: Write>(root: &Path, name: &str, dst: &mut W) -> StoreResult<(u64, String)> {
    if name != "dashboard.json" && !name.ends_with(".state.json") {
        let mut input = File::open(root.join(name)).map_err(|e| StoreError::os("open", e))?;
        return copy_digest(dst, &mut input, MAX_FILE);
    }
    let mut value = read_object(root, name)?;
    if name == "dashboard.json" {
        value.remove("legacyPreferences");
    } else {
        value.remove("error");
        value.remove("failedAt");
        json_assign(&mut value, "failures", &0)?;
    }
    let data = serde_json::to_vec(&value).map_err(|_| StoreError::Invalid)?;
    let mut cursor = Cursor::new(data);
    copy_digest(dst, &mut cursor, MAX_FILE)
}

pub fn archive_file_digest(root: &Path, name: &str) -> StoreResult<String> {
    let mut input = File::open(root.join(name)).map_err(|e| StoreError::os("open", e))?;
    let mut sink = io::sink();
    let (_, digest) = copy_digest(&mut sink, &mut input, MAX_FILE)?;
    Ok(digest)
}

fn copy_digest<W: Write, R: Read>(
    dst: &mut W,
    input: &mut R,
    max: u64,
) -> StoreResult<(u64, String)> {
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 32 * 1024];
    let mut total: u64 = 0;
    let mut limited = input.take(max);
    loop {
        let n = limited
            .read(&mut buf)
            .map_err(|e| StoreError::os("read", e))?;
        if n == 0 {
            break;
        }
        let chunk = &buf[..n];
        dst.write_all(chunk).map_err(|e| {
            if e.to_string().contains("backup_limit") {
                StoreError::Limit
            } else {
                StoreError::os("write", e)
            }
        })?;
        hasher.update(chunk);
        total += n as u64;
    }
    if total >= max {
        return Err(StoreError::Limit);
    }
    Ok((total, hex::encode(hasher.finalize())))
}

fn check_directory_budget(file: &File, length: u64) -> StoreResult<()> {
    let tail_len = length.min(65535 + 22) as usize;
    if tail_len < 22 {
        return Err(StoreError::Invalid);
    }
    let mut tail = vec![0u8; tail_len];
    file.read_exact_at(&mut tail, length - tail_len as u64)
        .map_err(|_| StoreError::Invalid)?;

    let mut end: Option<usize> = None;
    for n in (0..=tail_len - 22).rev() {
        if &tail[n..n + 4] == b"PK\x05\x06" {
            let comment_len = u16::from_le_bytes([tail[n + 20], tail[n + 21]]) as usize;
            if n + 22 + comment_len == tail_len {
                end = Some(n);
                break;
            }
        }
    }
    let Some(end) = end else {
        return Err(StoreError::Invalid);
    };
    let record = &tail[end..];
    let count = u16::from_le_bytes([record[10], record[11]]) as usize;
    if count >= MAX_ENTRIES {
        return Err(StoreError::Limit);
    }
    let disk = u32::from_le_bytes([record[4], record[5], record[6], record[7]]);
    let disk_entries = u16::from_le_bytes([record[8], record[9]]) as usize;
    let mut offset = u32::from_le_bytes([record[16], record[17], record[18], record[19]]) as u64;
    let size = u32::from_le_bytes([record[12], record[13], record[14], record[15]]) as u64;
    let eocd_pos = length - tail_len as u64 + end as u64;
    if disk != 0 || disk_entries != count || offset.checked_add(size) != Some(eocd_pos) {
        return Err(StoreError::Invalid);
    }
    let mut header = [0u8; 46];
    let limit = eocd_pos;
    for _ in 0..count {
        if offset.checked_add(46).is_none_or(|v| v > limit) {
            return Err(StoreError::Invalid);
        }
        file.read_exact_at(&mut header, offset)
            .map_err(|_| StoreError::Invalid)?;
        if &header[..4] != b"PK\x01\x02" {
            return Err(StoreError::Invalid);
        }
        let name_len = u16::from_le_bytes([header[28], header[29]]) as u64;
        let extra_len = u16::from_le_bytes([header[30], header[31]]) as u64;
        let comment_len = u16::from_le_bytes([header[32], header[33]]) as u64;
        offset = offset
            .checked_add(46 + name_len + extra_len + comment_len)
            .ok_or(StoreError::Invalid)?;
    }
    if offset != limit {
        return Err(StoreError::Invalid);
    }
    Ok(())
}

fn is_regular_zip_entry(entry: &zip::read::ZipFile<'_, File>) -> bool {
    if entry.is_dir() || entry.is_symlink() {
        return false;
    }
    if let Some(mode) = entry.unix_mode() {
        let file_type = mode & 0o170000;
        if file_type != 0 && file_type != 0o100000 {
            return false;
        }
    }
    true
}

pub fn unpack(source: &Path, root: &Path) -> StoreResult<()> {
    let file = File::open(source).map_err(|e| StoreError::os("open", e))?;
    let stat = file.metadata().map_err(|e| StoreError::os("stat", e))?;
    if stat.len() >= MAX_ARCHIVE {
        return Err(StoreError::Limit);
    }
    check_directory_budget(&file, stat.len())?;

    let mut archive = ZipArchive::new(file).map_err(|_| StoreError::Invalid)?;
    let mut index_by_name: BTreeMap<String, (usize, u64)> = BTreeMap::new();
    let mut total: u64 = 0;

    for i in 0..archive.len() {
        let entry = archive.by_index(i).map_err(|_| StoreError::Invalid)?;
        let name = entry.name().to_string();
        if !legal_path(&name)
            || (name != MANIFEST && !portable_path(&name))
            || !is_regular_zip_entry(&entry)
            || index_by_name.contains_key(&name)
        {
            return Err(StoreError::Invalid);
        }
        let uncompressed = entry.size();
        if uncompressed >= MAX_FILE {
            return Err(StoreError::Limit);
        }
        total = total.saturating_add(uncompressed);
        if total >= MAX_TOTAL {
            return Err(StoreError::Limit);
        }
        index_by_name.insert(name, (i, uncompressed));
    }

    let Some((manifest_idx, manifest_size)) = index_by_name.remove(MANIFEST) else {
        return Err(StoreError::Invalid);
    };
    if manifest_size >= 4 << 20 {
        return Err(StoreError::Invalid);
    }
    let manifest_data = {
        let entry = archive
            .by_index(manifest_idx)
            .map_err(|_| StoreError::Invalid)?;
        let mut buf = Vec::new();
        entry
            .take(4 << 20)
            .read_to_end(&mut buf)
            .map_err(|_| StoreError::Invalid)?;
        if buf.len() >= 4 << 20 {
            return Err(StoreError::Invalid);
        }
        buf
    };
    let content: ArchiveIndex =
        serde_json::from_slice(&manifest_data).map_err(|_| StoreError::Invalid)?;
    if content.product != "ArkClash" {
        return Err(StoreError::Invalid);
    }
    if content.format_version != 1 || content.schema_version != 1 {
        return Err(StoreError::Version);
    }
    if content.files.len() != index_by_name.len() {
        return Err(StoreError::Invalid);
    }
    for &req in &REQUIRED_FILES {
        if !index_by_name.contains_key(req) {
            return Err(StoreError::Invalid);
        }
    }

    let mut seen = BTreeSet::new();
    for item in &content.files {
        let Some(&(entry_idx, entry_size)) = index_by_name.get(&item.path) else {
            return Err(StoreError::Invalid);
        };
        if !seen.insert(item.path.as_str()) || item.bytes < 0 || item.bytes as u64 != entry_size {
            return Err(StoreError::Invalid);
        }
        let mut entry = archive
            .by_index(entry_idx)
            .map_err(|_| StoreError::Invalid)?;
        let target = root.join(&item.path);
        if let Some(parent) = target.parent() {
            create_dir_all_0700(parent)?;
        }
        let mut out = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&target)
            .map_err(|e| StoreError::os("open", e))?;
        let budget = ((item.bytes as u64).saturating_add(1)).min(MAX_FILE);
        let copy_res = copy_digest(&mut out, &mut entry, budget);
        let flush_res = out.flush();
        match (copy_res, flush_res) {
            (Ok((size, digest)), Ok(())) if size == item.bytes as u64 && digest == item.sha256 => {}
            _ => return Err(StoreError::Invalid),
        }
    }
    Ok(())
}
