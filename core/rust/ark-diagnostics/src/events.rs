use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::{self, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::thread;
use std::time::Duration;

use parking_lot::Mutex;
use serde::Serialize;
use serde_json::Value;
use tokio::sync::mpsc;
use tokio::task::spawn_blocking;

use crate::crash::{CrashHostBuild, CrashOutput};
use crate::logs::{LogLevel, RawLog, Registration, describe_record, sanitize_event_field};
use crate::now_ms;

const FILE_LIMIT: u64 = 64 * 1024;
const WINDOW_LIMIT: usize = 32;

#[derive(Default)]
pub struct EventFields {
    pub duration: Duration,
    pub message: String,
    pub values: BTreeMap<&'static str, Value>,
}

// 与 shared/EventLog.ets 共用行格式；清空由 UI 写 cleared-at，不能删除正在写入的文件。
#[derive(Serialize)]
struct EventLine<'a> {
    t: i64,
    src: &'static str,
    lv: &'static str,
    ev: &'static str,
    #[serde(skip_serializing_if = "str::is_empty")]
    run: &'a str,
    pid: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    ms: Option<u128>,
    #[serde(skip_serializing_if = "String::is_empty")]
    msg: String,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    kv: BTreeMap<&'static str, Value>,
}

#[derive(Default)]
struct Writer {
    home: PathBuf,
    run: String,
    file: Option<(File, u64)>,
}

fn ensure_directory(home: &Path) -> io::Result<()> {
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(home.join("logs"))
}

impl Writer {
    fn bind(
        &mut self,
        home: PathBuf,
        run: String,
        build: Option<CrashHostBuild>,
        crash: &CrashOutput,
    ) {
        self.run = run;
        if self.home == home {
            return;
        }
        self.file = None;
        self.home = home;
        crash.disarm();
        if self.home.as_os_str().is_empty() {
            return;
        }
        if ensure_directory(&self.home).is_ok() {
            let _ = crash.arm(&self.home.join("logs"), build);
        }
        #[cfg(debug_assertions)]
        if let Some(mode) = crate::crash::take_crash_marker(&self.home) {
            self.record(
                LogLevel::Warning,
                "core_crash_test",
                EventFields {
                    values: BTreeMap::from([("mode", Value::from(mode))]),
                    ..EventFields::default()
                },
            );
            crate::crash::schedule_crash(mode);
        }
    }

    fn record(&mut self, level: LogLevel, event: &'static str, mut fields: EventFields) {
        if self.home.as_os_str().is_empty() {
            return;
        }
        let home = self.home.to_str().unwrap_or_default();
        fields.values.retain(|key, value| {
            if crate::logs::is_credential_key(key) {
                return false;
            }
            match value {
                Value::String(text) => {
                    *text = sanitize_event_field(text, home, 120);
                    true
                }
                Value::Bool(_) => true,
                Value::Number(n) => n.is_i64() || n.is_u64(),
                _ => false,
            }
        });
        let line = EventLine {
            t: now_ms(),
            src: "core",
            lv: level.as_str(),
            ev: event,
            run: &self.run,
            pid: std::process::id(),
            ms: (!fields.duration.is_zero()).then_some(fields.duration.as_millis()),
            msg: sanitize_event_field(&fields.message, home, 256),
            kv: fields.values,
        };
        if let Ok(mut data) = serde_json::to_vec(&line) {
            data.push(b'\n');
            if self.append(&data).is_err() {
                self.file = None;
            }
        }
    }

    fn append(&mut self, data: &[u8]) -> io::Result<()> {
        if self.file.is_none() {
            ensure_directory(&self.home)?;
            let file = File::options()
                .append(true)
                .create(true)
                .mode(0o600)
                .open(self.home.join("logs/core.jsonl"))?;
            let size = file.metadata()?.len();
            self.file = Some((file, size));
        }
        let (file, size) = self.file.as_mut().unwrap();
        file.write_all(data)?;
        *size += data.len() as u64;
        if *size >= FILE_LIMIT {
            self.file = None;
            fs::rename(
                self.home.join("logs/core.jsonl"),
                self.home.join("logs/core.jsonl.1"),
            )?;
        }
        Ok(())
    }
}

/// 写盘失败不改变启动、热切换或退出结果。绑定和记录返回时已完成本次写入，不做 fsync。
#[derive(Clone, Default)]
pub struct EventLog {
    writer: Arc<Mutex<Writer>>,
    crash: CrashOutput,
}

impl EventLog {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn crash_output(&self) -> CrashOutput {
        self.crash.clone()
    }

    pub async fn bind(&self, home: impl AsRef<Path>, run: &str, build: Option<CrashHostBuild>) {
        let home = home.as_ref().to_owned();
        let run = crate::logs::plain_log_text(run, 32);
        let this = self.clone();
        let _ = spawn_blocking(move || {
            this.writer.lock().bind(home, run, build, &this.crash);
        })
        .await;
    }

    pub async fn record(&self, level: LogLevel, event: &'static str, fields: EventFields) {
        let writer = self.writer.clone();
        let _ = spawn_blocking(move || writer.lock().record(level, event, fields)).await;
    }

    /// 启动与热切换各开独立窗口，不依赖日志页捕获开关和当前最低日志等级。
    #[must_use]
    pub fn capture_warnings(&self, event: &'static str) -> WarningWindow {
        let writer = self.writer.clone();
        let (tx, mut rx) = mpsc::channel::<RawLog>(WINDOW_LIMIT);
        let worker = thread::spawn(move || {
            while let Some(item) = rx.blocking_recv() {
                let text = describe_record(item.template, &item.message, false);
                let mut message = text.message;
                if !text.detail.is_empty() && !message.contains(&text.detail) {
                    message.push_str(": ");
                    message.push_str(&text.detail);
                }
                writer.lock().record(
                    item.level,
                    event,
                    EventFields {
                        message,
                        ..EventFields::default()
                    },
                );
            }
        });
        let remaining = AtomicUsize::new(WINDOW_LIMIT);
        let registration = Registration::new(
            LogLevel::Warning,
            Arc::new(move |item| {
                if remaining
                    .try_update(Ordering::Relaxed, Ordering::Relaxed, |n| n.checked_sub(1))
                    .is_ok()
                {
                    let _ = tx.try_send(item.into());
                }
            }),
        );
        WarningWindow {
            registration,
            worker,
        }
    }
}

pub struct WarningWindow {
    registration: Registration,
    worker: thread::JoinHandle<()>,
}

impl WarningWindow {
    /// 先撤销钩子，再等已入队的告警落盘。直接丢弃也会撤钩，但不等待落盘。
    pub async fn finish(self) {
        drop(self.registration);
        let _ = spawn_blocking(move || self.worker.join()).await;
    }
}
