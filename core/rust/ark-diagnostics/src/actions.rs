use ark_ctrl::ApiError;
use axum::body::{Body, to_bytes};
use serde::{Deserialize, Deserializer, de::DeserializeOwned};

use crate::{Hub, invalid};

const BODY_LIMIT: usize = 4096;

async fn object<T: DeserializeOwned>(body: Body) -> Result<T, ApiError> {
    let bytes = to_bytes(body, BODY_LIMIT).await.map_err(|_| invalid())?;
    // serde 也能按字段位置把数组解成结构体，动作不能接受这种无字段名的输入。
    if !bytes.trim_ascii_start().starts_with(b"{") {
        return Err(invalid());
    }
    serde_json::from_slice(&bytes).map_err(|_| invalid())
}

#[derive(Clone, Copy)]
pub enum Action {
    CloseConnections,
    ClearConnections,
    ClearDnsCache,
    ClearLogs,
}

#[derive(Clone, Copy)]
pub enum Close<'a> {
    One(&'a str),
    All,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct BootRequest {
    expected_boot_id: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct RuntimeRequest {
    expected_boot_id: String,
    expected_config_revision: u64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct CloseRequest {
    expected_boot_id: String,
    expected_config_revision: u64,
    scope: String,
    #[serde(default, deserialize_with = "present_id")]
    id: Option<String>,
}

// 关闭全部要求 id 字段缺席，显式 null 也必须拒绝。
fn present_id<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<String>, D::Error> {
    String::deserialize(deserializer).map(Some)
}

impl Hub {
    /// 解码在锁外，身份校验和动作共享同一个 Hub 事务。成功由路由返回 204。
    pub async fn apply(&self, action: Action, body: Body) -> Result<(), ApiError> {
        match action {
            Action::CloseConnections => {
                let request: CloseRequest = object(body).await?;
                let target = match (request.scope.as_str(), request.id.as_deref()) {
                    ("one", Some(id)) => Close::One(id),
                    ("all", None) => Close::All,
                    _ => return Err(invalid()),
                };
                self.close(
                    &request.expected_boot_id,
                    request.expected_config_revision,
                    target,
                )
            }
            Action::ClearLogs => {
                let request: BootRequest = object(body).await?;
                self.clear_logs(&request.expected_boot_id)
            }
            Action::ClearConnections | Action::ClearDnsCache => {
                let request: RuntimeRequest = object(body).await?;
                let boot = &request.expected_boot_id;
                let revision = request.expected_config_revision;
                if matches!(action, Action::ClearConnections) {
                    self.clear_connections(boot, revision)
                } else {
                    self.clear_dns_cache(boot, revision)
                }
            }
        }
    }

    pub fn close(&self, boot_id: &str, revision: u64, target: Close<'_>) -> Result<(), ApiError> {
        if matches!(target, Close::One("")) {
            return Err(invalid());
        }
        let mut state = self.state.lock();
        let boot = state.runtime(boot_id, revision)?;
        match target {
            Close::One(id) => {
                boot.manager.close_connection(id);
            }
            Close::All => {
                boot.manager.close_all();
            }
        }
        Ok(())
    }

    pub fn clear_connections(&self, boot_id: &str, revision: u64) -> Result<(), ApiError> {
        let mut state = self.state.lock();
        let boot = state.runtime(boot_id, revision)?;
        if let Some(connections) = &boot.data.as_ref().unwrap().connections {
            connections.lock().clear();
        }
        Ok(())
    }

    pub fn clear_dns_cache(&self, boot_id: &str, revision: u64) -> Result<(), ApiError> {
        let mut state = self.state.lock();
        let boot = state.runtime(boot_id, revision)?;
        boot.resolver.flush_cache();
        boot.resolver.reset_connections();
        Ok(())
    }

    pub fn clear_logs(&self, boot_id: &str) -> Result<(), ApiError> {
        let mut state = self.state.lock();
        state.boot(boot_id)?;
        state.logs.clear();
        Ok(())
    }
}
