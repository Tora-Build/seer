//! The local outbox. A vote (market, round, outcome, salt, evidence hash) is
//! written here, synced to disk, BEFORE commitVote is sent. A lost salt means a
//! missed reveal and a slashed lock, so the outbox is the source of truth for
//! reveals. One file per (market, round); a file is never replaced by a new vote.

use crate::util::write_atomic;
use alloy::primitives::{Address, B256};
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Stage {
    /// Written, commit not confirmed yet. On restart, check the chain first.
    Prepared,
    /// The chain holds our commit hash.
    Committed,
    /// The chain has our reveal.
    Revealed,
    /// claim() went through (or there was nothing to claim).
    Claimed,
    /// We will not act on this entry (for example the commit phase ended before
    /// the commit landed, or the chain holds another hash).
    Abandoned,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Entry {
    pub market: Address,
    pub round: u8,
    pub owner: Address,
    pub outcome: u8,
    pub salt: B256,
    pub evidence_hash: B256,
    pub commit_hash: B256,
    /// Evidence file name in the evidence folder.
    pub evidence_file: String,
    pub stage: Stage,
    #[serde(default)]
    pub commit_tx: Option<B256>,
    #[serde(default)]
    pub reveal_tx: Option<B256>,
    #[serde(default)]
    pub note: Option<String>,
    pub created_at: u64,
}

/// What the chain says about our vote on this market (voteOf).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ChainVote {
    pub commit_hash: B256,
    pub round: u8,
    pub committed: bool,
    pub revealed: bool,
}

/// The next step for an entry, from its stage and the chain.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Next {
    /// Send commitVote with the stored hash (same salt; never a new one).
    SendCommit,
    /// The chain already has our hash: mark Committed.
    MarkCommitted,
    /// Send revealVote.
    SendReveal,
    /// The chain already has the reveal: mark Revealed.
    MarkRevealed,
    /// Wait for the next phase.
    Wait,
    /// Stop: the chain holds another hash, or the phase is over.
    Abandon,
    /// Nothing to do.
    Done,
}

/// Decides the next step. `in_commit` / `in_reveal`: the current phase of the
/// entry's round on chain (both false if the round is over or not started).
pub fn next(e: &Entry, cv: &ChainVote, in_commit: bool, in_reveal: bool) -> Next {
    let ours = cv.committed && cv.round == e.round && cv.commit_hash == e.commit_hash;
    let other = cv.committed && cv.round == e.round && cv.commit_hash != e.commit_hash;
    match e.stage {
        Stage::Prepared => {
            if other {
                Next::Abandon
            } else if ours {
                Next::MarkCommitted
            } else if in_commit {
                Next::SendCommit
            } else {
                Next::Abandon
            }
        }
        Stage::Committed => {
            if cv.round > e.round || other {
                // A later round, or another hash in this round: not ours to reveal.
                Next::Abandon
            } else if ours {
                if cv.revealed {
                    Next::MarkRevealed
                } else if in_reveal {
                    Next::SendReveal
                } else if in_commit {
                    Next::Wait
                } else {
                    // The reveal phase is over. The claim still releases the lock.
                    Next::Abandon
                }
            } else if in_commit || in_reveal {
                // The RPC may lag behind our own transaction.
                Next::Wait
            } else {
                Next::Abandon
            }
        }
        Stage::Revealed | Stage::Claimed | Stage::Abandoned => Next::Done,
    }
}

pub struct Outbox {
    dir: PathBuf,
}

impl Outbox {
    pub fn open(dir: &Path) -> Result<Self> {
        std::fs::create_dir_all(dir)?;
        Ok(Self {
            dir: dir.to_path_buf(),
        })
    }

    fn path(&self, market: Address, round: u8) -> PathBuf {
        self.dir.join(format!("{market:#x}-r{round}.json"))
    }

    pub fn get(&self, market: Address, round: u8) -> Result<Option<Entry>> {
        let p = self.path(market, round);
        if !p.exists() {
            return Ok(None);
        }
        let b = std::fs::read(&p)?;
        Ok(Some(
            serde_json::from_slice(&b).with_context(|| format!("parse {}", p.display()))?,
        ))
    }

    /// Writes a new entry. Fails if one exists for this (market, round), so the
    /// agent can never make a second vote (and salt) for the same round.
    pub fn prepare(&self, e: &Entry) -> Result<()> {
        anyhow::ensure!(e.stage == Stage::Prepared, "new entries start Prepared");
        let p = self.path(e.market, e.round);
        if p.exists() {
            bail!(
                "outbox already has a vote for {} round {}",
                e.market,
                e.round
            );
        }
        write_atomic(&p, &serde_json::to_vec_pretty(e)?, true)
    }

    /// Saves a changed entry. The vote fields must not change.
    pub fn update(&self, e: &Entry) -> Result<()> {
        let old = self
            .get(e.market, e.round)?
            .context("update of a missing outbox entry")?;
        anyhow::ensure!(
            old.salt == e.salt
                && old.commit_hash == e.commit_hash
                && old.outcome == e.outcome
                && old.evidence_hash == e.evidence_hash,
            "outbox vote fields may not change"
        );
        write_atomic(
            &self.path(e.market, e.round),
            &serde_json::to_vec_pretty(e)?,
            true,
        )
    }

    /// All entries.
    pub fn all(&self) -> Result<Vec<Entry>> {
        let mut v = Vec::new();
        for d in std::fs::read_dir(&self.dir)? {
            let p = d?.path();
            let name = p
                .file_name()
                .map(|n| n.to_string_lossy().to_string())
                .unwrap_or_default();
            if name.starts_with('.') || !name.ends_with(".json") {
                continue;
            }
            let b = std::fs::read(&p)?;
            v.push(serde_json::from_slice(&b).with_context(|| format!("parse {}", p.display()))?);
        }
        v.sort_by_key(|e: &Entry| (e.market, e.round));
        Ok(v)
    }

    /// Entries of one market.
    pub fn of_market(&self, market: Address) -> Result<Vec<Entry>> {
        Ok(self
            .all()?
            .into_iter()
            .filter(|e| e.market == market)
            .collect())
    }
}
