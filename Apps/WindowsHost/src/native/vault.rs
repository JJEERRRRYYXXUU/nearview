//! Current-user DPAPI. Never use machine scope or a plaintext fallback.
use crate::{nonce, roster::Vault};
use nearview_core::{Error, Result};
use std::{
    ffi::OsString,
    fs::{self, OpenOptions},
    io::Write,
    os::windows::ffi::{OsStrExt, OsStringExt},
    path::{Path, PathBuf},
};
use windows::{
    core::PCWSTR,
    Win32::{
        Foundation::{LocalFree, HLOCAL},
        Security::Cryptography::*,
        Storage::FileSystem::{MoveFileExW, MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH},
        System::Com::CoTaskMemFree,
        UI::Shell::{FOLDERID_LocalAppData, SHGetKnownFolderPath, KF_FLAG_DEFAULT},
    },
};
use zeroize::{Zeroize, Zeroizing};

pub struct Store(PathBuf);
impl Store {
    pub fn open() -> Result<Self> {
        let folder = unsafe {
            let path = SHGetKnownFolderPath(&FOLDERID_LocalAppData, KF_FLAG_DEFAULT, None)
                .map_err(|_| Error::Trust)?;
            let s = OsString::from_wide(path.as_wide());
            CoTaskMemFree(Some(path.0.cast()));
            PathBuf::from(s).join("Nearview")
        };
        if !folder.is_absolute() || folder.is_symlink() {
            return Err(Error::Trust);
        }
        fs::create_dir_all(&folder).map_err(|_| Error::Trust)?;
        Ok(Self(folder.join("host.bin")))
    }
}

fn transform(bytes: &[u8], seal: bool) -> Result<Zeroizing<Vec<u8>>> {
    if bytes.is_empty() || bytes.len() > 65536 {
        return Err(Error::Trust);
    }
    let input = CRYPT_INTEGER_BLOB {
        cbData: bytes.len() as u32,
        pbData: bytes.as_ptr().cast_mut(),
    };
    let mut out = CRYPT_INTEGER_BLOB::default();
    // DPAPI reads the input synchronously. Windows allocates the output with
    // LocalAlloc and the caller must clear it and call LocalFree.
    unsafe {
        if seal {
            CryptProtectData(
                &input,
                None,
                None,
                None,
                None,
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut out,
            )
        } else {
            CryptUnprotectData(
                &input,
                None,
                None,
                None,
                None,
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut out,
            )
        }
        .map_err(|_| Error::Trust)?;
        if out.pbData.is_null() {
            return Err(Error::Trust);
        }
        let raw = std::slice::from_raw_parts_mut(out.pbData, out.cbData as usize);
        let owned = Zeroizing::new(raw.to_vec());
        raw.zeroize();
        let _ = LocalFree(Some(HLOCAL(out.pbData.cast())));
        Ok(owned)
    }
}

fn wide(p: &Path) -> Vec<u16> {
    p.as_os_str().encode_wide().chain([0]).collect()
}
impl Vault for Store {
    fn read(&self) -> Result<Option<Zeroizing<Vec<u8>>>> {
        match self.0.symlink_metadata() {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Ok(info) if info.is_file() && info.len() <= 65536 => {}
            _ => return Err(Error::Trust),
        }
        let bytes = fs::read(&self.0).map_err(|_| Error::Trust)?;
        transform(&bytes, false).map(Some)
    }
    fn replace(&mut self, plain: &[u8]) -> Result<()> {
        let encrypted = transform(plain, true)?;
        let tmp = self.0.with_extension(format!("{}.new", nonce()?));
        let mut output = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp)
            .map_err(|_| Error::Trust)?;
        let commit = output
            .write_all(&encrypted)
            .and_then(|_| output.sync_all())
            .map_err(|_| Error::Trust);
        drop(output);
        let saved = commit.and_then(|_| unsafe {
            MoveFileExW(
                PCWSTR(wide(&tmp).as_ptr()),
                PCWSTR(wide(&self.0).as_ptr()),
                MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
            )
            .map_err(|_| Error::Trust)
        });
        if saved.is_err() {
            let _ = fs::remove_file(tmp);
        }
        saved
    }
}

#[test]
fn dpapi_corruption_fails_closed_and_atomic_replacement_reloads() {
    let path = std::env::temp_dir().join(format!("nearview-test-{}", nonce().unwrap()));
    let mut store = Store(path.clone());
    assert!(store.read().unwrap().is_none());
    for plain in [b"first key".as_slice(), b"second key".as_slice()] {
        store.replace(plain).unwrap();
        assert_eq!(store.read().unwrap().unwrap().as_slice(), plain);
        let mut cipher = fs::read(&path).unwrap();
        assert_ne!(cipher, plain);
        let last = cipher.len() - 1;
        cipher[last] ^= 1;
        fs::write(&path, &cipher).unwrap();
        assert!(store.read().is_err());
    }
    fs::remove_file(path).unwrap();
}
