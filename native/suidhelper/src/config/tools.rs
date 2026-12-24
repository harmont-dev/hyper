// SPDX-License-Identifier: MIT

use super::Config;
use hyperrs_fs::path::{IsAbsolute, SafePath, SafePathBuf, StrictComponents};
use hyperrs_process::binary::{self, RootSafeBin, RootSafeBinPathBuf};
use serde::Deserialize;
use smart_default::SmartDefault;
use thiserror::Error;

/// Error returned by config accessors for tool binaries derived from config.
#[derive(Debug, Error)]
pub enum BinError {
    #[error("required binary `{0}` is not configured in /etc/hyper/config.toml")]
    Unconfigured(&'static str),
    #[error(transparent)]
    Bin(#[from] binary::RootSafeBinError),
}

/// The `[tools]` table.
#[derive(Debug, Clone, Deserialize, SmartDefault)]
#[serde(default)]
pub struct Tools {
    #[default(SafePath::from_static::<"/usr/sbin/dmsetup">().to_owned())]
    dmsetup: SafePathBuf<IsAbsolute, StrictComponents>,
    #[default(SafePath::from_static::<"/usr/sbin/thin_dump">().to_owned())]
    thin_dump: SafePathBuf<IsAbsolute, StrictComponents>,
    #[default(SafePath::from_static::<"/usr/sbin/nft">().to_owned())]
    nft: SafePathBuf<IsAbsolute, StrictComponents>,
    firecracker: Option<SafePathBuf<IsAbsolute, StrictComponents>>,
    jailer: Option<SafePathBuf<IsAbsolute, StrictComponents>>,
}

impl Config {
    /// The validated `dmsetup` binary.
    pub fn dmsetup(&self) -> Result<RootSafeBin<"dmsetup">, binary::RootSafeBinError> {
        RootSafeBin::open(&self.tools.dmsetup)
    }

    /// The validated `thin_dump` binary (thin-provisioning-tools).
    pub fn thin_dump(&self) -> Result<RootSafeBin<"thin_dump">, binary::RootSafeBinError> {
        RootSafeBin::open(&self.tools.thin_dump)
    }

    /// The validated `nft` binary (nftables).
    pub fn nft(&self) -> Result<RootSafeBin<"nft">, binary::RootSafeBinError> {
        RootSafeBin::open(&self.tools.nft)
    }

    /// The validated `firecracker` binary.
    pub fn firecracker(&self) -> Result<RootSafeBinPathBuf<"firecracker">, BinError> {
        let bin = self.tools.firecracker.as_deref();
        Ok(RootSafeBinPathBuf::open(
            bin.ok_or(BinError::Unconfigured("firecracker"))?,
        )?)
    }

    /// The validated `jailer` binary.
    pub fn jailer(&self) -> Result<RootSafeBin<"jailer">, BinError> {
        let bin = self.tools.jailer.as_deref();
        Ok(RootSafeBin::open(
            bin.ok_or(BinError::Unconfigured("jailer"))?,
        )?)
    }
}
