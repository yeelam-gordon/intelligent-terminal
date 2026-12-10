// Copyright (c) Microsoft Corporation.
// Licensed under the MIT license.

use crate::Result;
use std::{
    ffi::OsStr,
    fs::{File, OpenOptions},
    mem::{size_of, zeroed},
    os::windows::{
        ffi::OsStrExt,
        fs::{MetadataExt, OpenOptionsExt},
        io::AsRawHandle,
    },
    path::{Component, Path, PathBuf},
    time::{Duration, Instant},
};
use windows::{
    core::{w, PCWSTR},
    Win32::{
        Foundation::{HANDLE, HWND, WAIT_FAILED, WAIT_OBJECT_0},
        Security::{Cryptography::*, WinTrust::*},
        Storage::FileSystem::*,
        System::Threading::WaitForSingleObject,
    },
};

pub fn wide(value: impl AsRef<OsStr>) -> Vec<u16> {
    value.as_ref().encode_wide().chain(Some(0)).collect()
}

pub struct LockedArtifact {
    pub file: File,
    pub path: PathBuf,
    pub guards: Vec<File>,
}

impl LockedArtifact {
    pub fn open(path: &Path) -> Result<Self> {
        if !path.is_absolute() {
            return Err("artifact path must be absolute".into());
        }
        let guards = pin_ancestors(path.parent().ok_or("no parent")?)?;
        let file = OpenOptions::new()
            .read(true)
            .share_mode(FILE_SHARE_READ.0)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT.0)
            .open(path)
            .map_err(|e| format!("lock artifact: {e}"))?;
        if file
            .metadata()
            .map_err(|e| e.to_string())?
            .file_attributes()
            & FILE_ATTRIBUTE_REPARSE_POINT.0
            != 0
        {
            return Err("reparse artifact rejected".into());
        }
        let result = Self {
            file,
            path: path.into(),
            guards,
        };
        result.check_path()?;
        Ok(result)
    }

    pub fn check_path(&self) -> Result<()> {
        self.check_other_path(&self.path)
    }

    pub fn check_other_path(&self, path: &Path) -> Result<()> {
        let reopened = OpenOptions::new()
            .read(true)
            .share_mode(FILE_SHARE_READ.0)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT.0)
            .open(path)
            .map_err(|e| e.to_string())?;
        // SAFETY: both file handles remain owned and live across these synchronous calls.
        unsafe {
            let mut first: BY_HANDLE_FILE_INFORMATION = zeroed();
            let mut second: BY_HANDLE_FILE_INFORMATION = zeroed();
            GetFileInformationByHandle(HANDLE(self.file.as_raw_handle()), &mut first)
                .map_err(|e| e.to_string())?;
            GetFileInformationByHandle(HANDLE(reopened.as_raw_handle()), &mut second)
                .map_err(|e| e.to_string())?;
            if (
                first.dwVolumeSerialNumber,
                first.nFileIndexHigh,
                first.nFileIndexLow,
            ) != (
                second.dwVolumeSerialNumber,
                second.nFileIndexHigh,
                second.nFileIndexLow,
            ) {
                return Err("artifact path identity changed".into());
            }
        }
        Ok(())
    }
}

pub fn pin_ancestors(path: &Path) -> Result<Vec<File>> {
    let mut current = PathBuf::new();
    let mut guards = Vec::new();
    for component in path.components() {
        if matches!(component, Component::ParentDir | Component::CurDir) {
            return Err("noncanonical ancestor".into());
        }
        current.push(component);
        if matches!(component, Component::Prefix(_)) {
            continue;
        }
        let directory = OpenOptions::new()
            .access_mode(FILE_READ_ATTRIBUTES.0)
            .share_mode(FILE_SHARE_READ.0 | FILE_SHARE_WRITE.0)
            .custom_flags(FILE_FLAG_BACKUP_SEMANTICS.0 | FILE_FLAG_OPEN_REPARSE_POINT.0)
            .open(&current)
            .map_err(|e| format!("pin {}: {e}", current.display()))?;
        let attributes = directory
            .metadata()
            .map_err(|e| e.to_string())?
            .file_attributes();
        if attributes & FILE_ATTRIBUTE_REPARSE_POINT.0 != 0
            || attributes & FILE_ATTRIBUTE_DIRECTORY.0 == 0
        {
            return Err(format!("unsafe directory {}", current.display()));
        }
        guards.push(directory);
    }
    Ok(guards)
}

pub fn verify_signature(
    artifact: &LockedArtifact,
    product: Option<&str>,
    store: bool,
) -> Result<()> {
    artifact.check_path()?;
    let path = wide(&artifact.path);
    // SAFETY: the structs and path remain live until the trust state has been explicitly closed.
    unsafe {
        let mut file = WINTRUST_FILE_INFO {
            cbStruct: size_of::<WINTRUST_FILE_INFO>() as u32,
            pcwszFilePath: PCWSTR(path.as_ptr()),
            hFile: HANDLE(artifact.file.as_raw_handle()),
            ..zeroed()
        };
        let mut data = WINTRUST_DATA {
            cbStruct: size_of::<WINTRUST_DATA>() as u32,
            dwUIChoice: WTD_UI_NONE,
            fdwRevocationChecks: WTD_REVOKE_WHOLECHAIN,
            dwUnionChoice: WTD_CHOICE_FILE,
            Anonymous: WINTRUST_DATA_0 { pFile: &mut file },
            dwStateAction: WTD_STATEACTION_VERIFY,
            dwProvFlags: WTD_REVOCATION_CHECK_CHAIN_EXCLUDE_ROOT,
            ..zeroed()
        };
        let mut action = WINTRUST_ACTION_GENERIC_VERIFY_V2;
        let status = WinVerifyTrust(HWND::default(), &mut action, &mut data as *mut _ as _);
        let result = if status != 0 {
            Err(format!(
                "Authenticode trust failed: 0x{:08x}",
                status as u32
            ))
        } else {
            signer_policy(&data, store)
        };
        data.dwStateAction = WTD_STATEACTION_CLOSE;
        WinVerifyTrust(HWND::default(), &mut action, &mut data as *mut _ as _);
        result?;
    }
    if let Some(expected) = product {
        if version_string(&artifact.path, "ProductName")? != expected
            || version_string(&artifact.path, "OriginalFilename")? != "TerminalUpdater.exe"
        {
            return Err("unexpected updater product identity".into());
        }
    }
    artifact.check_path()
}

unsafe fn signer_policy(data: &WINTRUST_DATA, store: bool) -> Result<()> {
    // SAFETY: caller retains a successfully verified WinTrust state throughout this call.
    unsafe {
        let provider = WTHelperProvDataFromStateData(data.hWVTStateData);
        if provider.is_null() {
            return Err("no trust provider".into());
        }
        let signer = WTHelperGetProvSignerFromChain(provider, 0, false, 0);
        if signer.is_null() || (*signer).csCertChain == 0 || (*signer).pasCertChain.is_null() {
            return Err("no signer chain".into());
        }
        let certificate = (*(*signer).pasCertChain).pCert;
        if certificate.is_null() || (*certificate).pCertInfo.is_null() {
            return Err("no signer".into());
        }
        let subject = wide(crate::policy::PUBLISHER);
        let mut size = 0;
        let name_flags = CERT_STRING_TYPE(CERT_X500_NAME_STR.0 | CERT_NAME_STR_REVERSE_FLAG);
        CertStrToNameW(
            X509_ASN_ENCODING,
            PCWSTR(subject.as_ptr()),
            name_flags,
            None,
            None,
            &mut size,
            None,
        )
        .map_err(|e| e.to_string())?;
        let mut encoded = vec![0u8; size as usize];
        CertStrToNameW(
            X509_ASN_ENCODING,
            PCWSTR(subject.as_ptr()),
            name_flags,
            None,
            Some(encoded.as_mut_ptr()),
            &mut size,
            None,
        )
        .map_err(|e| e.to_string())?;
        let expected = CRYPT_INTEGER_BLOB {
            cbData: size,
            pbData: encoded.as_mut_ptr(),
        };
        if !CertCompareCertificateName(
            X509_ASN_ENCODING,
            &(*(*certificate).pCertInfo).Subject,
            &expected,
        )
        .as_bool()
        {
            return Err("trusted signature has wrong publisher".into());
        }
        let mut size = 0;
        CertGetEnhancedKeyUsage(certificate, 0, None, &mut size).map_err(|e| e.to_string())?;
        let mut storage = vec![0usize; (size as usize).div_ceil(size_of::<usize>())];
        let usage = storage.as_mut_ptr() as *mut CTL_USAGE;
        CertGetEnhancedKeyUsage(certificate, 0, Some(usage), &mut size)
            .map_err(|e| e.to_string())?;
        let oids = std::slice::from_raw_parts(
            (*usage).rgpszUsageIdentifier,
            (*usage).cUsageIdentifier as usize,
        );
        let contains = |expected: &[u8]| {
            oids.iter()
                .any(|o| !o.is_null() && std::ffi::CStr::from_ptr(o.0 as _).to_bytes() == expected)
        };
        if !contains(b"1.3.6.1.5.5.7.3.3") || (store && !contains(b"1.3.6.1.4.1.311.76.3.1")) {
            return Err("missing required code signing / Store EKU".into());
        }
    }
    Ok(())
}

fn version_string(path: &Path, key: &str) -> Result<String> {
    let path = wide(path);
    // SAFETY: version APIs read the locked path; returned buffers are checked and consumed before dropping data.
    unsafe {
        let size = GetFileVersionInfoSizeW(PCWSTR(path.as_ptr()), None);
        if size == 0 || size > 1024 * 1024 {
            return Err("missing updater version resource".into());
        }
        let mut data = vec![0u8; size as usize];
        GetFileVersionInfoW(PCWSTR(path.as_ptr()), None, size, data.as_mut_ptr() as _)
            .map_err(|e| e.to_string())?;
        let mut translation = std::ptr::null_mut();
        let mut length = 0;
        if !VerQueryValueW(
            data.as_ptr() as _,
            w!("\\VarFileInfo\\Translation"),
            &mut translation,
            &mut length,
        )
        .as_bool()
            || length < 4
        {
            return Err("no resource translation".into());
        }
        let lang = *(translation as *const u16);
        let page = *((translation as *const u16).add(1));
        let query = wide(format!("\\StringFileInfo\\{lang:04x}{page:04x}\\{key}"));
        let mut value = std::ptr::null_mut();
        if !VerQueryValueW(
            data.as_ptr() as _,
            PCWSTR(query.as_ptr()),
            &mut value,
            &mut length,
        )
        .as_bool()
            || length == 0
        {
            return Err("missing product field".into());
        }
        let text = std::slice::from_raw_parts(value as *const u16, length as usize);
        String::from_utf16(text.strip_suffix(&[0]).unwrap_or(text)).map_err(|e| e.to_string())
    }
}

pub fn wait_for_shutdown(
    parent: HANDLE,
    commit: HANDLE,
    cancel: HANDLE,
    timeout: Duration,
) -> Result<bool> {
    let start = Instant::now();
    loop {
        // SAFETY: caller owns synchronization-capable handles until this function returns.
        let (committed, exited, cancelled) = unsafe {
            let poll = |h| -> Result<bool> {
                let result = WaitForSingleObject(h, 0);
                if result == WAIT_FAILED {
                    Err("invalid synchronization handle".into())
                } else {
                    Ok(result == WAIT_OBJECT_0)
                }
            };
            // Read exit before commit: a parent that committed before exiting cannot be
            // mistaken for an uncommitted crash between the two observations.
            let exited = poll(parent)?;
            (poll(commit)?, exited, poll(cancel)?)
        };
        match crate::policy::gate(committed, exited, cancelled, start.elapsed() >= timeout) {
            crate::policy::Gate::Deploy => return Ok(true),
            crate::policy::Gate::Abort => return Ok(false),
            crate::policy::Gate::Wait => {
                let handles = if committed {
                    vec![parent, cancel]
                } else {
                    vec![parent, cancel, commit]
                };
                let remaining = timeout
                    .saturating_sub(start.elapsed())
                    .as_millis()
                    .min(u32::MAX as u128) as u32;
                // SAFETY: the same retained exact kernel handles are waited, never PIDs.
                if unsafe {
                    windows::Win32::System::Threading::WaitForMultipleObjects(
                        &handles, false, remaining,
                    )
                } == WAIT_FAILED
                {
                    return Err("synchronization wait failed".into());
                }
            }
        }
    }
}
