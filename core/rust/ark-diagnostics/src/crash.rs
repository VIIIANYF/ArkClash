use std::backtrace::Backtrace;
use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::panic::PanicHookInfo;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, UNIX_EPOCH};

use ark_ctrl::ApiError;
use ark_ruletunnel::RuleTransport;
use axum::body::{Body, Bytes, to_bytes};
use axum::http::{Request, StatusCode, header};
use chrono::DateTime;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use tokio::io::AsyncReadExt;
use tokio::time::timeout;
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

use crate::now_ms;

const ARCHIVE_BYTES: u64 = 256 * 1024;
const ARCHIVES: usize = 3;
const CRASH_FILE: &str = "core-crash.txt";

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CrashHostBuild {
    pub app_version: String,
    pub os_api: u16,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct CrashHost {
    #[serde(flatten)]
    build: CrashHostBuild,
    incident_id: String,
    pid: u32,
    started_at: i64,
    abi: &'static str,
}

fn write_atomic(path: &Path, data: &[u8]) -> io::Result<()> {
    let temp = path.with_added_extension("tmp");
    let result = (|| {
        let mut file = File::options()
            .create(true)
            .truncate(true)
            .write(true)
            .mode(0o600)
            .open(&temp)?;
        file.write_all(data)?;
        drop(file);
        fs::rename(&temp, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(temp);
    }
    result
}

fn prune(directory: &Path) -> io::Result<()> {
    let mut files = Vec::new();
    for entry in fs::read_dir(directory)? {
        let entry = entry?;
        let name = entry.file_name();
        if let Some(ms) = name
            .to_str()
            .and_then(|name| name.strip_prefix("core-crash-"))
            .and_then(|name| name.strip_suffix(".txt"))
            .and_then(|stamp| stamp.parse::<u64>().ok())
        {
            files.push((ms, entry.path()));
        }
    }
    files.sort_unstable_by_key(|(ms, _)| *ms);
    for (_, old) in files.iter().take(files.len().saturating_sub(ARCHIVES)) {
        let _ = fs::remove_file(old);
        let _ = fs::remove_file(old.with_added_extension("host.json"));
    }
    Ok(())
}

fn archive(directory: &Path, current: &Path) -> io::Result<()> {
    let info = match current.metadata() {
        Ok(info) => info,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e),
    };
    if info.len() == 0 {
        return Ok(());
    }
    let ms = info
        .modified()?
        .duration_since(UNIX_EPOCH)
        .map_err(io::Error::other)?
        .as_millis();
    let archived = directory.join(format!("core-crash-{ms}.txt"));
    let mut data = Vec::with_capacity(info.len().min(ARCHIVE_BYTES) as usize);
    File::open(current)?
        .take(ARCHIVE_BYTES)
        .read_to_end(&mut data)?;
    let sidecar = archived.with_added_extension("host.json");
    // 同毫秒重启可能复用归档名，不能把新正文配给旧的 incidentId。
    remove_if_present(&sidecar)?;
    write_atomic(&archived, &data)?;
    let _ = fs::rename(current.with_added_extension("host.json"), sidecar);
    let _ = prune(directory);
    Ok(())
}

fn remove_if_present(path: &Path) -> io::Result<()> {
    match fs::remove_file(path) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
        result => result,
    }
}

/// 交给动态库入口安装的 panic 钩子，切换沙箱时不需要重装进程级钩子。
#[derive(Clone, Default)]
pub struct CrashOutput(Arc<Mutex<Option<File>>>);

impl CrashOutput {
    pub(crate) fn disarm(&self) {
        self.0.lock().take();
    }

    pub(crate) fn arm(&self, directory: &Path, build: Option<CrashHostBuild>) -> io::Result<()> {
        let path = directory.join(CRASH_FILE);
        archive(directory, &path)?;
        let sidecar = path.with_added_extension("host.json");
        remove_if_present(&sidecar)?;
        let file = File::options()
            .create(true)
            .truncate(true)
            .write(true)
            .mode(0o600)
            .open(path)?;
        *self.0.lock() = Some(file);
        if let Some(build) =
            build.filter(|b| !b.app_version.is_empty() && (1..=255).contains(&b.os_api))
        {
            let host = CrashHost {
                build,
                incident_id: Uuid::new_v4().to_string(),
                pid: std::process::id(),
                started_at: now_ms(),
                abi: if cfg!(target_arch = "x86_64") {
                    "x86_64"
                } else {
                    "arm64-v8a"
                },
            };
            write_atomic(&sidecar, &serde_json::to_vec(&host)?)?;
        }
        Ok(())
    }

    /// 不等待其他崩溃线程、事件记录锁或异步运行时。原始 panic 载荷可能包含密钥，不直接格式化。
    pub fn record_panic(&self, info: &PanicHookInfo<'_>) {
        if let Some(mut output) = self.0.try_lock()
            && let Some(file) = output.as_mut()
        {
            let _ = write!(file, "panic: ");
            if let Some(message) = info.payload_as_str() {
                let _ = write!(file, "{}", crate::logs::sanitize_log_text(message));
            }
            if let Some(location) = info.location() {
                let _ = write!(file, " at {location}");
            }
            let _ = writeln!(file, "\n{}", Backtrace::force_capture());
        }
    }
}

#[cfg(debug_assertions)]
pub(crate) fn take_crash_marker(home: &Path) -> Option<&'static str> {
    let path = home.join("debug-crash");
    let mut text = String::new();
    File::open(&path)
        .ok()?
        .take(64)
        .read_to_string(&mut text)
        .ok()?;
    fs::remove_file(path).ok()?;
    Some(if text.trim() == "abort" {
        "abort"
    } else {
        "panic"
    })
}

#[cfg(debug_assertions)]
pub(crate) fn schedule_crash(mode: &'static str) {
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_secs(3));
        if mode != "abort" {
            // 子线程 panic 默认只结束线程；先让钩子记录栈，再模拟宿主终止。
            let _ = std::panic::catch_unwind(|| panic!("arkclash crash test"));
        }
        std::process::abort();
    });
}

pub const MUNIN_REPORT_LIMIT: usize = 64 << 10;
const REPLY_LIMIT: usize = 4096;
const REPORT_URL: &str = "https://munin.rua.plus/v1/projects/arkclash/reports";
const TEST_URL: &str = "https://munin.rua.plus/v1/projects/arkclash-test/reports";

// 只做类型与字段白名单校验。按原字节转发，让重试与 UI 保存的事件完全一致。
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Report {
    schema_version: i64,
    event_id: String,
    occurred_at: String,
    incident_id: Option<String>,
    kind: Option<String>,
    source: Option<String>,
    process: Option<String>,
    build: Option<Build>,
    signal: Option<Signal>,
    #[serde(deserialize_with = "read_frames")]
    frames: (),
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Build {
    app_version: Option<String>,
    abi: Option<String>,
    os_api: Option<u16>,
    release_id: Option<String>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Signal {
    number: Option<u8>,
    code: Option<i32>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Frame {
    r#type: Option<String>,
    module: Option<String>,
    relative_pc: Option<String>,
    elf_build_id: Option<String>,
    line: Option<u32>,
    column: Option<u32>,
    function: Option<String>,
    file: Option<String>,
}

#[derive(Serialize)]
pub struct MuninReply {
    pub status: u16,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub retry_after: String,
    pub body: String,
}

// 限制解码过程本身；64 KiB 的请求可以塞下两万多个空对象。
fn read_frames<'de, D: serde::Deserializer<'de>>(deserializer: D) -> Result<(), D::Error> {
    struct Frames;

    impl<'de> serde::de::Visitor<'de> for Frames {
        type Value = ();

        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("最多 64 帧")
        }

        fn visit_seq<A: serde::de::SeqAccess<'de>>(self, mut seq: A) -> Result<(), A::Error> {
            for _ in 0..64 {
                if seq.next_element::<Frame>()?.is_none() {
                    return Ok(());
                }
            }
            if seq.next_element::<serde::de::IgnoredAny>()?.is_some() {
                return Err(serde::de::Error::invalid_length(65, &self));
            }
            Ok(())
        }
    }

    deserializer.deserialize_seq(Frames)
}

fn disabled() -> ApiError {
    ApiError::new(StatusCode::FORBIDDEN, "munin_disabled")
}

fn failed() -> ApiError {
    ApiError::new(StatusCode::SERVICE_UNAVAILABLE, "munin_request_failed")
}

fn validate(body: &[u8], since: i64) -> Result<(), ApiError> {
    let invalid = || ApiError::new(StatusCode::BAD_REQUEST, "munin_invalid_report");
    if body.len() > MUNIN_REPORT_LIMIT {
        return Err(invalid());
    }
    let report: Report = serde_json::from_slice(body).map_err(|_| invalid())?;
    if report.schema_version != 1 || report.event_id.is_empty() {
        return Err(invalid());
    }
    let at = DateTime::parse_from_rfc3339(&report.occurred_at).map_err(|_| invalid())?;
    if at.timestamp() == -62_135_596_800 && at.timestamp_subsec_nanos() == 0 {
        // Go 的 time.Time{} 是公元元年首日零点，不能视作有时间戳的旧报告。
        return Err(invalid());
    }
    if at.timestamp_millis() < since {
        return Err(disabled());
    }
    Ok(())
}

/// 一个宿主只创建一份；授权与测试项目分别绑定，转发代次随请求传入。
pub struct MuninRelay {
    consent: PathBuf,
    target: &'static str,
    busy: tokio::sync::Mutex<()>,
}

impl MuninRelay {
    pub fn new(home: impl AsRef<Path>, test_project: bool) -> Self {
        let (marker, target) = if test_project {
            ("munin-test-since", TEST_URL)
        } else {
            ("munin-since", REPORT_URL)
        };
        Self {
            consent: home.as_ref().join(marker),
            target,
            busy: tokio::sync::Mutex::new(()),
        }
    }

    async fn consent_since(&self) -> Option<i64> {
        let file = tokio::fs::File::open(&self.consent).await.ok()?;
        let mut text = String::new();
        if file.take(33).read_to_string(&mut text).await.ok()? > 32 {
            return None;
        }
        let text = text.trim();
        let ms = text.parse::<i64>().ok()?;
        (text.len() == 13 && (1_000_000_000_000..=now_ms()).contains(&ms)).then_some(ms)
    }

    /// 未连接传 None。令牌由请求断开、用户撤回授权和路由退休共同取消。
    pub async fn send(
        &self,
        route: Option<&RuleTransport<'_>>,
        body: Bytes,
        cancel: &CancellationToken,
    ) -> Result<MuninReply, ApiError> {
        let request = async {
            let since = self.consent_since().await.ok_or_else(disabled)?;
            let route = route.ok_or_else(|| {
                ApiError::new(StatusCode::SERVICE_UNAVAILABLE, "munin_route_unavailable")
            })?;
            validate(&body, since)?;
            let _slot = self
                .busy
                .try_lock()
                .map_err(|_| ApiError::new(StatusCode::TOO_MANY_REQUESTS, "munin_busy"))?;
            let owned = cancel.child_token();
            let _guard = owned.clone().drop_guard();
            timeout(Duration::from_secs(5), async {
                if self.consent_since().await != Some(since) {
                    return Err(disabled());
                }
                post(route, self.target, body, &owned).await
            })
            .await
            .map_err(|_| failed())?
        };
        cancel
            .run_until_cancelled(request)
            .await
            .ok_or_else(failed)?
    }
}

async fn post(
    route: &RuleTransport<'_>,
    target: &str,
    body: Bytes,
    cancel: &CancellationToken,
) -> Result<MuninReply, ApiError> {
    let request = Request::post(target)
        .header(header::CONTENT_TYPE, "application/json")
        .header(header::ACCEPT, "application/json")
        .body(Body::from(body))
        .map_err(|_| failed())?;
    let response = route.request(request, cancel).await.map_err(|_| failed())?;
    let status = response.status().as_u16();
    let retry_after = response
        .headers()
        .get(header::RETRY_AFTER)
        .and_then(|value| value.to_str().ok())
        .unwrap_or_default()
        .to_owned();
    let data = to_bytes(Body::new(response.into_body()), REPLY_LIMIT)
        .await
        .map_err(|_| failed())?;
    let body = String::from_utf8_lossy(&data).into_owned();
    Ok(MuninReply {
        status,
        retry_after,
        body,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(debug_assertions)]
    #[test]
    fn debug_marker_must_be_consumed_before_triggering() {
        let home = tempfile::tempdir().unwrap();
        let path = home.path().join("debug-crash");
        for (input, mode) in [("abort\n", "abort"), ("panic", "panic")] {
            fs::write(&path, input).unwrap();
            assert_eq!(take_crash_marker(home.path()), Some(mode));
            assert_eq!(take_crash_marker(home.path()), None);
        }
    }

    #[cfg(not(target_env = "ohos"))]
    #[tokio::test]
    async fn post_exposes_retry_after_but_never_follows_a_redirect() {
        use mahoro_core::{config::parse_and_validate, stats::ConnectionManager, tunnel::Tunnel};
        use tokio::io::AsyncWriteExt;
        use tokio::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}/reports", listener.local_addr().unwrap());
        let cfg = parse_and_validate(b"mode: rule\nfind-process-mode: 'off'\nrules: ['IP-CIDR,127.0.0.0/8,DIRECT,no-resolve','MATCH,REJECT']").unwrap();
        let tunnel = Tunnel::from_validated_config(&cfg, None, ConnectionManager::new()).unwrap();
        let route = RuleTransport::new(&tunnel, &cfg.raw, || true);
        let token = CancellationToken::new();
        let server = async {
            let (mut peer, _) = listener.accept().await.unwrap();
            let mut head = Vec::new();
            while !head.ends_with(b"\r\n\r\n") {
                assert!(head.len() < 2048);
                head.push(peer.read_u8().await.unwrap());
            }
            let head = String::from_utf8(head).unwrap().to_ascii_lowercase();
            assert!(head.starts_with("post /reports http/1.1\r\n"));
            assert!(head.contains("content-type: application/json\r\n"));
            assert!(!head.contains("authorization"));
            let mut received = [0; 2];
            peer.read_exact(&mut received).await.unwrap();
            assert_eq!(&received, b"{}");
            peer.write_all(b"HTTP/1.1 307 Temporary Redirect\r\nLocation: /next\r\nRetry-After: 31\r\nContent-Length: 2\r\n\r\nok").await.unwrap();
        };
        let client = post(&route, &url, Bytes::from_static(b"{}"), &token);
        let (_, reply) = timeout(Duration::from_secs(3), async {
            tokio::join!(server, client)
        })
        .await
        .unwrap();
        let reply = reply.unwrap();
        assert_eq!(reply.status, 307);
        assert_eq!(reply.retry_after, "31");
        assert_eq!(reply.body, "ok");
        assert_eq!(tunnel.rules_info()[0].hit_count, 1);
    }
}
