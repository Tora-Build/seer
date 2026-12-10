//! The agent loop: find markets in their commit phase, answer, write the outbox,
//! commit, reveal, finalize and claim.

use crate::abi::SeerNetVotes;
use crate::chain::{self, Chain, F_COMMITTED, F_LOCKED, F_REVEALED, F_SLASHED, NetMarket};
use crate::config::Config;
use crate::evidence::{self, Citation, Evidence, Inference};
use crate::hashes::{self, NO, YES, outcome_name};
use crate::outbox::{self, ChainVote, Entry, Next, Outbox, Stage};
use crate::pipeline::{self, Decision, Fetcher, Question, Settings};
use crate::policy::{MarketFacts, Policy};
use crate::runner::Runner;
use crate::store::{MarketMeta, Store};
use crate::util::{day, rfc3339, write_atomic};
use alloy::primitives::{Address, B256, keccak256};
use alloy::signers::local::PrivateKeySigner;
use anyhow::{Context, Result};
use std::path::{Path, PathBuf};
use std::time::Duration;

/// Longest time for the outbox step of one market (reads plus a commit or reveal).
const STEP_TIMEOUT: Duration = Duration::from_secs(600);

/// What one loop run did (for logs and tests).
#[derive(Debug, Default, Clone)]
pub struct Report {
    pub found: Vec<Address>,
    pub committed: Vec<(Address, u8)>,
    pub revealed: Vec<(Address, u8)>,
    pub finalized: Vec<Address>,
    pub claimed: Vec<Address>,
    pub skipped: Vec<(Address, String)>,
    pub errors: Vec<(Address, String)>,
}

pub struct Agent {
    pub cfg: Config,
    pub home: PathBuf,
    pub policy: Policy,
    pub chain: Chain,
    pub runner: Runner,
    pub fetcher: Fetcher,
    pub outbox: Outbox,
    pub store: Store,
    pub owner: Address,
    pub operator: Address,
    /// The single-instance lock of `home` (held while the agent lives).
    _lock: std::fs::File,
}

impl Agent {
    pub async fn new(
        home: &Path,
        cfg: Config,
        policy: Policy,
        signer: PrivateKeySigner,
        runner: Runner,
        fetcher: Fetcher,
    ) -> Result<Self> {
        let lock = crate::util::lock_home(home)?;
        // A scan from block 0 on a long chain takes very long; it delays reveals.
        anyhow::ensure!(
            cfg.from_block != 0 || cfg.chain_id == 31337,
            "set from_block in config.toml to the deploy block of the votes contract"
        );
        let operator = signer.address();
        let mask = crate::outbox::mask_key(signer.to_bytes());
        let chain = Chain::connect(&cfg, Some(signer)).await?;
        chain.check_chain_id().await?;
        let owner = chain
            .owner_of(operator)
            .await
            .context("the registry does not know this operator: join and bind it first")?;
        if let Some(o) = cfg.owner {
            anyhow::ensure!(
                o == owner,
                "config owner {o} is not the registry owner {owner} of this operator"
            );
        }
        Ok(Self {
            _lock: lock,
            outbox: Outbox::open_masked(&home.join("outbox"), mask)?,
            store: Store::open(home)?,
            home: home.to_path_buf(),
            cfg,
            policy,
            chain,
            runner,
            fetcher,
            owner,
            operator,
        })
    }

    fn evidence_path(&self, name: &str) -> PathBuf {
        self.home.join("evidence").join(name)
    }

    /// Runs forever, one tick every poll_secs. Stops on Ctrl-C.
    pub async fn run_forever(&mut self) -> Result<()> {
        loop {
            match self.tick().await {
                Ok(r) => tracing::info!(
                    found = r.found.len(),
                    committed = r.committed.len(),
                    revealed = r.revealed.len(),
                    finalized = r.finalized.len(),
                    claimed = r.claimed.len(),
                    skipped = r.skipped.len(),
                    errors = r.errors.len(),
                    "tick"
                ),
                Err(e) => tracing::error!("tick: {e:#}"),
            }
            tokio::select! {
                _ = tokio::signal::ctrl_c() => { tracing::info!("stop"); return Ok(()); }
                _ = tokio::time::sleep(std::time::Duration::from_secs(self.cfg.poll_secs.max(5))) => {}
            }
        }
    }

    /// One pass over all known markets. Due commits and reveals come first: a log
    /// scan problem or a slow model run on one market never delays them.
    pub async fn tick(&mut self) -> Result<Report> {
        let mut rep = Report::default();

        // 1. The outbox: commits and reveals that are due.
        let pending: std::collections::BTreeSet<Address> = self
            .outbox
            .all()?
            .into_iter()
            .filter(|e| matches!(e.stage, Stage::Prepared | Stage::Committed))
            .map(|e| e.market)
            .collect();
        for m in pending {
            match tokio::time::timeout(STEP_TIMEOUT, self.outbox_step(m, &mut rep)).await {
                Ok(Ok(())) => {}
                Ok(Err(e)) => {
                    tracing::warn!(market = %m, "outbox: {e:#}");
                    rep.errors.push((m, format!("outbox: {e:#}")));
                }
                Err(_) => {
                    tracing::warn!(market = %m, "outbox step took longer than {STEP_TIMEOUT:?}");
                    rep.errors.push((m, "outbox step timed out".into()));
                }
            }
        }

        // 2. New markets. Progress is saved even when the scan stops early.
        let latest = self.chain.latest_block().await?;
        let from = self.store.state.cursor.max(self.cfg.from_block);
        if from <= latest {
            let scan = self.chain.scan_opened_partial(from, latest, None).await;
            for o in scan.found {
                rep.found.push(o.market);
                self.add_market(o);
            }
            self.store.state.cursor = scan.next;
            self.store.save()?;
            if let Some(e) = scan.error {
                tracing::warn!("scan: {e:#}; next try from block {}", scan.next);
            }
        }
        if let Err(e) = self.read_feed(latest, &mut rep).await {
            tracing::warn!("feed: {e:#}");
        }

        // 3. Each market: a new vote, finalize, claim. Each has a time limit.
        let markets: Vec<Address> = self
            .store
            .state
            .markets
            .iter()
            .filter(|(_, m)| !m.done)
            .map(|(a, _)| *a)
            .collect();
        let limit = STEP_TIMEOUT + Duration::from_secs(5 * self.cfg.runner.timeout_secs.max(10));
        for m in markets {
            match tokio::time::timeout(limit, self.market(m, latest, &mut rep)).await {
                Ok(Ok(())) => {}
                Ok(Err(e)) => {
                    tracing::warn!(market = %m, "{e:#}");
                    rep.errors.push((m, format!("{e:#}")));
                }
                Err(_) => {
                    tracing::warn!(market = %m, "market step took longer than {limit:?}");
                    rep.errors.push((m, "market step timed out".into()));
                }
            }
            self.store.save()?;
        }
        Ok(rep)
    }

    fn add_market(&mut self, o: chain::Opened) {
        self.store
            .state
            .markets
            .entry(o.market)
            .or_insert(MarketMeta {
                question: o.question,
                question_hash: o.question_hash,
                spec_hash: o.spec_hash,
                resolve_after: o.resolve_after,
                bounty: o.bounty,
                block: o.block,
                done: false,
                skipped: Default::default(),
            });
    }

    /// Optional fast feed. It only adds market addresses; the chain is the truth.
    async fn read_feed(&mut self, latest: u64, rep: &mut Report) -> Result<()> {
        let Some(url) = self.cfg.feed_url.clone() else {
            return Ok(());
        };
        let v: serde_json::Value = reqwest::Client::builder()
            .timeout(std::time::Duration::from_secs(15))
            .build()?
            .get(&url)
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        let list = v.get("markets").cloned().unwrap_or(v);
        let mut new = Vec::new();
        for x in list.as_array().cloned().unwrap_or_default() {
            let s = x
                .as_str()
                .map(String::from)
                .or_else(|| x["market"].as_str().map(String::from));
            if let Some(a) = s.and_then(|s| s.parse::<Address>().ok())
                && !self.store.state.markets.contains_key(&a)
            {
                new.push(a);
            }
        }
        for a in new.into_iter().take(20) {
            // Scan each address in full once; after a miss, only the new blocks.
            let from = self
                .store
                .state
                .feed_seen
                .get(&a)
                .copied()
                .unwrap_or(self.cfg.from_block);
            if from > latest {
                continue;
            }
            let found = self.chain.scan_opened(from, latest, Some(a)).await?;
            if found.is_empty() {
                let seen = &mut self.store.state.feed_seen;
                if seen.len() >= 10_000 && !seen.contains_key(&a) {
                    seen.pop_first();
                }
                seen.insert(a, latest + 1);
            } else {
                self.store.state.feed_seen.remove(&a);
            }
            for o in found {
                rep.found.push(o.market);
                self.add_market(o);
            }
        }
        Ok(())
    }

    /// Can a commit land now (SeerNetVotes.commitVote's phase check)?
    fn can_commit(nm: &NetMarket, phase: u8, settled: bool) -> bool {
        if nm.revote == 1 {
            !settled
        } else {
            nm.state == chain::NS_VOTING && phase == chain::V4_ACTIVE
        }
    }

    /// Finishes what the outbox has for one market: commit, reveal, or mark.
    async fn outbox_step(&mut self, m: Address, rep: &mut Report) -> Result<()> {
        let now = self.chain.chain_time().await?;
        let nm = self.chain.net_market(m).await?;
        let st = self.chain.market_state(m).await?;
        let vote = self.chain.vote_of(m, self.owner).await?;
        let settled = self.chain.is_settled(m).await?;
        let can_commit = Self::can_commit(&nm, st.phase, settled);
        for mut e in self.outbox.of_market(m)? {
            if !matches!(e.stage, Stage::Prepared | Stage::Committed) {
                continue;
            }
            let cur = e.round == nm.round;
            let in_commit = cur && can_commit && nm.commit_open(now);
            let in_reveal = cur && nm.reveal_open(now);
            let cv = ChainVote {
                commit_hash: vote.commit_hash,
                round: vote.round,
                committed: vote.flags & F_COMMITTED != 0,
                revealed: vote.flags & F_REVEALED != 0,
            };
            match outbox::next(&e, &cv, in_commit, in_reveal) {
                Next::SendCommit => {
                    let tx = self.send_commit(&e).await?;
                    e.stage = Stage::Committed;
                    e.commit_tx = Some(tx);
                    self.outbox.update(&e)?;
                    rep.committed.push((m, e.round));
                }
                Next::MarkCommitted => {
                    e.stage = Stage::Committed;
                    self.outbox.update(&e)?;
                }
                Next::SendReveal => {
                    let tx = self.send_reveal(&e).await?;
                    e.stage = Stage::Revealed;
                    e.reveal_tx = Some(tx);
                    self.outbox.update(&e)?;
                    rep.revealed.push((m, e.round));
                }
                Next::MarkRevealed => {
                    e.stage = Stage::Revealed;
                    self.outbox.update(&e)?;
                }
                Next::Abandon => {
                    tracing::warn!(market = %m, round = e.round, "outbox entry abandoned");
                    e.stage = Stage::Abandoned;
                    e.note = Some(format!("abandoned at {}", rfc3339(now)));
                    self.outbox.update(&e)?;
                }
                Next::Wait | Next::Done => {}
            }
        }
        Ok(())
    }

    async fn market(&mut self, m: Address, latest: u64, rep: &mut Report) -> Result<()> {
        let now = self.chain.chain_time().await?;
        let nm = self.chain.net_market(m).await?;
        let st = self.chain.market_state(m).await?;
        let vote = self.chain.vote_of(m, self.owner).await?;
        let settled = self.chain.is_settled(m).await?;
        let can_commit = Self::can_commit(&nm, st.phase, settled);

        // 2. A new vote in this round?
        if can_commit && nm.commit_open(now) && self.outbox.get(m, nm.round)?.is_none() {
            let meta = self
                .store
                .state
                .markets
                .get(&m)
                .cloned()
                .context("unknown market")?;
            if !meta.skipped.contains_key(&nm.round) {
                match self
                    .new_vote(m, &meta, &nm, &vote, st.deadline, now, latest)
                    .await?
                {
                    Ok(()) => rep.committed.push((m, nm.round)),
                    Err(why) => {
                        tracing::info!(market = %m, round = nm.round, "skip: {why}");
                        rep.skipped.push((m, why.clone()));
                        if let Some(x) = self.store.state.markets.get_mut(&m) {
                            x.skipped.insert(nm.round, why);
                        }
                    }
                }
            }
        }

        // 3. Finalize a round we voted in, if nobody did.
        if self.cfg.auto_finalize && nm.voting() && nm.round_over(now) {
            let ours = self
                .outbox
                .get(m, nm.round)?
                .is_some_and(|e| e.stage == Stage::Revealed);
            let call = SeerNetVotes::finalizeCall { market: m };
            if ours && self.chain.simulate(self.cfg.votes, &call).await.is_ok() {
                let mut u = self.store.state.usage.for_day(day(now));
                self.chain
                    .send(&self.policy, &mut u, self.cfg.votes, call)
                    .await?;
                self.store.state.usage = u;
                rep.finalized.push(m);
            }
        }

        // 4. Claim after the market is final.
        if settled && (!nm.voting() || nm.round_over(now)) {
            if vote.flags & F_LOCKED != 0 && self.cfg.auto_claim {
                let call = SeerNetVotes::claimCall {
                    market: m,
                    owner: self.owner,
                };
                match self.chain.simulate(self.cfg.votes, &call).await {
                    Ok(()) => {
                        let mut u = self.store.state.usage.for_day(day(now));
                        self.chain
                            .send(&self.policy, &mut u, self.cfg.votes, call)
                            .await?;
                        self.store.state.usage = u;
                        rep.claimed.push(m);
                        for mut e in self.outbox.of_market(m)? {
                            if e.stage == Stage::Revealed {
                                e.stage = Stage::Claimed;
                                self.outbox.update(&e)?;
                            }
                        }
                    }
                    Err(e) => tracing::debug!(market = %m, "claim not ready: {e:#}"),
                }
            } else if vote.flags & F_LOCKED == 0
                && let Some(x) = self.store.state.markets.get_mut(&m)
            {
                // Nothing locked here. A winner can still take a share of later
                // money with `seer-agent claim --market`.
                x.done = true;
            }
        }
        Ok(())
    }

    /// Runs the pipeline and commits. Ok(Err(reason)) means skip.
    #[allow(clippy::too_many_arguments)]
    async fn new_vote(
        &mut self,
        m: Address,
        meta: &MarketMeta,
        nm: &NetMarket,
        vote: &chain::Vote,
        deadline: u64,
        now: u64,
        latest: u64,
    ) -> Result<std::result::Result<(), String>> {
        let left = (nm.round_start + chain::COMMIT_PHASE).saturating_sub(now);
        if left < self.cfg.min_commit_left_secs {
            return Ok(Err(format!("only {left} s left in the commit phase")));
        }
        if vote.flags & F_SLASHED != 0 {
            return Ok(Err("barred from this market (leak)".into()));
        }
        if vote.flags & F_COMMITTED != 0 && vote.flags & F_REVEALED == 0 && vote.round < nm.round {
            return Ok(Err("missed a reveal on this market".into()));
        }
        if vote.flags & F_LOCKED == 0 {
            let ok = self
                .chain
                .registry()
                .eligible(self.owner, deadline)
                .call()
                .await?;
            if !ok {
                return Ok(Err(
                    "owner is not eligible (stake, lock room, seniority, cool-off or exit)".into(),
                ));
            }
        }
        if keccak256(&meta.question) != nm.question_hash {
            return Ok(Err(
                "question bytes do not match the market's question hash".into(),
            ));
        }
        let text = String::from_utf8_lossy(&meta.question).into_owned();
        let usage = self.store.state.usage.for_day(day(now));
        let why = self.policy.market_filter(
            &MarketFacts {
                market: m,
                question: &text,
                bounty: nm.bounty,
            },
            usage,
        );
        if !why.is_empty() {
            return Ok(Err(format!("policy: {}", why.join("; "))));
        }

        let q = Question {
            text,
            clarifications: self
                .chain
                .clarifications(m, meta.block, latest)
                .await
                .unwrap_or_default(),
            now,
            deadline,
            resolve_after: nm.resolve_after,
            round_start: nm.round_start,
        };
        let settings = Settings {
            min_citations: self.cfg.pipeline.min_citations,
            both_ways: self.cfg.pipeline.both_ways,
        };
        let a = match pipeline::decide(&self.runner, &q, &settings).await {
            Decision::Vote(a) => a,
            Decision::Skip(why) => return Ok(Err(why)),
        };

        // Hash each cited page ourselves. Drop the ones we cannot get. The URLs come
        // from the model, which a stranger's question can steer: never send a
        // secret of an open vote out in a URL.
        let secrets = self.outbox.secrets()?;
        let mut citations = Vec::new();
        for c in &a.citations {
            if let Some(why) = pipeline::unsafe_url(&c.url, &secrets) {
                tracing::warn!(url = %c.url, "citation refused: {why}");
                continue;
            }
            match self.fetcher.fetch(&c.url).await {
                Ok((h, host)) => citations.push(Citation {
                    url: c.url.clone(),
                    content_hash: h,
                    content_hash_algo: "sha256".into(),
                    content_normalization: "raw-bytes".into(),
                    retrieved_at: rfc3339(crate::util::now()),
                    published_at: c
                        .published_at
                        .clone()
                        .filter(|s| !s.is_empty())
                        .map(|s| s.chars().take(64).collect()),
                    archive_url: None,
                    quote: c.quote.clone(),
                    source_domain: host,
                    attestation: None,
                }),
                Err(e) => tracing::info!(url = %c.url, "citation dropped: {e:#}"),
            }
        }
        if (a.outcome == YES || a.outcome == NO)
            && citations.len() < self.cfg.pipeline.min_citations
        {
            return Ok(Err(format!(
                "{} citations could be fetched, {} needed",
                citations.len(),
                self.cfg.pipeline.min_citations
            )));
        }

        let ev = Evidence {
            schema: evidence::SCHEMA_ID.into(),
            version: 1,
            chain_id: self.cfg.chain_id,
            votes: self.cfg.votes,
            market: m,
            round: nm.round,
            question_hash: nm.question_hash,
            outcome: outcome_name(a.outcome).into(),
            summary: a.summary.clone(),
            confidence_bps: a.confidence_bps,
            predicted_share_bps: None,
            citations,
            inference: Inference {
                model: a.model.clone(),
                model_version: self.cfg.runner.model_version.clone(),
                model_family: self.cfg.runner.kind.clone(),
                provider: self
                    .cfg
                    .runner
                    .provider
                    .clone()
                    .unwrap_or(a.provider.clone()),
                prompt_hash: a.prompt_hash,
                output_hash: a.output_hash,
                run_log_uri: None,
            },
            pipeline: self.cfg.pipeline.name.clone(),
            created_at: rfc3339(crate::util::now()),
        };
        let (canon, ev_hash) = ev.seal()?;
        // Named by its hash: another process can never write over the file that
        // a commit points to.
        let file = format!("{m:#x}-r{}-{}.json", nm.round, hex::encode(ev_hash));
        write_atomic(&self.evidence_path(&file), canon.as_bytes(), false)?;

        let salt = crate::owner::random_b256();
        let h = hashes::commit_hash(
            self.owner,
            self.cfg.votes,
            self.cfg.chain_id,
            m,
            nm.question_hash,
            nm.clarifications_root,
            a.outcome,
            ev_hash,
            salt,
        );
        // The contract must agree before we risk a lock.
        let onchain = self
            .chain
            .votes()
            .commitHashOf(self.owner, m, a.outcome, ev_hash, salt)
            .call()
            .await?;
        anyhow::ensure!(
            onchain == h,
            "commit hash mismatch: local {h}, contract {onchain}"
        );

        let mut e = Entry {
            market: m,
            round: nm.round,
            owner: self.owner,
            outcome: a.outcome,
            salt,
            evidence_hash: ev_hash,
            commit_hash: h,
            evidence_file: file,
            stage: Stage::Prepared,
            commit_tx: None,
            reveal_tx: None,
            note: None,
            created_at: crate::util::now(),
            masked: false,
        };
        // The outbox first, on disk, then the chain.
        self.outbox.prepare(&e)?;
        let mut u = self.store.state.usage.for_day(day(now));
        u.votes += 1;
        self.store.state.usage = u;
        self.store.save()?;
        let tx = self.send_commit(&e).await?;
        e.stage = Stage::Committed;
        e.commit_tx = Some(tx);
        self.outbox.update(&e)?;
        tracing::info!(market = %m, round = nm.round, outcome = outcome_name(a.outcome), "committed");
        Ok(Ok(()))
    }

    async fn send_commit(&mut self, e: &Entry) -> Result<B256> {
        let now = self.chain.chain_time().await?;
        let mut u = self.store.state.usage.for_day(day(now));
        let r = self
            .chain
            .send(
                &self.policy,
                &mut u,
                self.cfg.votes,
                SeerNetVotes::commitVoteCall {
                    market: e.market,
                    h: e.commit_hash,
                },
            )
            .await;
        self.store.state.usage = u;
        r
    }

    async fn send_reveal(&mut self, e: &Entry) -> Result<B256> {
        // The reveal needs only the outbox fields. A missing or changed evidence
        // file only means no upload and an empty URI: never a missed reveal.
        let checked = std::fs::read(self.evidence_path(&e.evidence_file))
            .with_context(|| format!("read evidence {}", e.evidence_file))
            .and_then(|b| evidence::load_checked(&b, e.evidence_hash).map(|(_, c)| c));
        let uri = match checked {
            Ok(canon) => self
                .upload(&canon, e.evidence_hash)
                .await
                .unwrap_or_else(|err| {
                    tracing::warn!("evidence upload failed: {err:#}");
                    String::new()
                }),
            Err(err) => {
                tracing::warn!(market = %e.market, "evidence file: {err:#}; reveal with no URI");
                String::new()
            }
        };
        let now = self.chain.chain_time().await?;
        let mut u = self.store.state.usage.for_day(day(now));
        let r = self
            .chain
            .send(
                &self.policy,
                &mut u,
                self.cfg.votes,
                SeerNetVotes::revealVoteCall {
                    market: e.market,
                    outcome: e.outcome,
                    evidenceHash: e.evidence_hash,
                    salt: e.salt,
                    evidenceURI: uri,
                },
            )
            .await;
        self.store.state.usage = u;
        r
    }

    /// Uploads the evidence (at reveal time, never before) and returns its URI.
    async fn upload(&self, canon: &str, hash: B256) -> Result<String> {
        let base = self
            .cfg
            .evidence_base_url
            .clone()
            .map(|b| format!("{}/{hash}", b.trim_end_matches('/')));
        let Some(url) = &self.cfg.evidence_upload_url else {
            return Ok(base.unwrap_or_default());
        };
        let resp = reqwest::Client::builder()
            .timeout(std::time::Duration::from_secs(30))
            .build()?
            .post(url)
            .header("content-type", "application/json")
            .body(canon.to_string())
            .send()
            .await?
            .error_for_status()?;
        let v: serde_json::Value = resp.json().await.unwrap_or_default();
        Ok(v["uri"]
            .as_str()
            .map(String::from)
            .or(base)
            .unwrap_or_default())
    }

    /// Claims on one market, or on every known market with a lock.
    pub async fn claim(&mut self, only: Option<Address>) -> Result<Vec<(Address, String)>> {
        let mut out = Vec::new();
        let list: Vec<Address> = match only {
            Some(m) => vec![m],
            None => self.store.state.markets.keys().copied().collect(),
        };
        for m in list {
            let call = SeerNetVotes::claimCall {
                market: m,
                owner: self.owner,
            };
            match self.chain.simulate(self.cfg.votes, &call).await {
                Ok(()) => {
                    let now = self.chain.chain_time().await?;
                    let mut u = self.store.state.usage.for_day(day(now));
                    let tx = self
                        .chain
                        .send(&self.policy, &mut u, self.cfg.votes, call)
                        .await;
                    self.store.state.usage = u;
                    self.store.save()?;
                    out.push((
                        m,
                        match tx {
                            Ok(h) => format!("claimed in {h}"),
                            Err(e) => format!("error: {e:#}"),
                        },
                    ));
                }
                Err(e) => out.push((m, format!("nothing to claim now ({})", short(&e)))),
            }
        }
        Ok(out)
    }
}

fn short(e: &anyhow::Error) -> String {
    let s = format!("{e}");
    s.chars().take(160).collect()
}
