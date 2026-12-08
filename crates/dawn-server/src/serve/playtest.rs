//! Shared ingress and disposable storage for single-process Render playtests.

use crate::ws_server::InviteAccess;
use dawn_storage::FileJournal;
use std::net::{Ipv4Addr, SocketAddr};
use std::sync::Arc;
use tokio::sync::{mpsc, OwnedSemaphorePermit};

use super::market::MarketRuntime;
use crate::ws_server::{HandshakeRequest, WsServer};

// Disposable serving has no cross-process recovery contract. Keep immutable
// journal history on disk for the lifetime of the process, with a finite quota.
const SECTOR_JOURNAL_BYTES: u64 = 512 * 1024 * 1024;

pub(super) fn open_sector_journal(
    directory: &tempfile::TempDir,
    sector: dawn_core::SectorId,
) -> Result<FileJournal, dawn_storage::JournalError> {
    FileJournal::open_bounded(
        directory
            .path()
            .join(format!("sector-{}.journal", sector.0)),
        SECTOR_JOURNAL_BYTES,
    )
}

#[derive(Debug)]
pub(super) struct PlaytestConfig {
    pub address: SocketAddr,
    pub access: Option<Arc<InviteAccess>>,
}

impl PlaytestConfig {
    pub fn from_environment() -> anyhow::Result<Self> {
        let port = std::env::var("PORT").ok();
        let tokens = std::env::var("DAWN_INVITE_TOKENS").ok();
        Self::parse(port.as_deref(), tokens.as_deref())
    }

    /// Keep the directory guard alive until after the Market connection closes.
    pub fn open_market(&self) -> anyhow::Result<(Option<tempfile::TempDir>, MarketRuntime)> {
        let directory = self
            .address
            .ip()
            .is_unspecified()
            .then(tempfile::tempdir)
            .transpose()?;
        let path = directory.as_ref().map_or_else(
            || std::path::PathBuf::from("data/market.sqlite"),
            |directory| directory.path().join("market.sqlite"),
        );
        let market = MarketRuntime::open(&path.to_string_lossy())?;
        Ok((directory, market))
    }

    pub fn accept_requests(
        &self,
        server: WsServer,
    ) -> mpsc::Receiver<(HandshakeRequest, OwnedSemaphorePermit)> {
        Arc::new(server).accept_requests(self.access.clone())
    }

    fn parse(port: Option<&str>, tokens: Option<&str>) -> anyhow::Result<Self> {
        match port {
            None => Ok(Self {
                address: (Ipv4Addr::LOCALHOST, 7878).into(),
                access: tokens.map(InviteAccess::parse).transpose()?.map(Arc::new),
            }),
            Some(port) => {
                let port: u16 = port
                    .parse()
                    .map_err(|_| anyhow::anyhow!("PORT must be 1..=65535"))?;
                anyhow::ensure!(port != 0, "PORT must be 1..=65535");
                let access = InviteAccess::parse(tokens.ok_or_else(|| {
                    anyhow::anyhow!("DAWN_INVITE_TOKENS is required when PORT is set")
                })?)?;
                Ok(Self {
                    address: (Ipv4Addr::UNSPECIFIED, port).into(),
                    access: Some(Arc::new(access)),
                })
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sector_journals_are_process_local_and_independent() {
        use dawn_storage::{DurableJournal, JournalIndex};

        let first = tempfile::tempdir().unwrap();
        let second = tempfile::tempdir().unwrap();
        let a = open_sector_journal(&first, dawn_core::SectorId(0)).unwrap();
        let b = open_sector_journal(&first, dawn_core::SectorId(1)).unwrap();
        let c = open_sector_journal(&second, dawn_core::SectorId(0)).unwrap();
        for journal in [&a, &b, &c] {
            assert_eq!(journal.next_index().unwrap(), JournalIndex::ZERO);
        }
        let path = first.path().join("sector-0.journal");
        assert!(path.exists());
        assert!(first.path().join("sector-1.journal").exists());
        assert!(second.path().join("sector-0.journal").exists());
        drop((a, b, c));
        drop(first);
        assert!(!path.exists());
    }

    #[test]
    fn cloud_market_is_fresh_per_process_and_keeps_a_directory_guard() {
        let tokens = format!("[\"{}\"]", "a".repeat(64));
        let config = PlaytestConfig::parse(Some("10000"), Some(&tokens)).unwrap();
        let (first_directory, first_market) = config.open_market().unwrap();
        let (second_directory, second_market) = config.open_market().unwrap();
        let first = first_directory.unwrap();
        let second = second_directory.unwrap();
        assert_ne!(first.path(), second.path());
        let path = first.path().join("market.sqlite");
        assert!(path.exists());
        drop(first_market);
        drop(first);
        assert!(!path.exists());
        drop(second_market);
        drop(second);
    }

    #[tokio::test]
    async fn both_serve_modes_share_a_bounded_handshake_queue() {
        let config = PlaytestConfig::parse(None, None).unwrap();
        let server = WsServer::bind("127.0.0.1:0").await.unwrap();
        let requests = config.accept_requests(server);
        assert_eq!(requests.max_capacity(), 8);
    }

    #[test]
    fn default_is_local_and_cloud_requires_invites_and_a_valid_port() {
        assert_eq!(
            PlaytestConfig::parse(None, None)
                .unwrap()
                .address
                .to_string(),
            "127.0.0.1:7878"
        );
        assert!(PlaytestConfig::parse(Some("10000"), None).is_err());
        let tokens = format!("[\"{}\"]", "a".repeat(64));
        for port in ["0", "65536", "-1", "", "invalid"] {
            assert!(PlaytestConfig::parse(Some(port), Some(&tokens)).is_err());
        }
        let config = PlaytestConfig::parse(Some("10000"), Some(&tokens)).unwrap();
        assert_eq!(config.address.to_string(), "0.0.0.0:10000");
        assert!(config.access.is_some());
    }
}
