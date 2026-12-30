//! What the core keeps on the disk: its state and the list of open transfers. Each file is encrypted with a key that
//! the app holds in the secure storage of the system. The app also chooses the folder and leaves it out of backups.
use crate::e2e::{codec::encode, files::{cipher, lock, unlock}};
use crate::{Error, Result};
use chacha20poly1305::XChaCha20Poly1305;
use hkdf::Hkdf;
use sha2::Sha256;
use std::{fs::{self, File}, io::{ErrorKind, Write}, path::{Path, PathBuf}, sync::Mutex, time::{Duration, SystemTime}};
use zeroize::Zeroizing;

pub(crate) const STATE: &str = "state";
/// Longer than the relay keeps any transfer.
const LONGEST_TRANSFER: Duration = Duration::from_secs(10 * 24 * 60 * 60);

pub(crate) struct Store {
    folder: PathBuf,
    cipher: XChaCha20Poly1305,
    /// Two programs with one state would overwrite each other. None after closing.
    owner: Mutex<Option<File>>,
}

impl Store {
    pub fn open(folder: &Path, key: &[u8; 32]) -> Result<Self> {
        fs::create_dir_all(folder)?;
        let owner = File::options().create(true).truncate(false).write(true).open(folder.join("lock"))?;
        owner.try_lock().map_err(|error| match error {
            fs::TryLockError::WouldBlock => Error::rejected("state_in_use", "SendCopy is already running with this device."),
            fs::TryLockError::Error(error) => error.into(),
        })?;
        let mut state_key = Zeroizing::new([0; 32]);
        Hkdf::<Sha256>::new(None, key).expand(&encode("state-key", &[]), &mut *state_key).expect("32 bytes are a valid length");
        let store = Self { folder: folder.into(), cipher: cipher(&state_key), owner: Mutex::new(Some(owner)) };
        store.clean();
        Ok(store)
    }

    fn path(&self, name: &str) -> PathBuf { self.folder.join(format!("{name}.sealed")) }

    /// None if there is no such file. An error means that it is damaged or that the key is another one.
    pub fn read(&self, name: &str) -> Result<Option<Zeroizing<Vec<u8>>>> {
        match fs::read(self.path(name)) {
            Ok(bytes) => unlock(&self.cipher, &bytes, &about(name)).map(|content| Some(Zeroizing::new(content))),
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    /// Replaces a file in one step: after a power failure either the old or the new content is there.
    pub fn write(&self, name: &str, content: &[u8]) -> Result<()> {
        let owner = self.owner.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        if owner.is_none() { return Err(Error::Disconnected); }
        let next = self.folder.join(format!("{name}.new"));
        let mut file = File::create(&next)?;
        file.write_all(&lock(&self.cipher, content, &about(name))?)?;
        file.sync_all()?;
        drop(file);
        fs::rename(&next, self.path(name))?;
        // Otherwise the new name can get lost. Windows has no such call.
        #[cfg(unix)]
        File::open(&self.folder)?.sync_all()?;
        Ok(())
    }

    pub fn remove(&self, name: &str) -> Result<()> {
        match fs::remove_file(self.path(name)) {
            Err(error) if error.kind() != ErrorKind::NotFound => Err(error.into()),
            _ => Ok(()),
        }
    }

    /// Lets another program use the state. Nothing is written after this.
    pub fn close(&self) { self.owner.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).take(); }

    /// Deletes transfers that nobody continued.
    fn clean(&self) {
        let Ok(entries) = fs::read_dir(&self.folder) else { return };
        for entry in entries.flatten().filter(|entry| entry.file_name().to_string_lossy().starts_with("transfer-")) {
            let age = entry.metadata().and_then(|meta| meta.modified()).ok().and_then(|at| SystemTime::now().duration_since(at).ok());
            if age.is_some_and(|age| age > LONGEST_TRANSFER) { let _ = fs::remove_file(entry.path()); }
        }
    }
}

fn about(name: &str) -> Vec<u8> { encode("state-file", &[name.as_bytes()]) }

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn content_comes_back_and_shows_nothing() {
        let root = tempfile::tempdir().unwrap();
        let store = Store::open(root.path(), &[1; 32]).unwrap();
        assert!(store.read(STATE).unwrap().is_none());
        for content in [&b"first secret"[..], b"second secret"] {
            store.write(STATE, content).unwrap();
            assert_eq!(&**store.read(STATE).unwrap().unwrap(), content);
        }
        store.write("transfer-1", b"x").unwrap();
        let raw = fs::read(root.path().join("state.sealed")).unwrap();
        assert!(!raw.windows(6).any(|part| part == b"secret"));
        fs::copy(root.path().join("state.sealed"), root.path().join("transfer-1.sealed")).unwrap();
        assert!(store.read("transfer-1").is_err(), "a file has one name");
        store.remove("transfer-1").unwrap();
        store.remove("transfer-1").unwrap();
        assert!(store.read("transfer-1").unwrap().is_none());
    }

    #[test]
    fn one_program_at_a_time_and_only_with_the_key() {
        let root = tempfile::tempdir().unwrap();
        let store = Store::open(root.path(), &[1; 32]).unwrap();
        store.write(STATE, b"content").unwrap();
        assert_eq!(Store::open(root.path(), &[1; 32]).err().unwrap().reason(), Some("state_in_use"));
        store.close();
        assert!(matches!(store.write(STATE, b"late"), Err(Error::Disconnected)));
        let other = Store::open(root.path(), &[2; 32]).unwrap();
        assert!(other.read(STATE).is_err());
        drop(other);
        assert_eq!(&**Store::open(root.path(), &[1; 32]).unwrap().read(STATE).unwrap().unwrap(), b"content");
    }

    #[test]
    fn old_transfers_are_deleted() {
        let root = tempfile::tempdir().unwrap();
        let store = Store::open(root.path(), &[1; 32]).unwrap();
        for name in ["transfer-old", "transfer-new", STATE] { store.write(name, b"x").unwrap(); }
        store.close();
        for name in ["transfer-old", STATE] {
            File::options().write(true).open(store.path(name)).unwrap().set_modified(SystemTime::now() - 2 * LONGEST_TRANSFER).unwrap();
        }
        let store = Store::open(root.path(), &[1; 32]).unwrap();
        assert!(store.read("transfer-old").unwrap().is_none());
        assert!(store.read("transfer-new").unwrap().is_some() && store.read(STATE).unwrap().is_some());
    }
}
