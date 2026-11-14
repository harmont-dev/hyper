//! Utilities for interacting with `/dev/loop-control`.
use super::Access;
use derive_more::{Display, From};
use hyperrs_fs::dev::DeviceNumber;
use hyperrs_fs::file::{
    self, Any, IsBlockDevice, IsCharDevice, IsRegularFile, OpenFlags, SafeFile,
};
use hyperrs_fs::path::{self, IsAbsolute, SafePath, SafePathBuf, StrictComponents};
use nix::errno::Errno;
use smart_default::SmartDefault;
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};
use std::str::FromStr;
use std::time::{Duration, Instant};
use thiserror::Error as ThisError;

const CONTROL_PATH: &str = "/dev/loop-control";
const DEVICE_PREFIX: &str = "/dev/loop";
const LOOP_CONTROL: DeviceNumber = DeviceNumber::new(10, 237);
const LOOP_MAJOR: u64 = 7;
const ATTACH_BACKOFF: Duration = Duration::from_millis(5);

const LO_FLAGS_READ_ONLY: u32 = 1;
const LO_FLAGS_AUTOCLEAR: u32 = 4;

mod ioctl {
    use super::LoopConfig;

    nix::ioctl_none_bad!(ctl_get_free, 0x4C82);
    nix::ioctl_write_ptr_bad!(configure, 0x4C0A, LoopConfig);
}

#[derive(SmartDefault)]
#[repr(C)]
struct LoopInfo64 {
    lo_device: u64,
    lo_inode: u64,
    lo_rdevice: u64,
    lo_offset: u64,
    lo_sizelimit: u64,
    lo_number: u32,
    lo_encrypt_type: u32,
    lo_encrypt_key_size: u32,
    lo_flags: u32,
    #[default([0; 64])]
    lo_file_name: [u8; 64],
    #[default([0; 64])]
    lo_crypt_name: [u8; 64],
    lo_encrypt_key: [u8; 32],
    lo_init: [u64; 2],
}

#[derive(Default)]
#[repr(C)]
struct LoopConfig {
    fd: u32,
    block_size: u32,
    info: LoopInfo64,
    reserved: [u64; 8],
}

const _: () = assert!(std::mem::size_of::<LoopInfo64>() == 232);
const _: () = assert!(std::mem::size_of::<LoopConfig>() == 304);

#[derive(Debug, ThisError)]
#[error("expected /dev/loopN: {0:?}")]
pub struct InvalidLoopDevNum(String);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Display, From)]
#[cfg_attr(feature = "serde", derive(serde_with::DeserializeFromStr))]
#[display("{DEVICE_PREFIX}{_0}")]
pub struct LoopDevNum(u32);

impl LoopDevNum {
    pub fn get(self) -> u32 {
        self.0
    }

    pub fn path(self) -> Result<SafePathBuf<IsAbsolute, StrictComponents>, path::ValidationError> {
        PathBuf::from(self.to_string()).try_into()
    }
}

impl FromStr for LoopDevNum {
    type Err = InvalidLoopDevNum;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        let invalid = || InvalidLoopDevNum(s.to_string());
        let digits = s.strip_prefix(DEVICE_PREFIX).ok_or_else(invalid)?;
        let canonical = digits == "0"
            || (digits.starts_with(|c: char| c.is_ascii_digit() && c != '0')
                && digits.bytes().all(|b| b.is_ascii_digit()));
        if !canonical {
            return Err(invalid());
        }
        digits.parse().map(Self).map_err(|_| invalid())
    }
}

#[derive(Debug, ThisError)]
pub enum OpenError {
    #[error("loop device path: {0}")]
    Path(#[from] path::ValidationError),
    #[error(transparent)]
    Open(#[from] file::ValidationError),
    #[error("{path:?} is device {device}, not the expected device")]
    WrongDevice { path: PathBuf, device: DeviceNumber },
}

#[derive(Debug, ThisError)]
pub enum AttachError {
    #[error("LOOP_CTL_GET_FREE: {0}")]
    GetFree(#[source] Errno),
    #[error("kernel returned invalid loop number {0}")]
    Number(i32),
    #[error("opening loop device: {0}")]
    Open(#[source] OpenError),
    #[error("LOOP_CONFIGURE: {0}")]
    Configure(#[source] Errno),
    #[error("no free loop device after {0:?}")]
    TimedOut(Duration),
}

#[derive(Debug, ThisError)]
#[error("reopening backing file: {0}")]
pub struct BackingError(#[source] file::ValidationError);

pub struct LoopBacking {
    file: SafeFile<IsRegularFile, Any, Any>,
    access: Access,
}

impl LoopBacking {
    pub fn open(
        backing: &SafeFile<IsRegularFile, Any, Any>,
        access: Access,
    ) -> Result<Self, BackingError> {
        let flags = match access {
            Access::ReadOnly => OpenFlags::RDONLY,
            Access::ReadWrite => OpenFlags::RDWR,
        };
        let file = backing.reopen(flags).map_err(BackingError)?;
        Ok(Self { file, access })
    }
}

pub struct LoopControl(SafeFile<IsCharDevice, Any, Any>);

impl LoopControl {
    pub fn open() -> Result<Self, OpenError> {
        let path: &SafePath<IsAbsolute, StrictComponents> = Path::new(CONTROL_PATH).try_into()?;
        let file: SafeFile<IsCharDevice, Any, Any> = SafeFile::open(path, OpenFlags::RDWR)?;
        let device = file.rdev()?;
        if device != LOOP_CONTROL {
            return Err(OpenError::WrongDevice {
                path: path.as_ref().to_path_buf(),
                device,
            });
        }
        Ok(Self(file))
    }

    pub fn attach(
        &self,
        backing: &LoopBacking,
        timeout: Duration,
    ) -> Result<LoopDevice, AttachError> {
        let deadline = Instant::now() + timeout;

        let LoopBacking {
            file: backing,
            access,
        } = backing;
        let lo_flags = match access {
            Access::ReadOnly => LO_FLAGS_AUTOCLEAR | LO_FLAGS_READ_ONLY,
            Access::ReadWrite => LO_FLAGS_AUTOCLEAR,
        };

        let config = LoopConfig {
            fd: backing.as_raw_fd() as u32,
            info: LoopInfo64 {
                lo_flags,
                ..LoopInfo64::default()
            },
            ..LoopConfig::default()
        };

        loop {
            // SAFETY: LOOP_CTL_GET_FREE takes no argument.
            let raw =
                unsafe { ioctl::ctl_get_free(self.0.as_raw_fd()) }.map_err(AttachError::GetFree)?;
            let number = u32::try_from(raw).map_err(|_| AttachError::Number(raw))?;
            let device = LoopDevice::open(number.into()).map_err(AttachError::Open)?;
            // SAFETY: `config` is a fully initialised `struct loop_config`.
            match unsafe { ioctl::configure(device.file.as_raw_fd(), &config) } {
                Ok(_) => return Ok(device),
                Err(Errno::EBUSY) => {}
                Err(e) => return Err(AttachError::Configure(e)),
            }
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return Err(AttachError::TimedOut(timeout));
            }
            std::thread::sleep(ATTACH_BACKOFF.min(remaining));
        }
    }
}

pub struct LoopDevice {
    number: LoopDevNum,
    path: SafePathBuf<IsAbsolute, StrictComponents>,
    file: SafeFile<IsBlockDevice, Any, Any>,
}

impl LoopDevice {
    pub fn open(number: LoopDevNum) -> Result<Self, OpenError> {
        let path = number.path()?;
        let file: SafeFile<IsBlockDevice, Any, Any> = SafeFile::open(&path, OpenFlags::RDWR)?;
        let device = file.rdev()?;

        if device.major() != LOOP_MAJOR {
            return Err(OpenError::WrongDevice {
                path: path.as_ref().to_path_buf(),
                device,
            });
        }

        Ok(Self { number, path, file })
    }

    pub fn number(&self) -> LoopDevNum {
        self.number
    }

    pub fn path(&self) -> &SafePath<IsAbsolute, StrictComponents> {
        &self.path
    }
}

#[cfg(test)]
mod tests {
    use super::{BackingError, LoopBacking, LoopDevNum};
    use crate::Access;
    use assert_fs::prelude::*;
    use assert_fs::TempDir;
    use hyperrs_fs::file::{Any, IsRegularFile, OpenFlags, SafeFile, ValidationError};
    use hyperrs_fs::path::{IsAbsolute, SafePathBuf, StrictComponents};
    use nix::errno::Errno;
    use nix::fcntl::{fcntl, FcntlArg, OFlag};
    use nix::unistd::geteuid;
    use proptest::prelude::*;
    use rstest::rstest;
    use std::os::unix::fs::PermissionsExt;
    use std::os::unix::io::AsRawFd;
    use std::path::Path;
    use test_strategy::proptest;

    fn backing_file(dir: &TempDir, mode: u32) -> SafeFile<IsRegularFile, Any, Any> {
        let file = dir.child("backing.img");
        file.touch().unwrap();
        std::fs::set_permissions(file.path(), std::fs::Permissions::from_mode(mode)).unwrap();
        let path: SafePathBuf<IsAbsolute, StrictComponents> =
            file.path().to_path_buf().try_into().unwrap();
        SafeFile::open(&path, OpenFlags::PATH).unwrap()
    }

    #[rstest]
    #[case::read_only(Access::ReadOnly, OFlag::O_RDONLY)]
    #[case::read_write(Access::ReadWrite, OFlag::O_RDWR)]
    fn backing_is_opened_with_the_access_it_attaches_with(
        #[case] access: Access,
        #[case] expected: OFlag,
    ) {
        let dir = TempDir::new().unwrap();
        let backing = LoopBacking::open(&backing_file(&dir, 0o600), access).unwrap();
        let flags =
            OFlag::from_bits_truncate(fcntl(backing.file.as_raw_fd(), FcntlArg::F_GETFL).unwrap());
        assert_eq!(flags & OFlag::O_ACCMODE, expected);
    }

    #[test]
    fn backing_the_caller_cannot_write_is_refused_read_write() {
        if geteuid().is_root() {
            eprintln!(
                "SKIP backing_the_caller_cannot_write_is_refused_read_write: root bypasses DAC"
            );
            return;
        }
        let dir = TempDir::new().unwrap();
        let file = backing_file(&dir, 0o400);
        assert!(LoopBacking::open(&file, Access::ReadOnly).is_ok());
        assert!(matches!(
            LoopBacking::open(&file, Access::ReadWrite),
            Err(BackingError(ValidationError::Open(Errno::EACCES)))
        ));
    }

    #[proptest]
    fn canonical_names_round_trip(n: u32) {
        let s = format!("/dev/loop{n}");
        let num: LoopDevNum = s.parse().unwrap();
        prop_assert_eq!(num.get(), n);
        prop_assert_eq!(num.to_string(), s.clone());
        let path = num.path().unwrap();
        prop_assert_eq!(path.as_path(), Path::new(&s));
    }

    #[proptest]
    fn rejects_leading_zeros(#[strategy("0[0-9]{1,9}")] digits: String) {
        let s = format!("/dev/loop{digits}");
        prop_assert!(s.parse::<LoopDevNum>().is_err());
    }

    #[proptest]
    fn rejects_values_past_u32(#[strategy((u64::from(u32::MAX) + 1)..=u64::MAX)] n: u64) {
        let s = format!("/dev/loop{n}");
        prop_assert!(s.parse::<LoopDevNum>().is_err());
    }

    #[proptest]
    fn rejects_non_numeric_suffix(#[strategy("([^0-9].*)?")] suffix: String) {
        let s = format!("/dev/loop{suffix}");
        prop_assert!(s.parse::<LoopDevNum>().is_err());
    }

    #[proptest]
    fn rejects_digit_then_junk(n: u32, #[strategy("[^0-9].*")] junk: String) {
        let s = format!("/dev/loop{n}{junk}");
        prop_assert!(s.parse::<LoopDevNum>().is_err());
    }

    #[rstest]
    #[case::no_number("/dev/loop")]
    #[case::plus_sign("/dev/loop+7")]
    #[case::negative("/dev/loop-1")]
    #[case::traversal_out("/dev/loop0/../sda")]
    #[case::not_a_loop("/dev/sda")]
    #[case::relative_parent("../dev/loop0")]
    #[case::relative("dev/loop0")]
    #[case::double_slash("/dev//loop0")]
    #[case::bare_number("7")]
    fn rejects_known_attack_strings(#[case] bad: &str) {
        assert!(bad.parse::<LoopDevNum>().is_err(), "accepted {bad:?}");
    }
}
