//! Agent state (state.json): the log cursor, known markets and today's usage.

use crate::policy::Usage;
use crate::util::write_atomic;
use alloy::primitives::{Address, B256, Bytes};
use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

/// A market that opened its network path (from the NetOpened event).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct MarketMeta {
    pub question: Bytes,
    pub question_hash: B256,
    pub spec_hash: B256,
    pub resolve_after: u64,
    pub bounty: u128,
    pub block: u64,
    /// No more work on this market (claimed, or never seated).
    #[serde(default)]
    pub done: bool,
    /// Why the agent skipped it in a round (round -> reason).
    #[serde(default)]
    pub skipped: BTreeMap<u8, String>,
    /// Rounds whose no-show strikes are all sent (strike_no_shows).
    #[serde(default)]
    pub no_shows_done: std::collections::BTreeSet<u8>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct State {
    /// Next block to scan.
    pub cursor: u64,
    pub markets: BTreeMap<Address, MarketMeta>,
    pub usage: Usage,
    /// Feed addresses with no NetOpened log yet: the next block to scan for each.
    /// So a miss is never scanned from from_block again.
    #[serde(default)]
    pub feed_seen: BTreeMap<Address, u64>,
}

pub struct Store {
    path: PathBuf,
    pub state: State,
}

impl Store {
    pub fn open(home: &Path) -> Result<Self> {
        let path = home.join("state.json");
        let state = if path.exists() {
            let b = std::fs::read(&path)?;
            serde_json::from_slice(&b).with_context(|| format!("parse {}", path.display()))?
        } else {
            State::default()
        };
        Ok(Self { path, state })
    }

    pub fn save(&self) -> Result<()> {
        write_atomic(&self.path, &serde_json::to_vec_pretty(&self.state)?, false)
    }
}
