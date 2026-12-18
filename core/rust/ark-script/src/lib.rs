//! 每次运行使用独立的 QuickJS 上下文，不安装系统、文件或网络模块。

use std::fmt;
use std::sync::Arc;
use std::time::Duration;

use tokio::sync::Semaphore;
use tokio_util::sync::CancellationToken;

mod bridge;

pub const SOURCE_LIMIT: usize = 4 << 20;
pub const CONFIG_LIMIT: usize = 64 << 20;
pub const TIMEOUT: Duration = Duration::from_secs(10);

// 单个运行时可申请 256 MiB。只有原生执行真正结束，下一次请求才可开始。
static SLOT: Semaphore = Semaphore::const_new(1);

#[derive(Debug, PartialEq, Eq)]
pub struct ScriptError {
    pub code: &'static str,
    pub line: i32,
    pub column: i32,
}

impl ScriptError {
    fn new(code: &'static str) -> Self {
        Self {
            code,
            line: 0,
            column: 0,
        }
    }
}

impl fmt::Display for ScriptError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "script_{}", self.code)?;
        if self.line > 0 {
            write!(f, ":{}:{}", self.line, self.column)?;
        }
        Ok(())
    }
}

impl std::error::Error for ScriptError {}

struct InterruptOnDrop(Arc<bridge::Interrupt>);

impl Drop for InterruptOnDrop {
    fn drop(&mut self) {
        self.0.cancel();
    }
}

/// 执行 main(config)。返回 null 或 undefined 时保留输入原文；取消会等待原生任务退出。
pub async fn evaluate(
    source: String,
    input: Vec<u8>,
    cancel: &CancellationToken,
) -> Result<Vec<u8>, ScriptError> {
    evaluate_with_timeout(source, input, cancel, TIMEOUT).await
}

async fn evaluate_with_timeout(
    source: String,
    input: Vec<u8>,
    cancel: &CancellationToken,
    timeout: Duration,
) -> Result<Vec<u8>, ScriptError> {
    if source.len() > SOURCE_LIMIT || input.len() > CONFIG_LIMIT {
        return Err(ScriptError::new("size"));
    }
    let permit = tokio::select! {
        biased;
        _ = cancel.cancelled() => return Err(ScriptError::new("canceled")),
        acquired = SLOT.acquire() => acquired.expect("script semaphore is never closed"),
    };
    let interrupt = Arc::new(bridge::Interrupt::new()?);
    let guard = InterruptOnDrop(Arc::clone(&interrupt));
    let mut task = tokio::task::spawn_blocking(move || {
        let _permit = permit;
        bridge::run(source.into_bytes(), input, &interrupt, timeout)
    });
    tokio::select! {
        biased;
        _ = cancel.cancelled() => {
            drop(guard);
            let _ = task.await;
            Err(ScriptError::new("canceled"))
        }
        result = &mut task => result.map_err(|_| ScriptError::new("execution"))?,
    }
}

#[cfg(test)]
mod tests;
