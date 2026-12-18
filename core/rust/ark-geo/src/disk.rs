use std::fmt;
use std::fs::{self, File};
use std::io::{ErrorKind, Read, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use ark_backup_core::store::data_path;
use serde::{Deserialize, Serialize, de::DeserializeOwned};

use crate::{Error, JSON_LIMIT, ResourceId};

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct Settings {
    pub version: u8,
    pub revision: String,
    pub auto_update: bool,
    pub interval_hours: u32,
    pub urls: Urls,
}

#[derive(Clone, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Urls {
    pub mmdb: String,
    pub asn: String,
    pub geoip: String,
    pub geosite: String,
}

impl fmt::Debug for Urls {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Urls").finish_non_exhaustive()
    }
}

impl Default for Settings {
    fn default() -> Self {
        let base = "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/";
        Self {
            version: 1,
            revision: "default".into(),
            auto_update: true,
            interval_hours: 24,
            urls: Urls {
                mmdb: format!("{base}geoip.metadb"),
                asn: format!("{base}GeoLite2-ASN.mmdb"),
                geoip: format!("{base}geoip.dat"),
                geosite: format!("{base}geosite.dat"),
            },
        }
    }
}

impl Settings {
    pub fn source(&self, id: ResourceId) -> &str {
        match id {
            ResourceId::Mmdb => &self.urls.mmdb,
            ResourceId::Asn => &self.urls.asn,
            ResourceId::GeoIp => &self.urls.geoip,
            ResourceId::GeoSite => &self.urls.geosite,
        }
    }

    pub fn validate(&self) -> Result<(), Error> {
        if self.version != 1
            || self.revision.is_empty()
            || !(1..=8760).contains(&self.interval_hours)
        {
            return Err(Error::InvalidSettings);
        }
        if ResourceId::ALL
            .iter()
            .any(|&id| !valid_url(self.source(id)))
        {
            return Err(Error::InvalidUrl);
        }
        Ok(())
    }
}

fn escapes_ok(text: &str) -> bool {
    text.match_indices('%').all(|(idx, _)| {
        text.as_bytes()
            .get(idx + 1..idx + 3)
            .is_some_and(|pair| pair.iter().all(u8::is_ascii_hexdigit))
    })
}

pub(super) fn valid_reference(text: &str) -> bool {
    if text.is_empty()
        || text.len() > 2048
        || text.bytes().any(|b| b <= b' ' || b == 127 || b == b'\\')
    {
        return false;
    }
    let (rest, fragment) = text.split_once('#').unwrap_or((text, ""));
    let path = rest.split_once('?').map_or(rest, |(path, _)| path);
    escapes_ok(path) && escapes_ok(fragment)
}

fn host_character(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b"!$&'()*+,;=<>\"-_.~".contains(&b)
}

fn valid_name(name: &str, zone: bool) -> bool {
    !name.is_empty()
        && name
            .bytes()
            .all(|b| !b.is_ascii() || b == b'%' || host_character(b))
        && name.match_indices('%').all(|(i, _)| {
            name.get(i + 1..i + 3)
                .and_then(|s| u8::from_str_radix(s, 16).ok())
                .is_some_and(|b| {
                    b == b'%'
                        || if zone {
                            b == b' ' || host_character(b)
                        } else {
                            !b.is_ascii()
                        }
                })
        })
}

// 设置与 Go 的 net/url 一致：校验端口语法，不在读取配置时判断端口能否拨号。
// 请求仍须通过 Url 和 RuleTransport 的地址校验，绝不把非法地址修复成另一台主机。
pub fn valid_url(source: &str) -> bool {
    if !valid_reference(source) {
        return false;
    }
    let Some((scheme, rest)) = source.split_once("://") else {
        return false;
    };
    if !scheme.eq_ignore_ascii_case("http") && !scheme.eq_ignore_ascii_case("https") {
        return false;
    }
    let host = rest.split(['/', '?', '#']).next().unwrap_or_default();
    let port = |s: &str| s.bytes().all(|b| b.is_ascii_digit());
    if let Some(literal) = host.strip_prefix('[') {
        let Some((ip, tail)) = literal.split_once(']') else {
            return false;
        };
        if !tail.is_empty() && !tail.strip_prefix(':').is_some_and(port) {
            return false;
        }
        let ip = match ip.split_once("%25") {
            Some((ip, zone)) if valid_name(zone, true) => ip,
            Some(_) => return false,
            None => ip,
        };
        ip.parse::<std::net::Ipv6Addr>().is_ok()
    } else {
        let (name, digits) = host.split_once(':').unwrap_or((host, ""));
        valid_name(name, false) && port(digits)
    }
}

fn read_json<T: DeserializeOwned + Default>(path: &Path, invalid: Error) -> Result<T, Error> {
    let info = match fs::symlink_metadata(path) {
        Err(err) if err.kind() == ErrorKind::NotFound => return Ok(T::default()),
        Err(_) => return Err(Error::Io),
        Ok(info) => info,
    };
    if !info.is_file() || info.len() > JSON_LIMIT as u64 {
        return Err(invalid);
    }
    let mut data = Vec::with_capacity(info.len() as usize);
    File::open(path)
        .and_then(|file| file.take(JSON_LIMIT as u64 + 1).read_to_end(&mut data))
        .map_err(|_| Error::Io)?;
    if data.len() > JSON_LIMIT {
        return Err(invalid);
    }
    serde_json::from_slice(&data).map_err(|_| invalid)
}

/// 旧版文件在根目录，配置库接管后只读库内设置。数据库和元数据始终不进备份。
pub fn read_settings(home: &Path) -> Result<Settings, Error> {
    let settings: Settings = read_json(
        &data_path(home, "geo-settings.json"),
        Error::InvalidSettings,
    )?;
    settings.validate()?;
    Ok(settings)
}

#[derive(Clone, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct Metadata {
    pub version: u8,
    pub managed: bool,
    pub last_attempt_at: u64,
    #[serde(default, skip_serializing_if = "crate::zero")]
    pub last_updated_at: u64,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub etag: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub etag_url: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub sha256: String,
}

impl Default for Metadata {
    fn default() -> Self {
        Self {
            version: 1,
            managed: false,
            last_attempt_at: 0,
            last_updated_at: 0,
            etag: String::new(),
            etag_url: String::new(),
            sha256: String::new(),
        }
    }
}

fn metadata_path(home: &Path, id: ResourceId) -> PathBuf {
    home.join(format!("geo-{}.json", id.as_str()))
}

pub fn read_metadata(home: &Path, id: ResourceId) -> Result<Metadata, Error> {
    let meta: Metadata = read_json(&metadata_path(home, id), Error::InvalidMetadata)?;
    if meta.version != 1
        || meta.last_attempt_at > i64::MAX as u64
        || meta.last_updated_at > i64::MAX as u64
        || meta.etag.len() > 512
        || meta.etag_url.len() > 2048
        || (!meta.sha256.is_empty() && meta.sha256.len() != 64)
    {
        return Err(Error::InvalidMetadata);
    }
    Ok(meta)
}

pub(super) fn write_metadata(home: &Path, id: ResourceId, meta: &Metadata) -> Result<(), Error> {
    let mut file = tempfile::Builder::new()
        .prefix(&format!("arkclash-geo-{}-metadata-", id.as_str()))
        .suffix(".tmp")
        .tempfile_in(home)
        .map_err(|_| Error::Io)?;
    let data = serde_json::to_vec(meta).map_err(|_| Error::Io)?;
    file.write_all(&data)
        .and_then(|_| file.as_file().sync_all())
        .map_err(|_| Error::Io)?;
    file.persist(metadata_path(home, id))
        .map_err(|_| Error::Io)?;
    File::open(home)
        .and_then(|dir| dir.sync_all())
        .map_err(|_| Error::Io)
}

pub(super) fn millis(time: SystemTime) -> u64 {
    time.duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

impl ResourceId {
    // 无别名时须与 Mahoro 的 Geodata::path 使用同一个目标，已有旧版小写文件仍原位更新。
    pub(super) fn names(self) -> &'static [&'static str] {
        match self {
            Self::Mmdb => &["geoip.metadb", "Country.mmdb", "geoip.db"],
            Self::Asn => &["ASN.mmdb"],
            Self::GeoIp => &["GeoIP.dat"],
            Self::GeoSite => &["GeoSite.dat"],
        }
    }
}

pub fn resource_path(home: &Path, id: ResourceId) -> Result<PathBuf, Error> {
    let mut found = None;
    for entry in fs::read_dir(home).map_err(|_| Error::Io)? {
        let entry = entry.map_err(|_| Error::Io)?;
        let name = entry.file_name();
        if id
            .names()
            .iter()
            .any(|alias| name.eq_ignore_ascii_case(alias))
        {
            let kind = entry.file_type().map_err(|_| Error::Io)?;
            if kind.is_dir() {
                continue;
            }
            if !kind.is_file() {
                return Err(Error::Io);
            }
            if found.as_ref().is_none_or(|current| &name < current) {
                found = Some(name);
            }
        }
    }
    Ok(home.join(found.unwrap_or_else(|| id.names()[0].into())))
}

pub(super) fn clean_temps(home: &Path) {
    let Ok(entries) = fs::read_dir(home) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some((id, _)) = name
            .to_str()
            .and_then(|name| name.strip_prefix("arkclash-geo-"))
            .and_then(|name| name.strip_suffix(".tmp"))
            .and_then(|name| name.split_once('-'))
        else {
            continue;
        };
        if ResourceId::ALL.iter().any(|kind| kind.as_str() == id)
            && entry.file_type().is_ok_and(|kind| kind.is_file())
        {
            let _ = fs::remove_file(entry.path());
        }
    }
}
