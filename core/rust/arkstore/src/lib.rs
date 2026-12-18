use std::ffi::{CStr, CString, c_char};
use std::panic::catch_unwind;
use std::path::Path;

use ark_backup_core::dav::{DavSettings, dav, workspace_archive};
use ark_backup_core::error::{StoreError, StoreResult};
use ark_backup_core::store::RestoreResult;
use ark_backup_core::{archive, exchange, store};
use serde::{Deserialize, Serialize};

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
pub struct Request {
    pub action: String,
    pub home: String,
    pub work: String,
    pub all: bool,
    pub replace: bool,
    pub revision: String,
    pub dav: DavSettings,
}

#[derive(Debug, Default, Serialize)]
pub struct Response {
    #[serde(skip_serializing_if = "String::is_empty")]
    pub revision: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub error: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub plan: Option<RestoreResult>,
}

pub fn execute(req: &Request) -> StoreResult<Response> {
    let archive_path = workspace_archive(&req.home, &req.work)?;
    let root = archive_path.parent().ok_or(StoreError::Io)?;
    let previous = root.join("previous");
    let imported = root.join("imported");
    let target = root.join("next");
    let home = Path::new(&req.home);

    match req.action.as_str() {
        "snapshot" => {
            let rev = store::snapshot(home, &previous, req.all)?;
            Ok(Response {
                revision: rev,
                ..Response::default()
            })
        }
        "pack" => {
            archive::pack(&previous, &archive_path, &req.revision)?;
            Ok(Response::default())
        }
        "unpack" => {
            archive::unpack(&archive_path, &imported)?;
            Ok(Response::default())
        }
        "plan" => {
            let plan_res = store::plan(&previous, &imported, &target, req.all, req.replace)?;
            Ok(Response {
                plan: Some(plan_res),
                ..Response::default()
            })
        }
        "seal" => {
            store::seal(&target, &req.revision)?;
            Ok(Response::default())
        }
        "prepare" => {
            store::prepare_commit(home, &previous, &root.join("fresh"))?;
            Ok(Response::default())
        }
        "commit" => {
            exchange::commit(home, &target)?;
            Ok(Response::default())
        }
        "probe" | "upload" | "download" => {
            dav(&req.dav, &req.action, &archive_path)?;
            Ok(Response::default())
        }
        _ => Err(StoreError::Io),
    }
}

pub fn run_json(raw: &str) -> String {
    let out = match serde_json::from_str::<Request>(raw) {
        Err(_) => Response {
            error: StoreError::Invalid.to_user_error(),
            ..Response::default()
        },
        Ok(req) => match execute(&req) {
            Ok(resp) => resp,
            Err(err) => Response {
                error: err.to_user_error(),
                ..Response::default()
            },
        },
    };
    serde_json::to_string(&out).unwrap_or_else(|_| r#"{"error":"backup_io"}"#.to_string())
}

/// C ABI 入口，与 `entry/src/main/cpp/backup_init.cpp` 的 `dlopen`/`dlsym("ArkStoreRun")` 对齐。
/// 返回的字符串必须由调用方通过 `ArkStoreFree` 释放。
///
/// # Safety
/// `raw` 若非空，必须指向有效的 NUL 结尾 UTF-8 C 字符串。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ArkStoreRun(raw: *const c_char) -> *mut c_char {
    let json = catch_unwind(|| {
        if raw.is_null() {
            return r#"{"error":"backup_invalid"}"#.to_string();
        }
        // SAFETY: 调用方保证 raw 指向合法 NUL 结尾 C 字符串。
        let bytes = unsafe { CStr::from_ptr(raw) }.to_bytes();
        match std::str::from_utf8(bytes) {
            Ok(s) => run_json(s),
            Err(_) => r#"{"error":"backup_invalid"}"#.to_string(),
        }
    })
    .unwrap_or_else(|_| r#"{"error":"backup_io"}"#.to_string());

    let sanitized = json.replace('\0', "");
    CString::new(sanitized)
        .unwrap_or_else(|_| CString::new(r#"{"error":"backup_io"}"#).expect("static literal"))
        .into_raw()
}

/// 释放 `ArkStoreRun` 返回的 C 字符串；传入 NULL 安全忽略。
///
/// # Safety
/// `raw` 必须为空指针或由 `ArkStoreRun` 返回且尚未释放的指针。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ArkStoreFree(raw: *mut c_char) {
    if raw.is_null() {
        return;
    }
    // SAFETY: raw 来自 ArkStoreRun 的 CString::into_raw，此处仅回收一次。
    let _ = unsafe { CString::from_raw(raw) };
}
