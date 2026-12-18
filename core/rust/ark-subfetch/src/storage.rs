use std::ffi::{OsStr, OsString};
use std::fs::File;
use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;

use rustix::fs::{AtFlags, Mode, OFlags, linkat, mkdirat, openat, renameat, statat, unlinkat};
use rustix::io::Errno;

use crate::Error;

fn clean(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for part in path.components() {
        match part {
            Component::CurDir => {}
            Component::ParentDir if out.file_name().is_some() => {
                out.pop();
            }
            Component::ParentDir if out.has_root() => {}
            _ => out.push(part),
        }
    }
    out
}

fn relative(home: &Path, path: &Path) -> Result<PathBuf, Error> {
    if home.as_os_str().is_empty() {
        return Err(Error::InvalidProfilePath);
    }
    let home = clean(home);
    let path = clean(path);
    let relative = path
        .strip_prefix(&home)
        .map_err(|_| Error::InvalidProfilePath)?;
    if relative.file_name().is_none()
        || relative
            .components()
            .any(|p| !matches!(p, Component::Normal(_)))
    {
        return Err(Error::InvalidProfilePath);
    }
    Ok(relative.to_owned())
}

fn profile(home: &Path, path: &Path) -> Result<PathBuf, Error> {
    let relative = relative(home, path)?;
    match relative.parent().and_then(Path::to_str) {
        Some("profiles" | "profile-work") => Ok(relative),
        _ => Err(Error::InvalidProfilePath),
    }
}

/// 仅做路径校验，不依赖候选文件已经存在。实际读写还会逐级拒绝符号链接。
pub fn check_profile_path(home: &Path, path: &Path) -> Result<(), Error> {
    profile(home, path).map(drop)
}

pub(crate) struct Target {
    dir: File,
    name: OsString,
}

impl Target {
    pub fn profile(home: &Path, path: &Path) -> Result<Self, Error> {
        Self::open(home, &profile(home, path)?, false)
    }

    pub fn missing_cache(home: &Path, path: &Path) -> Result<Option<Self>, Error> {
        let path = relative(home, &home.join(path))?;
        let target = Self::open(home, &path, true)?;
        match statat(&target.dir, &target.name, AtFlags::SYMLINK_NOFOLLOW) {
            Ok(_) => Ok(None),
            Err(Errno::NOENT) => Ok(Some(target)),
            Err(_) => Err(Error::Io),
        }
    }

    // 目录描述符固定下载开始时的父目录。目录被替换或改成链接时不重新解析绝对路径。
    fn open(home: &Path, path: &Path, create: bool) -> Result<Self, Error> {
        let mut dir = File::open(home).map_err(|_| Error::Io)?;
        let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
        for part in path.parent().ok_or(Error::InvalidProfilePath)? {
            let mut child = openat(&dir, part, flags, Mode::empty());
            if create && matches!(child, Err(Errno::NOENT)) {
                match mkdirat(&dir, part, Mode::RWXU) {
                    Ok(()) | Err(Errno::EXIST) => {}
                    Err(_) => return Err(Error::Io),
                }
                child = openat(&dir, part, flags, Mode::empty());
            }
            dir = child.map_err(|_| Error::InvalidProfilePath)?.into();
        }
        Ok(Self {
            dir,
            name: path
                .file_name()
                .ok_or(Error::InvalidProfilePath)?
                .to_owned(),
        })
    }

    fn input(&self, name: &OsStr, limit: usize) -> Result<File, Error> {
        let flags = OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW | OFlags::NONBLOCK;
        let file =
            File::from(openat(&self.dir, name, flags, Mode::empty()).map_err(|_| Error::Io)?);
        let metadata = file.metadata().map_err(|_| Error::Io)?;
        if !metadata.is_file() {
            return Err(Error::Io);
        }
        if metadata.len() > limit as u64 {
            return Err(Error::TooLarge);
        }
        Ok(file)
    }

    pub fn read(&self, limit: usize) -> Result<Vec<u8>, Error> {
        bounded_read(self.input(&self.name, limit)?, limit)
    }

    pub fn downloaded(self) -> Stage {
        let mut name = self.name.clone();
        name.push(".download");
        Stage {
            target: Arc::new(self),
            name,
            temporary: false,
        }
    }

    pub fn stage(self) -> Result<(Stage, File), Error> {
        Stage::new(Arc::new(self))
    }
}

pub(crate) fn bounded_read(mut file: impl Read, limit: usize) -> Result<Vec<u8>, Error> {
    let mut data = Vec::new();
    file.by_ref()
        .take(limit as u64 + 1)
        .read_to_end(&mut data)
        .map_err(|_| Error::Io)?;
    if data.len() > limit {
        return Err(Error::TooLarge);
    }
    Ok(data)
}

pub(crate) struct Stage {
    target: Arc<Target>,
    name: OsString,
    // 系统下载的 .download 归调用方清理，只有内部候选随任务取消自动删除。
    temporary: bool,
}

impl Stage {
    fn new(target: Arc<Target>) -> Result<(Self, File), Error> {
        let mut random = [0; 16];
        getrandom::fill(&mut random).map_err(|_| Error::Io)?;
        let name = OsString::from(format!(".subfetch-{:032x}", u128::from_ne_bytes(random)));
        let flags = OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::CLOEXEC;
        let file =
            openat(&target.dir, &name, flags, Mode::RUSR | Mode::WUSR).map_err(|_| Error::Io)?;
        Ok((
            Self {
                target,
                name,
                temporary: true,
            },
            file.into(),
        ))
    }

    pub fn open(&self, limit: usize) -> Result<File, Error> {
        self.target.input(&self.name, limit)
    }

    pub fn transformed(&self) -> Result<(Self, File), Error> {
        Self::new(self.target.clone())
    }

    pub fn write(target: Target, data: &[u8]) -> Result<Self, Error> {
        let (stage, mut file) = target.stage()?;
        file.write_all(data).map_err(|_| Error::Io)?;
        Ok(stage)
    }

    pub fn replace(mut self) -> Result<(), Error> {
        let dir = &self.target.dir;
        renameat(dir, &self.name, dir, &self.target.name).map_err(|_| Error::Io)?;
        self.temporary = false;
        Ok(())
    }

    // 即使运行中的 provider 恰在下载期间完成刷新，也不能覆盖它的缓存。
    pub fn publish_if_missing(self) -> Result<bool, Error> {
        let dir = &self.target.dir;
        match linkat(dir, &self.name, dir, &self.target.name, AtFlags::empty()) {
            Ok(()) => Ok(true),
            Err(Errno::EXIST) => Ok(false),
            Err(_) => Err(Error::Io),
        }
    }
}

impl Drop for Stage {
    fn drop(&mut self) {
        if self.temporary {
            let _ = unlinkat(&self.target.dir, &self.name, AtFlags::empty());
        }
    }
}
