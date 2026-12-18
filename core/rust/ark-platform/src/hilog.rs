use std::ffi::CString;

// API 26 hilog/log.h 的 LogLevel。
#[cfg(target_env = "ohos")]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(i32)]
pub enum HilogLevel {
    Debug = 3,
    Info = 4,
    Warning = 5,
    Error = 6,
}

fn redacted_message(
    template: &'static str,
    routes_enabled: bool,
    redact: impl FnOnce() -> Option<String>,
) -> Option<CString> {
    match template {
        "[ArkClash] core started"
        | "[ArkClash] reloaded profile %s"
        | "[ArkClash] core stopped with pending VPN resources: %s"
        | "[ArkClash] external controller port unavailable" => {}
        "[%s] %s --> %s using DIRECT"
        | "[%s] %s --> %s using GLOBAL"
        | "[%s] %s --> %s using %s"
        | "[%s] %s --> %s match %s using %s"
        | "[%s] %s --> %s doesn't match any rule using %s"
            if routes_enabled => {}
        _ => return None,
    }
    let message = redact()?;
    if message.trim().is_empty() || message.contains(['\r', '\n']) {
        return None;
    }
    CString::new(message).ok()
}

/// 在日志消费端传入原始静态模板和全量脱敏回调，不受日志页脱敏开关影响。
/// routes_enabled 仅在允许 INFO 日志时打开。过滤、脱敏失败或写入失败均返回 false。
#[cfg(target_env = "ohos")]
pub fn write_hilog(
    level: HilogLevel,
    template: &'static str,
    routes_enabled: bool,
    redact: impl FnOnce() -> Option<String>,
) -> bool {
    const LOG_APP: i32 = 0;
    const DOMAIN: u32 = 0x0A11;
    // SAFETY: 函数及枚举布局遵循 API 26 hilog/log.h。
    #[link(name = "hilog_ndk.z")]
    unsafe extern "C" {
        fn OH_LOG_Print(
            log_type: i32,
            level: HilogLevel,
            domain: u32,
            tag: *const libc::c_char,
            format: *const libc::c_char,
            ...
        ) -> i32;
    }
    let Some(message) = redacted_message(template, routes_enabled, redact) else {
        return false;
    };
    // SAFETY: 格式串固定，唯一可变参数为调用期间有效的 NUL 结尾脱敏文本。
    unsafe {
        OH_LOG_Print(
            LOG_APP,
            level,
            DOMAIN,
            c"ArkClashCore".as_ptr(),
            c"%{public}s".as_ptr(),
            message.as_ptr(),
        ) >= 0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unknown_and_disabled_templates_never_read_payloads() {
        for (template, routes) in [
            ("{}", true),
            ("[ArkClash] core started %s", true),
            ("[%s] %s --> %s using DIRECT", false),
        ] {
            assert!(redacted_message(template, routes, || panic!("不应调用脱敏器")).is_none());
        }
    }

    #[test]
    fn malformed_or_missing_redactions_do_not_fall_back_to_payload() {
        let template = "[ArkClash] reloaded profile %s";
        for message in [
            None,
            Some("  "),
            Some("text\0secret"),
            Some("line\nsecond"),
            Some("line\rsecond"),
        ] {
            assert!(redacted_message(template, false, || message.map(str::to_owned)).is_none());
        }
        let message = redacted_message("[%s] %s --> %s using %s", true, || {
            Some("[TCP] masked 100%".into())
        });
        assert_eq!(message.as_deref(), Some(c"[TCP] masked 100%"));
    }
}
