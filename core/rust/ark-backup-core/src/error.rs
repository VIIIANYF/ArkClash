use std::io;

/// 独立备份库错误类型，错误码与原 Go `internal/backup` 及 `cmd/backupstore` 保持一致。
#[derive(Debug)]
pub enum StoreError {
    Invalid,
    Version,
    Limit,
    Changed,
    Io,
    OsIo {
        op: Option<&'static str>,
        err: io::Error,
    },
    DavSettings,
    DavResponse,
    DavNetwork,
    DavHttp(u16),
}

impl StoreError {
    pub fn os(op: &'static str, err: io::Error) -> Self {
        Self::OsIo { op: Some(op), err }
    }

    pub fn os_raw(err: io::Error) -> Self {
        Self::OsIo { op: None, err }
    }

    /// 映射为 C ABI 响应中的用户错误码（对应原 `cmd/backupstore/main.go:userError`）。
    pub fn to_user_error(&self) -> String {
        match self {
            Self::Invalid => "backup_invalid".to_string(),
            Self::Version => "backup_version".to_string(),
            Self::Limit => "backup_limit".to_string(),
            Self::Changed => "backup_changed".to_string(),
            Self::Io => "backup_io".to_string(),
            Self::OsIo { op, err } => {
                if let Some(errno) = err.raw_os_error() {
                    if let Some(op_name) = op {
                        format!("backup_io_{op_name}_{errno}")
                    } else {
                        format!("backup_io_{errno}")
                    }
                } else {
                    "backup_io".to_string()
                }
            }
            Self::DavSettings => "backup_dav_settings".to_string(),
            Self::DavResponse => "backup_dav_response".to_string(),
            Self::DavNetwork => "backup_dav_network".to_string(),
            Self::DavHttp(code) => format!("backup_dav_http_{code}"),
        }
    }
}

pub type StoreResult<T> = Result<T, StoreError>;
