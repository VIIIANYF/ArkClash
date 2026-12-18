//! 设置文件只在构建候选配置时读取，不在运行时锁内执行磁盘 I/O。
use std::{
    fs::File,
    io::{ErrorKind, Read, Write},
    path::{Path, PathBuf},
};

use ark_backup_core::store;
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use tempfile::{Builder, TempPath};

use crate::{
    GeneralSettings,
    dns::{self, DnsSettings},
    general,
    rules::{self, AddedRules, ProfileRules},
    rulesets::RuleSetCatalog,
    scripts::ProfileScript,
};

pub const PROFILE_SETTINGS_LIMIT: usize = 128 << 10;
const INVALID: &str = "profile_settings_invalid";
const IO: &str = "profile_settings_io";

#[derive(Clone, Default, Deserialize, Serialize)]
#[serde(default, rename_all = "camelCase")]
pub struct StartOptions {
    pub home_dir: PathBuf,
    pub config_path: PathBuf,
    pub controller: String,
    pub secret: String,
    pub profile: String,
    pub mode: String,
    pub allow_lan: Option<bool>,
    pub munin_test: bool,
    pub trace: String,
    pub munin_app_version: String,
    #[serde(rename = "muninOSAPI")]
    pub munin_os_api: i32,
    pub traffic_app_attribution: bool,
    #[serde(skip)]
    pub general: GeneralSettings,
    #[serde(skip)]
    pub dns: DnsSettings,
    #[serde(skip)]
    pub geo: ark_geo::Settings,
    #[serde(skip)]
    pub added_rules: AddedRules,
    #[serde(skip)]
    pub rule_sets: RuleSetCatalog,
    #[serde(skip)]
    pub script: ProfileScript,
    // 已生效的配置级规则可能落后于同一设置文件中其他配置的新版本。
    #[serde(skip)]
    pub profile_rules: Option<ProfileRules>,
    #[serde(skip)]
    pub custom_rules: bool,
    #[serde(skip)]
    pub store_generation: String,
    #[serde(skip)]
    pub content_hash: String,
}

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct ProfileMeta {
    pub id: String,
    #[serde(rename = "type")]
    pub kind: String,
    pub content_revision: String,
    pub updated_at: i64,
}

pub fn valid_profile_id(id: &str) -> bool {
    !matches!(id, "" | "." | "..")
        && id
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'.' | b'-'))
}

pub fn check_profile_path(home: &Path, path: &Path) -> Result<(), &'static str> {
    let dir = path.parent().ok_or("invalid_profile_path")?;
    if home.as_os_str().is_empty()
        || path.file_name().is_none()
        || dir.parent() != Some(home)
        || !matches!(
            dir.file_name().and_then(|n| n.to_str()),
            Some("profiles" | "profile-work")
        )
        || dir.is_symlink()
        || path.is_symlink()
    {
        return Err("invalid_profile_path");
    }
    Ok(())
}

pub(crate) fn read_json<T: DeserializeOwned>(
    path: &Path,
    limit: usize,
    invalid: &'static str,
    io: &'static str,
) -> Result<Option<T>, &'static str> {
    let file = match File::open(path) {
        Ok(file) => file,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
        Err(_) => return Err(io),
    };
    let mut data = Vec::new();
    file.take((limit + 1) as u64)
        .read_to_end(&mut data)
        .map_err(|_| invalid)?;
    if data.len() > limit {
        return Err(invalid);
    }
    serde_json::from_slice(&data).map(Some).map_err(|_| invalid)
}

pub fn read_settings<T: DeserializeOwned>(
    path: &Path,
    initial: impl FnOnce() -> T,
    invalid: &'static str,
    io: &'static str,
) -> Result<T, &'static str> {
    Ok(read_json(path, PROFILE_SETTINGS_LIMIT, invalid, io)?.unwrap_or_else(initial))
}

/// 由调用方在核对代次并应用成功后 persist；冲突、取消和回滚均由 TempPath 清理。
pub fn stage_settings(path: &Path, value: &impl Serialize) -> Result<TempPath, &'static str> {
    let mut data = serde_json::to_vec(value).map_err(|_| INVALID)?;
    data.push(b'\n');
    if data.len() > PROFILE_SETTINGS_LIMIT {
        return Err(INVALID);
    }
    let mut tmp = Builder::new()
        .prefix(".settings-")
        .suffix(".tmp")
        .tempfile_in(path.parent().ok_or(IO)?)
        .map_err(|_| IO)?;
    tmp.write_all(&data)
        .and_then(|_| tmp.as_file().sync_all())
        .map_err(|_| IO)?;
    Ok(tmp.into_temp_path())
}

pub fn profile_meta(
    home: &Path,
    profile: &str,
    require_listed: bool,
) -> Result<Option<ProfileMeta>, &'static str> {
    #[derive(Deserialize)]
    struct List {
        #[serde(default)]
        profiles: Vec<ProfileMeta>,
    }
    if profile.is_empty() {
        return Ok(None);
    }
    let Some(list) = read_json::<List>(&home.join("profiles/list.json"), 8 << 20, INVALID, IO)?
    else {
        return Ok(None);
    };
    let item = list.profiles.into_iter().find(|entry| entry.id == profile);
    if require_listed && item.is_none() {
        return Err("not_found");
    }
    Ok(item)
}

impl StartOptions {
    pub fn load(
        mut self,
        preview: bool,
    ) -> Result<(Self, Option<ProfileMeta>), crate::compose::Error> {
        let home = &self.home_dir;
        if !self.profile.is_empty() && !valid_profile_id(&self.profile) {
            return Err("invalid_profile_path".into());
        }
        if !self.config_path.as_os_str().is_empty() {
            check_profile_path(home, &self.config_path)?;
        }
        self.store_generation = store::generation(home);
        let meta = profile_meta(home, &self.profile, preview)?;
        self.geo = ark_geo::read_settings(home).map_err(crate::compose::Error::Geo)?;
        self.general = read_settings(
            &store::data_path(home, general::FILE_NAME),
            GeneralSettings::initial,
            "general_settings_invalid",
            "general_settings_io",
        )?;
        self.general.validate()?;
        self.dns = read_settings(
            &store::data_path(home, dns::FILE_NAME),
            DnsSettings::initial,
            "dns_override_invalid",
            "dns_override_io",
        )?;
        self.dns.validate()?;
        self.added_rules = read_settings(
            &store::data_path(home, rules::FILE_NAME),
            AddedRules::default,
            INVALID,
            IO,
        )?;
        self.added_rules.validate()?;
        self.rule_sets = RuleSetCatalog::read(home)?;
        self.custom_rules = meta.as_ref().is_some_and(|p| p.kind == "custom");
        self.profile_rules = if self.custom_rules {
            None
        } else {
            self.added_rules.for_profile(&self.profile).cloned()
        };
        self.script = if self.custom_rules {
            ProfileScript::default()
        } else {
            ProfileScript::read(home, &self.profile)?
        };
        if store::generation(home) != self.store_generation {
            return Err("profile_settings_conflict".into());
        }
        Ok((self, meta))
    }
}
