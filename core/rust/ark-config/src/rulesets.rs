//! 托管规则集：目录只引用已完整写入的版本，恢复备份时可从源文件重建文本缓存。

use std::collections::HashSet;
use std::fs::File;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use ark_backup_core::store;
use ark_ruleset::{INPUT_LIMIT, LINE_LIMIT, compile, detect_format, managed_name, valid_id};
use ark_ruletunnel::RuleTransport;
use http::{
    Request, StatusCode,
    header::{ACCEPT_ENCODING, CONTENT_LENGTH, LOCATION},
};
use http_body_util::{BodyExt, Empty};
use rustix::fs::{AtFlags, Mode, OFlags, mkdirat, open, openat, renameat, unlinkat};
use rustix::io::Errno;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use tokio_util::sync::CancellationToken;
use url::Url;

use crate::options::{PROFILE_SETTINGS_LIMIT, read_settings};
use crate::rules::Rule;

const INPUT: &str = "rule_set_input";
const CONTENT: &str = "rule_set_content";
const DOWNLOAD: &str = "rule_set_download";
const IN_USE: &str = "rule_set_in_use";
const IO: &str = "profile_settings_io";
const CONFLICT: &str = "profile_settings_conflict";
const ITEM_LIMIT: usize = 100;
const PROVIDERS: &str = "rule-providers";

type Result<T, E = &'static str> = std::result::Result<T, E>;

#[derive(Clone, Default, Deserialize, PartialEq, Eq, Serialize)]
#[serde(default, rename_all = "camelCase", deny_unknown_fields)]
pub struct RuleSetItem {
    pub id: String,
    pub name: String,
    pub url: String,
    pub behavior: String,
    pub format: String,
    pub content: String,
    pub count: usize,
    pub updated_at: i64,
}

#[derive(Clone, Deserialize, PartialEq, Eq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct RuleSetCatalog {
    pub revision: String,
    pub items: Vec<RuleSetItem>,
}

impl Default for RuleSetCatalog {
    fn default() -> Self {
        Self {
            revision: "default".into(),
            items: Vec::new(),
        }
    }
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RuleSetRequest {
    pub boot_id: String,
    pub expected_revision: String,
    pub revision: String,
    pub action: String,
    #[serde(default)]
    pub item: RuleSetItem,
    #[serde(default)]
    pub candidate: String,
    #[serde(default)]
    pub order: Vec<String>,
}

impl RuleSetItem {
    fn valid_options(&self, allow_auto: bool) -> bool {
        valid_id(&self.id)
            && !self.name.is_empty()
            && self.name.len() <= 256
            && self.name.trim() == self.name
            && !self.name.contains(['\0', '\r', '\n'])
            && (self.url.is_empty() || ark_geo::valid_url(&self.url))
            && (matches!(self.behavior.as_str(), "domain" | "ipcidr" | "classical")
                || allow_auto && self.behavior == "auto")
            && (matches!(self.format.as_str(), "yaml" | "text")
                || self.format == "mrs" && self.behavior != "classical"
                || allow_auto && self.format == "auto")
    }

    fn files(&self) -> Files {
        Files {
            source: format!("{}.{}.source", self.id, self.content),
            compiled: format!("{}.{}.rules", self.id, self.content),
        }
    }

    fn compile(&mut self, data: &[u8]) -> Result<Vec<u8>> {
        if self.format == "auto" {
            self.format = detect_format(data).into();
        }
        let (compiled, count) = if self.behavior == "auto" {
            let (kind, output) = ["domain", "ipcidr", "classical"]
                .into_iter()
                .find_map(|kind| {
                    compile(data, kind, &self.format)
                        .ok()
                        .map(|out| (kind, out))
                })
                .ok_or(CONTENT)?;
            self.behavior = kind.into();
            output
        } else {
            compile(data, &self.behavior, &self.format).map_err(|_| CONTENT)?
        };
        self.count = count;
        Ok(compiled)
    }
}

impl RuleSetCatalog {
    pub fn path(home: &Path) -> PathBuf {
        store::data_path(home, "rule-sets.json")
    }

    pub fn read(home: &Path) -> Result<Self> {
        let catalog = read_settings(
            &Self::path(home),
            Self::default,
            "profile_settings_invalid",
            IO,
        )?;
        catalog.validate()?;
        Ok(catalog)
    }

    pub fn validate(&self) -> Result<()> {
        if !valid_id(&self.revision) || self.items.len() > ITEM_LIMIT {
            return Err(INPUT);
        }
        let mut ids = HashSet::new();
        let mut names = HashSet::new();
        let mut urls = HashSet::new();
        for item in &self.items {
            if !item.valid_options(false)
                || !valid_id(&item.content)
                || !(1..=LINE_LIMIT).contains(&item.count)
                || item.updated_at < 1
                || !ids.insert(&item.id)
                || !names.insert(&item.name)
                || !item.url.is_empty() && !urls.insert(&item.url)
            {
                return Err(INPUT);
            }
        }
        Ok(())
    }

    pub fn find(&self, id: &str) -> Option<&RuleSetItem> {
        self.items.iter().find(|item| item.id == id)
    }

    /// 预览只核对文件；刚恢复的库可能尚无缓存，此时验证源内容并给出运行时将使用的路径。
    pub fn attach<'a>(
        &self,
        doc: &mut Map<String, Value>,
        home: &Path,
        rules: impl Iterator<Item = &'a Rule>,
    ) -> Result<()> {
        self.load(Some(doc), home, rules, false)
    }

    /// 在阻塞线程上对脚本输出追加实际引用的 provider，必要时从源文件原子重建缓存。
    pub fn attach_runtime<'a>(
        &self,
        doc: &mut Map<String, Value>,
        home: &Path,
        rules: impl Iterator<Item = &'a Rule>,
    ) -> Result<()> {
        self.load(Some(doc), home, rules, true)
    }

    pub fn ensure_compiled<'a>(
        &self,
        home: &Path,
        rules: impl Iterator<Item = &'a Rule>,
    ) -> Result<()> {
        self.load(None, home, rules, true)
    }

    fn load<'a>(
        &self,
        doc: Option<&mut Map<String, Value>>,
        home: &Path,
        rules: impl Iterator<Item = &'a Rule>,
        runtime: bool,
    ) -> Result<()> {
        let mut seen = HashSet::new();
        let mut referenced = Vec::new();
        for rule in rules {
            if rule.kind == "RULE-SET" && seen.insert(&rule.payload) {
                let item = self.find(&rule.payload).ok_or(IN_USE)?;
                referenced.push((item, item.files()));
            }
        }
        if referenced.is_empty() {
            return Ok(());
        }
        self.validate()?;
        let root = store::data_path(home, "rule-sets");
        let mut additions = Map::new();
        if let Some(doc) = doc.as_deref() {
            let existing = doc.get(PROVIDERS).filter(|value| !value.is_null());
            for (item, files) in &referenced {
                let name = managed_name(&item.id);
                if let Some(existing) = existing
                    && existing.as_object().ok_or(INPUT)?.contains_key(&name)
                {
                    return Err(INPUT);
                }
                let path = root.join(&files.compiled);
                additions.insert(
                    name,
                    json!({
                        "type": "file", "path": path.to_str().ok_or(IO)?,
                        "format": "text", "behavior": item.behavior,
                    }),
                );
            }
        }
        let dir = rule_dir(&root, false)?;
        for (item, files) in referenced {
            let source = read_file(open_file(&dir, &files.source).map_err(|_| IO)?)?;
            let (expected, count) =
                compile(&source, &item.behavior, &item.format).map_err(|_| CONTENT)?;
            drop(source);
            if count != item.count {
                return Err(CONTENT);
            }
            match identical(&dir, &files.compiled, &expected)? {
                Some(true) => {}
                _ if runtime => replace_cache(&dir, &files.compiled, &expected)?,
                Some(false) => return Err(CONTENT),
                None => {}
            }
        }
        if let Some(doc) = doc {
            if let Some(Value::Object(providers)) = doc.get_mut(PROVIDERS) {
                providers.append(&mut additions);
            } else {
                doc.insert(PROVIDERS.into(), Value::Object(additions));
            }
        }
        Ok(())
    }

    /// 由引擎串行调用。下载和编译期间不占存储锁，提交前还须在锁内核对代次、修订和删除引用。
    pub async fn prepare(
        &self,
        home: &Path,
        current_boot: &str,
        request: &RuleSetRequest,
        transport: &RuleTransport<'_>,
        cancel: &CancellationToken,
    ) -> Result<PreparedRuleSets> {
        if current_boot.is_empty()
            || request.boot_id != current_boot
            || request.expected_revision != self.revision
            || request.revision == self.revision
            || cancel.is_cancelled()
        {
            return Err(CONFLICT);
        }
        self.validate()?;
        if !valid_id(&request.revision) {
            return Err(INPUT);
        }
        let mut next = PreparedRuleSets {
            catalog: Self {
                revision: request.revision.clone(),
                items: Vec::new(),
            },
            staged: None,
            retired: None,
        };
        let previous = self.find(&request.item.id);
        let items = &mut next.catalog.items;
        match request.action.as_str() {
            "reorder" => {
                if request.order.len() != self.items.len() {
                    return Err(INPUT);
                }
                for id in &request.order {
                    items.push(self.find(id).ok_or(INPUT)?.clone());
                }
            }
            "delete" => {
                let old = previous.ok_or(CONFLICT)?;
                items.extend(self.items.iter().filter(|item| item.id != old.id).cloned());
                next.retired = Some(old.clone());
            }
            "save" | "sync" => {
                let sync = request.action == "sync";
                let mut item = if sync {
                    previous
                        .filter(|old| !old.url.is_empty())
                        .ok_or(INPUT)?
                        .clone()
                } else {
                    request.item.clone()
                };
                if !item.valid_options(true)
                    || previous.is_none() && self.items.len() >= ITEM_LIMIT
                    || self.items.iter().any(|other| {
                        other.id != item.id
                            && (other.name == item.name
                                || !item.url.is_empty() && other.url == item.url)
                    })
                {
                    return Err(INPUT);
                }
                if let Some(old) = previous
                    && !sync
                    && request.candidate.is_empty()
                    && old.url == item.url
                    && old.behavior == item.behavior
                    && old.format == item.format
                {
                    item.content.clone_from(&old.content);
                    item.count = old.count;
                    item.updated_at = old.updated_at;
                } else {
                    let source = if item.url.is_empty() && !request.candidate.is_empty() {
                        if !valid_id(&request.candidate) {
                            return Err(INPUT);
                        }
                        Source::Local(format!("{}.ruleset", request.candidate))
                    } else if !item.url.is_empty()
                        && (sync || previous.is_none_or(|old| old.url != item.url))
                    {
                        Source::Remote(download_rule_set(transport, &item.url, cancel).await?)
                    } else if previous.is_some() {
                        Source::Previous
                    } else {
                        return Err(INPUT);
                    };
                    item.content.clone_from(&request.revision);
                    let home = home.to_owned();
                    let prior = previous.cloned();
                    let token = cancel.child_token();
                    let _guard = token.clone().drop_guard();
                    (item, next.staged) = tokio::task::spawn_blocking(move || {
                        stage(&home, item, prior.as_ref(), source, &token)
                    })
                    .await
                    .map_err(|_| IO)??;
                    if next.staged.is_some() {
                        next.retired = previous.cloned();
                    }
                }
                let mut replacement = Some(item);
                for old in &self.items {
                    if old.id == request.item.id {
                        items.push(replacement.take().ok_or(INPUT)?);
                    } else {
                        items.push(old.clone());
                    }
                }
                items.extend(replacement);
            }
            _ => return Err(INPUT),
        }
        next.catalog.validate()?;
        serde_json::to_writer(SettingsBudget(PROFILE_SETTINGS_LIMIT - 2), &next.catalog)
            .map_err(|_| INPUT)?;
        if cancel.is_cancelled() {
            return Err(CONFLICT);
        }
        Ok(next)
    }
}

// 保留 Go 提交时给换行和长度边界留出的两个字节；计数时不分配第二份目录。
struct SettingsBudget(usize);

impl Write for SettingsBudget {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0 = self
            .0
            .checked_sub(buf.len())
            .ok_or(std::io::ErrorKind::FileTooLarge)?;
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// 引擎用候选目录热加载和原子发布，任一步失败直接丢弃，旧目录和旧文件不变。
#[must_use]
pub struct PreparedRuleSets {
    catalog: RuleSetCatalog,
    staged: Option<StagedFiles>,
    retired: Option<RuleSetItem>,
}

impl PreparedRuleSets {
    pub fn catalog(&self) -> &RuleSetCatalog {
        &self.catalog
    }

    pub fn content_changed(&self) -> bool {
        self.staged.is_some()
    }

    /// 调用方提供当前生效规则、全局规则以及仍存在的非自定义配置的全部规则。
    pub fn check_delete<'a>(&self, mut rules: impl Iterator<Item = &'a Rule>) -> Result<()> {
        if self.staged.is_none()
            && let Some(old) = &self.retired
            && rules.any(|rule| rule.kind == "RULE-SET" && rule.payload == old.id)
        {
            return Err(IN_USE);
        }
        Ok(())
    }

    /// 只在目录发布成功后、释放存储锁前调用。旧版本清理失败不改变已提交的结果。
    pub fn commit(mut self, home: &Path) -> RuleSetCatalog {
        if let Some(staged) = &mut self.staged {
            staged.rollback = None;
        }
        if let Some(old) = self.retired
            && let Ok(dir) = rule_dir(&store::data_path(home, "rule-sets"), false)
        {
            old.files().remove(&dir);
        }
        self.catalog
    }
}

struct Files {
    source: String,
    compiled: String,
}

impl Files {
    fn remove(&self, dir: &File) {
        for name in [&self.source, &self.compiled] {
            let _ = unlinkat(dir, name.as_str(), AtFlags::empty());
        }
    }
}

// 目录在下载和提交之间可能被备份恢复交换；回滚必须操作原目录，不能按路径删到新库。
struct StagedFiles {
    dir: File,
    rollback: Option<Files>,
}

impl Drop for StagedFiles {
    fn drop(&mut self) {
        if let Some(files) = &self.rollback {
            files.remove(&self.dir);
        }
    }
}

enum Source {
    Local(String),
    Remote(Vec<u8>),
    Previous,
}

fn stage(
    home: &Path,
    mut item: RuleSetItem,
    previous: Option<&RuleSetItem>,
    source: Source,
    token: &CancellationToken,
) -> Result<(RuleSetItem, Option<StagedFiles>)> {
    if token.is_cancelled() {
        return Err(CONFLICT);
    }
    let root = store::data_path(home, "rule-sets");
    let reused = matches!(source, Source::Previous);
    let data = match source {
        Source::Local(name) => {
            let candidate = |base: &str| open_file(&directory(&home.join(base))?, &name);
            let file = match candidate("profile-work") {
                Err(Errno::NOENT) => candidate("profiles"),
                result => result,
            };
            read_file(file.map_err(|_| IO)?)?
        }
        Source::Remote(data) => data,
        Source::Previous => {
            let old = previous.ok_or(INPUT)?.files();
            read_file(open_file(&rule_dir(&root, false)?, &old.source).map_err(|_| IO)?)?
        }
    };
    let compiled = item.compile(&data)?;
    item.updated_at = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| IO)?
        .as_millis() as i64;
    if token.is_cancelled() {
        return Err(CONFLICT);
    }
    let dir = rule_dir(&root, true)?;
    if let Some(old) = previous
        && item.behavior == old.behavior
        && item.format == old.format
        && item.count == old.count
    {
        let files = old.files();
        if (reused || identical(&dir, &files.source, &data)? == Some(true))
            && identical(&dir, &files.compiled, &compiled)? == Some(true)
        {
            item.content.clone_from(&old.content);
            return Ok((item, None));
        }
    }
    if previous.is_some_and(|old| old.content == item.content) {
        return Err(CONFLICT);
    }
    let files = item.files();
    write_new(&dir, &files.source, &data)?;
    if let Err(err) = write_new(&dir, &files.compiled, &compiled) {
        let _ = unlinkat(&dir, files.source.as_str(), AtFlags::empty());
        return Err(err);
    }
    let staged = StagedFiles {
        dir,
        rollback: Some(files),
    };
    staged.dir.sync_all().map_err(|_| IO)?;
    if token.is_cancelled() {
        return Err(CONFLICT);
    }
    Ok((item, Some(staged)))
}

fn directory_flags() -> OFlags {
    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC
}

fn directory(path: &Path) -> rustix::io::Result<File> {
    open(path, directory_flags(), Mode::empty()).map(File::from)
}

fn rule_dir(root: &Path, create: bool) -> Result<File> {
    let parent = directory(root.parent().ok_or(IO)?).map_err(|_| IO)?;
    if create {
        match mkdirat(&parent, "rule-sets", Mode::from_raw_mode(0o700)) {
            Ok(()) | Err(Errno::EXIST) => {}
            Err(_) => return Err(IO),
        }
    }
    openat(&parent, "rule-sets", directory_flags(), Mode::empty())
        .map(File::from)
        .map_err(|_| IO)
}

fn open_file(dir: &File, name: &str) -> rustix::io::Result<File> {
    openat(
        dir,
        name,
        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC | OFlags::NONBLOCK,
        Mode::empty(),
    )
    .map(File::from)
}

fn read_file(file: File) -> Result<Vec<u8>> {
    let meta = file.metadata().map_err(|_| IO)?;
    if !meta.is_file() || meta.len() > INPUT_LIMIT as u64 {
        return Err(CONTENT);
    }
    let mut data = Vec::with_capacity(meta.len() as usize);
    file.take(INPUT_LIMIT as u64 + 1)
        .read_to_end(&mut data)
        .map_err(|_| CONTENT)?;
    if data.len() > INPUT_LIMIT {
        return Err(CONTENT);
    }
    Ok(data)
}

// 缓存最多 16 MiB；与本次编译结果分块比较，避免再持有一整份副本。
fn identical(dir: &File, name: &str, expected: &[u8]) -> Result<Option<bool>> {
    let mut file = match open_file(dir, name) {
        Ok(file) => file,
        Err(Errno::NOENT) => return Ok(None),
        Err(_) => return Err(IO),
    };
    let meta = file.metadata().map_err(|_| IO)?;
    if !meta.is_file() {
        return Err(CONTENT);
    }
    if meta.len() != expected.len() as u64 {
        return Ok(Some(false));
    }
    let mut buf = [0; 8192];
    for chunk in expected.chunks(buf.len()) {
        let part = &mut buf[..chunk.len()];
        file.read_exact(part).map_err(|_| IO)?;
        if part != chunk {
            return Ok(Some(false));
        }
    }
    Ok(Some(file.read(&mut buf[..1]).map_err(|_| IO)? == 0))
}

fn write_new(dir: &File, name: &str, data: &[u8]) -> Result<()> {
    let fd = openat(
        dir,
        name,
        OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::CLOEXEC,
        Mode::from_raw_mode(0o600),
    )
    .map_err(|_| IO)?;
    let mut file = File::from(fd);
    if file.write_all(data).and_then(|_| file.sync_all()).is_err() {
        let _ = unlinkat(dir, name, AtFlags::empty());
        return Err(IO);
    }
    Ok(())
}

fn replace_cache(dir: &File, name: &str, data: &[u8]) -> Result<()> {
    let tmp = format!(".{}.tmp", store::revision().map_err(|_| IO)?);
    write_new(dir, &tmp, data)?;
    if renameat(dir, tmp.as_str(), dir, name).is_err() {
        let _ = unlinkat(dir, tmp.as_str(), AtFlags::empty());
        return Err(IO);
    }
    dir.sync_all().map_err(|_| IO)
}

/// 单次同步的总时限包含全部跳转和正文。每跳都重新按内核规则拨号，不携带控制面请求头。
pub async fn download_rule_set(
    transport: &RuleTransport<'_>,
    source: &str,
    cancel: &CancellationToken,
) -> Result<Vec<u8>> {
    if !ark_geo::valid_url(source) {
        return Err(INPUT);
    }
    let mut url = Url::parse(source).map_err(|_| INPUT)?;
    tokio::time::timeout(Duration::from_secs(20), async {
        for _ in 0..10 {
            url.set_fragment(None);
            let request = Request::get(url.as_str())
                .header(ACCEPT_ENCODING, "identity")
                .body(Empty::new())
                .map_err(|_| INPUT)?;
            let response = transport
                .request(request, cancel)
                .await
                .map_err(|_| DOWNLOAD)?;
            if matches!(response.status().as_u16(), 301 | 302 | 303 | 307 | 308) {
                let location = response
                    .headers()
                    .get(LOCATION)
                    .ok_or(DOWNLOAD)?
                    .to_str()
                    .map_err(|_| DOWNLOAD)?;
                if location.is_empty()
                    || location.contains(['\\', ' '])
                    || location.chars().any(char::is_control)
                {
                    return Err(DOWNLOAD);
                }
                url = url.join(location).map_err(|_| DOWNLOAD)?;
                if !ark_geo::valid_url(url.as_str()) {
                    return Err(DOWNLOAD);
                }
                continue;
            }
            if response.status() != StatusCode::OK {
                return Err(DOWNLOAD);
            }
            let size = response
                .headers()
                .get(CONTENT_LENGTH)
                .and_then(|header| header.to_str().ok()?.parse::<u64>().ok())
                .unwrap_or_default();
            if size > INPUT_LIMIT as u64 {
                return Err(CONTENT);
            }
            let mut body = response.into_body();
            let mut data = Vec::with_capacity(size as usize);
            while let Some(frame) = body.frame().await {
                if let Ok(bytes) = frame.map_err(|_| DOWNLOAD)?.into_data() {
                    if bytes.len() > INPUT_LIMIT - data.len() {
                        return Err(CONTENT);
                    }
                    if data.capacity() > INPUT_LIMIT / 2
                        && bytes.len() > data.capacity() - data.len()
                    {
                        data.reserve_exact(INPUT_LIMIT - data.len());
                    }
                    data.extend_from_slice(&bytes);
                }
            }
            return Ok(data);
        }
        Err(DOWNLOAD)
    })
    .await
    .map_err(|_| DOWNLOAD)?
}
