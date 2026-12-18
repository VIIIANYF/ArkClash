#![forbid(unsafe_code)]

use std::sync::Arc;

use axum::Router;
use mahoro_api::{ConfigChange, ConfigRuntime, Controller, RunningConfig};
use mahoro_core::config::RawConfig;
use mahoro_outbound::adapter::BoxFuture;

struct Embedded<F>(F);

impl<F: Fn() -> RunningConfig + Send + Sync> ConfigRuntime for Embedded<F> {
    fn current(&self) -> RunningConfig {
        (self.0)()
    }

    fn apply(&self, _: ConfigChange) -> BoxFuture<'_, Result<(), String>> {
        // 即使上游增加写路由，也不能绕过 ArkClash 的覆写和热切换事务。
        Box::pin(async { Err("embedded configuration is read-only".into()) })
    }
}

/// 内部 controller 的标准路由。鉴权和公开挂载点只取自宿主，不继承订阅的面板配置。
/// Mahoro 的鉴权只覆盖它自己的路由，另行合并的路由必须独立鉴权。
pub fn internal_router(
    secret: &str,
    current: impl Fn() -> RunningConfig + Send + Sync + 'static,
) -> Result<Router, &'static str> {
    if secret.trim().is_empty() {
        return Err("missing controller secret");
    }
    let policy = RawConfig {
        secret: secret.to_owned(),
        ..Default::default()
    };
    Ok(Controller::new(Arc::new(Embedded(current)))
        .with_embed_mode(true)
        .router_with_config(&policy))
}
