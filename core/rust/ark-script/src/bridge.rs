use std::ffi::{c_char, c_int, c_void};
use std::ptr::NonNull;
use std::time::Duration;

use super::ScriptError;

// 对应 internal/script/bridge.h 的 ScriptResult。错误或超时也可能已分配 data。
#[repr(C)]
struct ScriptResult {
    data: *mut c_char,
    size: usize,
    line: c_int,
    column: c_int,
    status: c_int,
}

unsafe extern "C" {
    fn script_cancel_new() -> *mut c_void;
    fn script_cancel_set(cancel: *mut c_void);
    fn script_evaluate(
        source: *const c_char,
        source_len: usize,
        input: *const c_char,
        input_len: usize,
        cancel: *mut c_void,
        timeout_ms: c_int,
    ) -> ScriptResult;
}

impl Drop for ScriptResult {
    fn drop(&mut self) {
        // SAFETY: data 为空或由 bridge.c 的 malloc 分配且仅由本对象持有。
        unsafe { libc::free(self.data.cast()) };
    }
}

pub(super) struct Interrupt(NonNull<c_void>);

// SAFETY: ScriptCancel 只含 C11 atomic_bool，不绑定创建线程，最后一个持有者负责释放。
unsafe impl Send for Interrupt {}
// SAFETY: 跨线程仅调用原子存储与读取，JSRuntime 从不跨线程传递。
unsafe impl Sync for Interrupt {}

impl Interrupt {
    pub(super) fn new() -> Result<Self, ScriptError> {
        // SAFETY: 构造函数无前置条件，分配失败返回 NULL。
        NonNull::new(unsafe { script_cancel_new() })
            .map(Self)
            .ok_or_else(|| ScriptError::new("memory"))
    }

    pub(super) fn cancel(&self) {
        // SAFETY: 共享引用保证原子标记在本次调用期间存活。
        unsafe { script_cancel_set(self.0.as_ptr()) };
    }
}

impl Drop for Interrupt {
    fn drop(&mut self) {
        // SAFETY: 原子标记由 malloc 分配，执行者与取消方均释放引用后才到这里。
        unsafe { libc::free(self.0.as_ptr()) };
    }
}

pub(super) fn run(
    mut source: Vec<u8>,
    mut input: Vec<u8>,
    interrupt: &Interrupt,
    timeout: Duration,
) -> Result<Vec<u8>, ScriptError> {
    // QuickJS 按显式长度读取，末尾仍需额外的 NUL。不要为 64 MiB 配置扩容一倍。
    for buffer in [&mut source, &mut input] {
        buffer
            .try_reserve_exact(1)
            .map_err(|_| ScriptError::new("memory"))?;
        buffer.push(0);
    }
    // SAFETY: 两个缓冲区都以 NUL 结尾且不计入长度，三个借用均覆盖整个同步调用。
    let result = unsafe {
        script_evaluate(
            source.as_ptr().cast(),
            source.len() - 1,
            input.as_ptr().cast(),
            input.len() - 1,
            interrupt.0.as_ptr(),
            timeout.as_millis() as c_int,
        )
    };
    let code = match result.status {
        0 => {
            // SAFETY: 成功时 C 桥持有非空指针，指向 size 字节的 JSON，在 result 析构前可读。
            let output =
                unsafe { std::slice::from_raw_parts(result.data.cast::<u8>(), result.size) };
            // 对象的 toJSON 可能把结果替换成数组或标量。
            if !output.starts_with(b"{") {
                return Err(ScriptError::new("return"));
            }
            input.clear();
            input
                .try_reserve_exact(output.len())
                .map_err(|_| ScriptError::new("memory"))?;
            input.extend_from_slice(output);
            return Ok(input);
        }
        1 => {
            input.pop();
            return Ok(input);
        }
        2 => "syntax",
        3 => "entry",
        4 => "execution",
        5 => "rejection",
        6 => "pending",
        7 => "return",
        8 => "size",
        9 => "timeout",
        10 => "canceled",
        11 => "memory",
        12 => "input",
        13 => "stack",
        _ => unreachable!("invalid script bridge status"),
    };
    Err(ScriptError {
        code,
        line: result.line,
        column: result.column,
    })
}
