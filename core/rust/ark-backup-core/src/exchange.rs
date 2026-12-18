use std::path::Path;

use crate::error::StoreResult;

/// 原子切换 `<home>/profiles` 与 `target` 目录（仅 Linux/OHOS 支持 `RENAME_EXCHANGE`）。
#[cfg(target_os = "linux")]
pub fn commit(home: &Path, target: &Path) -> StoreResult<()> {
    use std::ffi::CString;
    use std::io;
    use std::os::unix::ffi::OsStrExt;

    use crate::error::StoreError;

    // Linux 内核 ABI 常量：linux/fs.h 中的 RENAME_EXCHANGE = (1 << 1)。
    const RENAME_EXCHANGE: libc::c_uint = 2;

    let live = home.join("profiles");
    let live_c = CString::new(live.as_os_str().as_bytes()).map_err(|_| StoreError::Invalid)?;
    let target_c = CString::new(target.as_os_str().as_bytes()).map_err(|_| StoreError::Invalid)?;

    // SAFETY: live_c 与 target_c 为合法 NUL 结尾路径指针，AT_FDCWD 与 RENAME_EXCHANGE 符合 Linux renameat2 约定。
    let rc = unsafe {
        libc::syscall(
            libc::SYS_renameat2,
            libc::AT_FDCWD,
            live_c.as_ptr(),
            libc::AT_FDCWD,
            target_c.as_ptr(),
            RENAME_EXCHANGE,
        )
    };
    if rc != 0 {
        return Err(StoreError::os("rename", io::Error::last_os_error()));
    }
    sync_dir(home);
    if let Some(parent) = target.parent() {
        sync_dir(parent);
    }
    Ok(())
}

#[cfg(target_os = "linux")]
fn sync_dir(path: &Path) {
    if let Ok(dir) = std::fs::File::open(path) {
        let _ = dir.sync_all();
    }
}

#[cfg(not(target_os = "linux"))]
pub fn commit(_home: &Path, _target: &Path) -> StoreResult<()> {
    Err(crate::error::StoreError::Io)
}
