use std::fs::File;
use std::io::{Read, Take};
use std::path::{Component, Path};

use ark_ruleset::{PROVIDER_LIMIT, validate_replacement};
use rustix::fs::{Mode, OFlags, open, openat};
use rustix::io::Errno;

use crate::Error;

fn components<'a>(
    home: &Path,
    candidate: &'a Path,
) -> Result<(&'a std::ffi::OsStr, &'a std::ffi::OsStr), Error> {
    let mut parts = candidate
        .strip_prefix(home)
        .map_err(|_| Error::InvalidRequest)?
        .components();
    let (Some(Component::Normal(directory)), Some(Component::Normal(name)), None) =
        (parts.next(), parts.next(), parts.next())
    else {
        return Err(Error::InvalidRequest);
    };
    if (directory != "profile-work" && directory != "profiles")
        || !candidate
            .as_os_str()
            .as_encoded_bytes()
            .ends_with(name.as_encoded_bytes())
    {
        return Err(Error::InvalidRequest);
    }
    Ok((directory, name))
}

pub(super) fn check_path(home: &Path, candidate: &Path) -> Result<(), Error> {
    components(home, candidate).map(|_| ())
}

fn open_error(error: Errno) -> Error {
    match error {
        Errno::LOOP | Errno::NOTDIR | Errno::INVAL | Errno::NXIO => Error::InvalidRequest,
        _ => Error::Io,
    }
}

fn open_candidate(home: &Path, candidate: &Path) -> Result<(Take<File>, usize), Error> {
    let (directory, name) = components(home, candidate)?;
    // 目录和文件各自拒绝符号链接。打开后只对同一个描述符检查和读入，避免检查与使用间换包。
    let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    let root = open(home, flags | OFlags::DIRECTORY, Mode::empty()).map_err(open_error)?;
    let dir =
        openat(root, directory, flags | OFlags::DIRECTORY, Mode::empty()).map_err(open_error)?;
    let fd = openat(dir, name, flags | OFlags::NONBLOCK, Mode::empty()).map_err(open_error)?;
    let file = File::from(fd);
    let info = file.metadata().map_err(|_| Error::Io)?;
    if !info.is_file() {
        return Err(Error::InvalidRequest);
    }
    if !(1..=PROVIDER_LIMIT as u64).contains(&info.len()) {
        return Err(Error::InvalidContent);
    }
    Ok((file.take(PROVIDER_LIMIT as u64 + 1), info.len() as usize))
}

pub(super) fn read(
    home: &Path,
    candidate: &Path,
    behavior: &str,
    format: &str,
) -> Result<Vec<u8>, Error> {
    let (mut file, len) = open_candidate(home, candidate)?;
    let mut bytes = Vec::with_capacity(len);
    file.read_to_end(&mut bytes).map_err(|_| Error::Io)?;
    if bytes.len() != len {
        return Err(Error::InvalidContent);
    }
    if !behavior.is_empty() {
        validate_replacement(&bytes, behavior, format).map_err(|_| Error::InvalidContent)?;
    }
    Ok(bytes)
}
