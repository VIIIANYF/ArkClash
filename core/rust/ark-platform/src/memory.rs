#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ProcessMemory {
    pub pss_swap_bytes: u64,
    pub rss_bytes: u64,
}

// API 26 hidebug/hidebug_type.h 的 HiDebug_NativeMemInfo，单位为 KiB。
#[repr(C)]
#[derive(Default)]
struct NativeMemInfo {
    pss: u32,
    vss: u32,
    rss: u32,
    shared_dirty: u32,
    private_dirty: u32,
    shared_clean: u32,
    private_clean: u32,
}

impl NativeMemInfo {
    fn memory(&self) -> Option<ProcessMemory> {
        (self.pss != 0 || self.rss != 0).then_some(ProcessMemory {
            // API 26 的 pss 已包含 SwapPss，不能再次累加。
            pss_swap_bytes: u64::from(self.pss) * 1024,
            rss_bytes: u64::from(self.rss) * 1024,
        })
    }
}

// SAFETY: 与 API 26 hidebug/hidebug.h 的同步输出参数及返回值一致。
#[cfg(target_env = "ohos")]
type ReadNativeMemInfo = unsafe extern "C" fn(*mut NativeMemInfo);

#[cfg(target_env = "ohos")]
fn load_reader() -> Option<ReadNativeMemInfo> {
    // 不直接链接 HiDebug：其间接依赖 Ark 运行时，裸 hdc shell 无法装载。
    // SAFETY: 库名和符号名是静态 NUL 结尾字符串；成功时保留库引用直到进程退出。
    let handle = unsafe { libc::dlopen(c"libohhidebug.so".as_ptr(), libc::RTLD_LAZY) };
    if handle.is_null() {
        return None;
    }
    // SAFETY: handle 来自本次成功的 dlopen，期间没有释放。
    let reader = unsafe { libc::dlsym(handle, c"OH_HiDebug_GetAppNativeMemInfo".as_ptr()) };
    if reader.is_null() {
        // SAFETY: 未发布任何函数指针，只释放本次取得的库引用。
        unsafe { libc::dlclose(handle) };
        return None;
    }
    // SAFETY: 按 API 26 hidebug/hidebug.h 声明转换已解析的同名函数，句柄保持有效。
    Some(unsafe { std::mem::transmute::<*mut libc::c_void, ReadNativeMemInfo>(reader) })
}

/// 在工作线程读取当前 VPN 进程；系统库不可用或未提供读数时返回 None。
#[cfg(target_env = "ohos")]
pub fn read_process_memory() -> Option<ProcessMemory> {
    static READER: std::sync::LazyLock<Option<ReadNativeMemInfo>> =
        std::sync::LazyLock::new(load_reader);
    let reader = (*READER)?;
    let mut info = NativeMemInfo::default();
    // SAFETY: 同步调用写入完整的 HiDebug_NativeMemInfo，不留存该指针。
    unsafe { reader(&mut info) };
    info.memory()
}

/// 在完成大批分配和释放的线程调用。返回分配器是否接受请求，不代表 RSS 立即下降。
#[cfg(target_env = "ohos")]
pub fn release_memory() -> bool {
    // API 26 的 malloc.h 仅公开线程缓存回收，不提供 glibc 的 malloc_trim。
    const M_FLUSH_THREAD_CACHE: i32 = -1002;
    // SAFETY: 签名与 OHOS malloc.h 一致，仅传递两个整数。
    unsafe extern "C" {
        fn mallopt(param: i32, value: i32) -> i32;
    }
    // SAFETY: M_FLUSH_THREAD_CACHE 不使用第二个参数，无指针或所有权转移。
    unsafe { mallopt(M_FLUSH_THREAD_CACHE, 0) > 0 }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn absent_readings_are_distinct_from_rss_only_and_conversion_widens_first() {
        let mut info = NativeMemInfo::default();
        assert_eq!(info.memory(), None);
        info.rss = 4 * 1024 * 1024;
        assert_eq!(
            info.memory(),
            Some(ProcessMemory {
                pss_swap_bytes: 0,
                rss_bytes: 1 << 32
            })
        );
        info.pss = 123;
        assert_eq!(info.memory().unwrap().pss_swap_bytes, 123 * 1024);
    }
}
