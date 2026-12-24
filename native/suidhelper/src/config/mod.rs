// SPDX-License-Identifier: MIT
//! Runtime host configuration, read from a single root-owned TOML file.

mod network;
mod tools;

pub use network::{Net, NetError, NetUnconfigured};
pub use tools::{BinError, Tools};

use crate::id::UidGidRange;
use hyperrs_fs::file::{self, IsRegularFile, OpenFlags, OwnerOnlyWritable, RootOwner, SafeFile};
use hyperrs_fs::path::{
    self, IsAbsolute, SafePath, SafePathBuf, StrictComponent, StrictComponentBuf, StrictComponents,
};
use hyperrs_linux::cgroup;
use serde::{Deserialize, Deserializer};
use smart_default::SmartDefault;
use std::os::unix::io::OwnedFd;
use std::path::PathBuf;
use std::sync::LazyLock;
use thiserror::Error;

#[derive(Debug, Error)]
pub enum LoadingError {
    #[error(transparent)]
    Path(#[from] path::ValidationError),
    #[error(transparent)]
    File(#[from] file::ValidationError),
    #[error("{0:?} could not be read")]
    Unreadable(PathBuf),
    #[error("{0:?} is not valid TOML: {1}")]
    Malformed(PathBuf, #[source] toml::de::Error),
}

const CONFIG_PATHSTR: &str = "/etc/hyper/config.toml";
const INSECURE_CONFIG_PATH_ENV: &str = "HYPER_SETUIDHELPER_CONFIG_PATH";

/// Hyper's /etc/hyper/config.toml file format.
#[derive(Debug, Clone, Deserialize, SmartDefault)]
pub struct Config {
    // Keep the fallback in sync with Hyper.Cfg.Dirs.work_dir/0.
    #[default(SafePath::from_static::<"/srv/hyper">().to_owned())]
    work_dir: SafePathBuf<IsAbsolute, StrictComponents>,
    #[serde(default)]
    tools: Tools,
    #[serde(default)]
    jails: Jails,
    #[serde(default)]
    net: Option<Net>,
}

/// The `[jails]` table.
#[derive(Debug, Clone, Deserialize, SmartDefault)]
#[serde(default)]
pub struct Jails {
    // Keep the fallback in sync with Hyper.Cfg.Jails.cgroup/0.
    #[default(StrictComponent::from_static("hyper").to_owned())]
    #[serde(deserialize_with = "Jails::deserialize_cgroup")]
    cgroup: StrictComponentBuf,
    #[serde(deserialize_with = "Jails::deserialize_uid_gid_range")]
    uid_gid_range: UidGidRange,
}

impl Jails {
    fn deserialize_cgroup<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<StrictComponentBuf, D::Error> {
        let raw = String::deserialize(deserializer)?;
        let component: &StrictComponent =
            raw.as_str().try_into().map_err(serde::de::Error::custom)?;
        Ok(component.to_owned())
    }

    fn deserialize_uid_gid_range<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<UidGidRange, D::Error> {
        UidGidRange::try_from(<[u32; 2]>::deserialize(deserializer)?)
            .map_err(serde::de::Error::custom)
    }
}

const JAILS: &StrictComponent = StrictComponent::from_static("jails");

const SOCKS: &StrictComponent = StrictComponent::from_static("socks");

impl Config {
    /// Return the process-wide config after [`Config::init`] succeeds.
    pub fn get() -> &'static Config {
        CONFIG
            .as_ref()
            .expect("Config::init must succeed before the config is read")
    }

    /// Load the config.
    pub fn init() -> Result<&'static Config, &'static LoadingError> {
        CONFIG.as_ref()
    }

    /// The config file path.
    fn path() -> PathBuf {
        crate::insecure_mode::select(
            || PathBuf::from(CONFIG_PATHSTR),
            || {
                std::env::var(INSECURE_CONFIG_PATH_ENV)
                    .map(PathBuf::from)
                    .unwrap_or_else(|_| PathBuf::from(CONFIG_PATHSTR))
            },
        )
    }

    /// Hyper's data root.
    pub fn hyper_base(&self) -> &SafePath<IsAbsolute, StrictComponents> {
        &self.work_dir
    }

    /// Hyper's jail root, `<work_dir>/jails`.
    pub fn jail_base(&self) -> SafePathBuf<IsAbsolute, StrictComponents> {
        self.work_dir.join(JAILS)
    }

    pub fn socket_dir(&self) -> SafePathBuf<IsAbsolute, StrictComponents> {
        self.work_dir.join(SOCKS)
    }

    /// The jailer `--parent-cgroup` value. Defaults to `"hyper"`.
    pub fn parent_cgroup(&self) -> &StrictComponent {
        &self.jails.cgroup
    }

    pub fn parent_cgroup_dir(&self) -> SafePathBuf<IsAbsolute, StrictComponents> {
        SafePath::from_static::<{ cgroup::ROOT }>().join(&self.jails.cgroup)
    }

    /// The UID/GID band the helper accepts from the BEAM. Defaults to
    /// `(900_000, 999_999)` when the key is absent.
    pub fn uid_gid_range(&self) -> UidGidRange {
        self.jails.uid_gid_range
    }

    /// Check the file owner and permissions before reading and parsing the TOML.
    pub fn safe_load() -> Result<Self, LoadingError> {
        let path = Self::path();

        let safe_path: &SafePath<IsAbsolute, StrictComponents> = path.as_path().try_into()?;

        let file: SafeFile<IsRegularFile, RootOwner, OwnerOnlyWritable> =
            match SafeFile::open(safe_path, OpenFlags::RDONLY) {
                Ok(file) => file,
                Err(file::ValidationError::Open(nix::errno::Errno::ENOENT)) => {
                    return Ok(Self::default())
                }
                Err(e) => return Err(e.into()),
            };

        let body = std::io::read_to_string(std::fs::File::from(OwnedFd::from(file)))
            .map_err(|_| LoadingError::Unreadable(path.clone()))?;
        let config: Config =
            toml::from_str(&body).map_err(|e| LoadingError::Malformed(path.clone(), e))?;

        Ok(config)
    }
}

static CONFIG: LazyLock<Result<Config, LoadingError>> = LazyLock::new(Config::safe_load);
