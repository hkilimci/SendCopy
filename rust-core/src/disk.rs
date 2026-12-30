//! What the standard library does not have for files: the free space of a volume, and reading at a place.
use std::{fs::File, io, path::Path, sync::Arc};

/// Reads a part of a file without moving a common cursor, so several readers can share one open file.
pub(crate) async fn read_at(file: &Arc<File>, offset: u64, length: usize) -> io::Result<Vec<u8>> {
    let file = Arc::clone(file);
    tokio::task::spawn_blocking(move || {
        let mut bytes = vec![0; length];
        let mut done = 0;
        while done < length {
            #[cfg(unix)]
            let read = std::os::unix::fs::FileExt::read_at(&*file, &mut bytes[done..], offset + done as u64);
            #[cfg(windows)]
            let read = std::os::windows::fs::FileExt::seek_read(&*file, &mut bytes[done..], offset + done as u64);
            match read {
                Ok(0) => return Err(io::ErrorKind::UnexpectedEof.into()),
                Ok(count) => done += count,
                Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
                Err(error) => return Err(error),
            }
        }
        Ok(bytes)
    }).await.map_err(io::Error::other)?
}

/// Bytes that this user can still write, or `None` if the system does not say.
#[cfg(unix)]
pub(crate) fn free_space(folder: &Path) -> Option<u64> {
    use std::{ffi::CString, mem::MaybeUninit, os::unix::ffi::OsStrExt};
    let folder = CString::new(folder.as_os_str().as_bytes()).ok()?;
    let mut info = MaybeUninit::<libc::statvfs>::uninit();
    // Safety: the path ends with NUL, and the struct is read only after the
    // call has filled it.
    let info = unsafe {
        if libc::statvfs(folder.as_ptr(), info.as_mut_ptr()) != 0 { return None; }
        info.assume_init()
    };
    #[allow(clippy::unnecessary_cast)] // The types differ between systems.
    Some((info.f_bavail as u64).saturating_mul(info.f_frsize as u64))
}

#[cfg(windows)]
pub(crate) fn free_space(folder: &Path) -> Option<u64> {
    use std::{os::windows::ffi::OsStrExt, ptr::null_mut};
    #[link(name = "kernel32")]
    extern "system" {
        fn GetDiskFreeSpaceExW(folder: *const u16, available: *mut u64, total: *mut u64, free: *mut u64) -> i32;
    }
    let folder: Vec<u16> = folder.as_os_str().encode_wide().chain([0]).collect();
    let mut available = 0;
    // Safety: the path ends with NUL, and the other outputs are optional.
    let done = unsafe { GetDiskFreeSpaceExW(folder.as_ptr(), &mut available, null_mut(), null_mut()) };
    (done != 0).then_some(available)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reports_the_free_space_of_an_existing_folder() {
        assert!(free_space(&std::env::temp_dir()).is_some_and(|free| free > 0));
        assert_eq!(free_space(Path::new("/no/such/folder")), None);
    }
}
