//! The agent loop: draw the panel when a draw is due, find markets where the
//! owner holds seats in the commit phase, answer, write the outbox, commit,
//! reveal, finalize and claim.

use crate::abi::{SeerAgentRegistry, SeerNetPayouts, SeerNetVotes};
use crate::chain::{
    self, Chain, F_COMMITTED, F_REVEALED, F_SLASHED, NetMarket, P_CLAIMED, P_SEATED,
};
use crate::config::Config;
use crate::drand::BeaconSource;
use crate::evidence::{self, Citation, Evidence, Inference};
use crate::hashes::{self, NO, YES, outcome_name};
use crate::outbox::{self, ChainVote, Entry, Next, Outbox, Stage};
use crate::pipeline::{self, Decision, Fetcher, Question, Settings};
use crate::policy::{MarketFacts, Policy, Usage};
use crate::runner::Runner;
use crate::store::{MarketMeta, Store};
use crate::util::{day, rfc3339, write_atomic};
use alloy::primitives::{Address, B256, Bytes, keccak256};
use alloy::signers::local::PrivateKeySigner;
use anyhow::{Context, Result};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::time::Duration;

/// Longest time for the outbox step of one market (reads plus a commit or reveal).
const STEP_TIMEOUT: Duration = Duration::from_secs(600);

/// What one loop run did (for logs and tests).
#[derive(Debug, Default, Clone)]
pub struct Report {
    pub found: Vec<Address>,
    /// Panels this agent drew (it relayed the beacon).
    pub drawn: Vec<Address>,
    pub committed: Vec<(Address, u8)>,
    pub revealed: Vec<(Address, u8)>,
    pub finalized: Vec<Address>,
    pub claimed: Vec<Address>,
    /// noShow strikes this agent sent: (market, owner, round).
    pub no_shows: Vec<(Address, Address, u8)>,
    /// registry.sync(owner) was sent (the cool-off ended).
    pub synced: bool,
    pub skipped: Vec<(Address, String)>,
    pub errors: Vec<(Address, String)>,
}

/// Why the agent did not commit in a round. `retry` is true when the reason can
/// pass (a model or runner error, too few citations fetched, the daily vote cap):
/// a seated agent then tries again on a later tick, because no commit gives a
/// no-show strike.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Skip {
    pub why: String,
    pub retry: bool,
}

impl Skip {
    fn last(why: impl Into<String>) -> Self {
        Self {
            why: why.into(),
            retry: false,
        }
    }
    fn again(why: impl Into<String>) -> Self {
        Self {
            why: why.into(),
            retry: true,
        }
    }
}

/// Wait before the next try of a seated skip that can pass: 1, 2, 4 ... minutes,
/// at most 30 minutes.
pub fn retry_wait(tries: u32) -> u64 {
    (60u64 << tries.min(5)).min(1800)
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
    /// Where draw beacons come from (drand relays; tests set fixed ones).
    pub beacons: BeaconSource,
    /// Beacons that the panel accepted (round -> EIP-2537 signature).
    beacon_cache: HashMap<u64, Vec<u8>>,
    /// Seated skips to try again: (market, round) -> (tries, next try time).
    retry_at: HashMap<(Address, u8), (u32, u64)>,
    /// Registry LOCK (one seat) and MIN_STAKE.
    pub lock: u128,
    pub min_stake: u128,
    /// Registry SENIORITY (seconds from the join to the stake tree).
    pub seniority: u64,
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
        let mut chain = Chain::connect(&cfg, Some(signer)).await?;
        chain.check_chain_id().await?;
        chain.bind_net().await?;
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
        let reg = chain.registry();
        let seat = reg.LOCK().call().await?.to::<u128>();
        let min_stake = reg.MIN_STAKE().call().await?.to::<u128>();
        let seniority = reg.SENIORITY().call().await?;
        // bind_net filled panel and payouts; the policy checks use them.
        let cfg = chain.cfg.clone();
        let beacons = BeaconSource::http(&cfg.drand.urls, cfg.drand.timeout_secs);
        Ok(Self {
            _lock: lock,
            beacons,
            beacon_cache: HashMap::new(),
            retry_at: HashMap::new(),
            lock: seat,
            min_stake,
            seniority,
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
                    drawn = r.drawn.len(),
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

        // The registry is frozen while a draw of this slot is due: claims, strikes
        // and sync wait until the window ends.
        let frozen = self.chain.frozen().await.unwrap_or(true);
        if self.cfg.auto_sync
            && !frozen
            && let Err(e) = self.sync_owner(&mut rep).await
        {
            tracing::warn!("sync: {e:#}");
        }

        let markets: Vec<Address> = self
            .store
            .state
            .markets
            .iter()
            .filter(|(_, m)| !m.done)
            .map(|(a, _)| *a)
            .collect();

        // 3. Due draws of all markets first: a draw window is 10 minutes, and a
        // slow model run on one market must not make another market miss it.
        for &m in &markets {
            match tokio::time::timeout(STEP_TIMEOUT, self.draw_step(m, &mut rep)).await {
                Ok(Ok(())) => {}
                Ok(Err(e)) => tracing::warn!(market = %m, "draw: {e:#}"),
                Err(_) => {
                    tracing::warn!(market = %m, "draw step took longer than {STEP_TIMEOUT:?}")
                }
            }
        }

        // 4. Each market: a new vote, finalize, claim. Each has a time limit.
        let limit = STEP_TIMEOUT + Duration::from_secs(5 * self.cfg.runner.timeout_secs.max(10));
        for m in markets {
            match tokio::time::timeout(limit, self.market(m, latest, frozen, &mut rep)).await {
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
                no_shows_done: Default::default(),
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

    /// Draws the panel of one market if its draw is due.
    async fn draw_step(&mut self, m: Address, rep: &mut Report) -> Result<()> {
        let nm = self.chain.net_market(m).await?;
        if !nm.voting() || nm.drawn() || nm.draw_at == 0 {
            return Ok(());
        }
        let now = self.chain.chain_time().await?;
        self.maybe_draw(m, &nm, now, rep).await?;
        Ok(())
    }

    async fn market(
        &mut self,
        m: Address,
        latest: u64,
        frozen: bool,
        rep: &mut Report,
    ) -> Result<()> {
        let mut now = self.chain.chain_time().await?;
        let mut nm = self.chain.net_market(m).await?;

        // 1. Draw the panel if its draw is due (any agent may relay the beacon).
        // The commit phase starts at the draw block.
        if self.maybe_draw(m, &nm, now, rep).await? {
            now = self.chain.chain_time().await?;
            nm = self.chain.net_market(m).await?;
        }
        let st = self.chain.market_state(m).await?;
        let vote = self.chain.vote_of(m, self.owner).await?;
        let settled = self.chain.is_settled(m).await?;
        let can_commit = Self::can_commit(&nm, st.phase, settled);

        // 2. A new vote in this round? Only an owner with seats may commit.
        if can_commit && nm.commit_open(now) && self.outbox.get(m, nm.round)?.is_none() {
            let meta = self
                .store
                .state
                .markets
                .get(&m)
                .cloned()
                .context("unknown market")?;
            let key = (m, nm.round);
            let due = self.retry_at.get(&key).is_none_or(|(_, t)| now >= *t);
            if !meta.skipped.contains_key(&nm.round) && due {
                match self
                    .new_vote(m, &meta, &nm, &vote, st.deadline, now, latest)
                    .await?
                {
                    Ok(()) => {
                        self.retry_at.remove(&key);
                        rep.committed.push((m, nm.round));
                    }
                    Err(skip) => {
                        let why = skip.why;
                        if vote.seated_in(nm.round) && skip.retry {
                            // It can pass: try again later in the commit phase.
                            let e = self.retry_at.entry(key).or_insert((0, 0));
                            let wait = retry_wait(e.0);
                            e.0 += 1;
                            e.1 = now + wait;
                            tracing::warn!(
                                market = %m,
                                round = nm.round,
                                seats = vote.drawn,
                                "seated, not committed yet: {why}; next try in {wait} s"
                            );
                            rep.skipped.push((m, why));
                        } else {
                            if vote.seated_in(nm.round) {
                                tracing::warn!(
                                    market = %m,
                                    round = nm.round,
                                    seats = vote.drawn,
                                    "seated but skipped: {why}; no commit in this round gives a no-show strike"
                                );
                            } else {
                                tracing::info!(market = %m, round = nm.round, "skip: {why}");
                            }
                            self.retry_at.remove(&key);
                            rep.skipped.push((m, why.clone()));
                            if let Some(x) = self.store.state.markets.get_mut(&m) {
                                x.skipped.insert(nm.round, why);
                            }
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
                nm = self.chain.net_market(m).await?;
            }
        }

        // 4. Optional: strikes for seated owners that did not commit.
        if self.cfg.strike_no_shows
            && !frozen
            && let Err(e) = self.no_shows(m, &nm, now, rep).await
        {
            tracing::warn!(market = %m, "noShow: {e:#}");
        }

        // 5. Claim after the market is final (on SeerNetPayouts).
        if settled && (!nm.voting() || nm.round_over(now)) {
            let pos = self.position(m).await?;
            let open = pos & P_SEATED != 0 && pos & P_CLAIMED == 0;
            if open && self.cfg.auto_claim && !frozen {
                let call = SeerNetPayouts::claimCall {
                    market: m,
                    owner: self.owner,
                };
                let to = self.payouts_addr();
                match self.chain.simulate(to, &call).await {
                    Ok(()) => {
                        let mut u = self.store.state.usage.for_day(day(now));
                        self.chain.send(&self.policy, &mut u, to, call).await?;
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
            } else if !open && let Some(x) = self.store.state.markets.get_mut(&m) {
                // Never seated, or claimed. A winner can still take a share of
                // later money with `seer-agent claim --market`.
                x.done = true;
            }
        }
        Ok(())
    }

    fn payouts_addr(&self) -> Address {
        self.chain.cfg.payouts.unwrap_or_default()
    }

    /// The owner's position flags on a market (SeerNetPayouts P_*).
    async fn position(&self, m: Address) -> Result<u8> {
        let p = chain::retry("positionOf", 6, || async {
            Ok(self
                .chain
                .payouts()
                .positionOf(m, self.owner)
                .call()
                .await?)
        })
        .await?;
        Ok(p.flags)
    }

    /// This agent's wait after the beacon time before it relays a draw: a fixed
    /// part of draw_spread_secs from the operator key and the market, so agents
    /// do not all send at once. It always leaves 3 minutes of the window.
    pub fn draw_offset(&self, m: Address, nm: &NetMarket) -> u64 {
        let spread = self.cfg.draw_spread_secs;
        if spread == 0 {
            return 0;
        }
        let h = keccak256([self.operator.as_slice(), m.as_slice()].concat());
        let x = u64::from_be_bytes(h[..8].try_into().expect("8 bytes")) % (spread + 1);
        let bt = self
            .chain
            .clock
            .time_of(self.chain.clock.round_of(nm.draw_at));
        x.min(nm.draw_ends().saturating_sub(bt).saturating_sub(180))
    }

    /// Draws the panel of the current round when its draw window is open. Returns
    /// true if this agent sent the draw.
    async fn maybe_draw(
        &mut self,
        m: Address,
        nm: &NetMarket,
        now: u64,
        rep: &mut Report,
    ) -> Result<bool> {
        if !self.cfg.relay_draws || !nm.voting() || nm.drawn() || nm.draw_at == 0 {
            return Ok(false);
        }
        let br = self.chain.clock.round_of(nm.draw_at);
        let bt = self.chain.clock.time_of(br);
        if now < bt + self.draw_offset(m, nm) || now >= nm.draw_ends() {
            return Ok(false);
        }
        self.relay_draw(m, br, now, rep)
            .await
            .map(|_| true)
            .or_else(|e| {
                // Another agent may have drawn first, or an IMD answer came first.
                tracing::info!(market = %m, round = nm.round, "draw not sent: {e:#}");
                Ok(false)
            })
    }

    /// Sends votes.draw(market, sig) for beacon round `br` (see `send_draw`).
    pub async fn relay_draw(
        &mut self,
        m: Address,
        br: u64,
        now: u64,
        rep: &mut Report,
    ) -> Result<B256> {
        let mut u = self.store.state.usage.for_day(day(now));
        let r = send_draw(
            &self.chain,
            &self.policy,
            &mut u,
            &self.beacons,
            &mut self.beacon_cache,
            self.cfg.votes,
            m,
            br,
        )
        .await;
        self.store.state.usage = u;
        let tx = r?;
        rep.drawn.push(m);
        Ok(tx)
    }

    /// Sends noShow for each seated owner of a counted round that did not commit.
    async fn no_shows(
        &mut self,
        m: Address,
        nm: &NetMarket,
        now: u64,
        rep: &mut Report,
    ) -> Result<()> {
        for r in 0..=nm.round {
            let done = self
                .store
                .state
                .markets
                .get(&m)
                .is_some_and(|x| x.no_shows_done.contains(&r));
            // A round counts once it is over (finalize), or a running re-vote
            // after its commit phase. The contract decides; this only saves calls.
            let cur_ok = r < nm.round
                || !nm.voting()
                || (nm.revote == 1 && nm.drawn() && now >= nm.round_start + chain::COMMIT_PHASE);
            if done || !cur_ok {
                continue;
            }
            let (members, _) = self.chain.panel_of(m, r).await?;
            let mut all = true;
            for o in members {
                if o == self.owner {
                    continue;
                }
                let v = self.chain.vote_of(m, o).await?;
                let bit = 1u8 << r;
                if !v.seated_in(r) || (v.committed | v.struck) & bit != 0 {
                    continue;
                }
                let call = SeerNetVotes::noShowCall {
                    market: m,
                    owner: o,
                    round: r,
                };
                if self.chain.simulate(self.cfg.votes, &call).await.is_err() {
                    all = false;
                    continue;
                }
                let mut u = self.store.state.usage.for_day(day(now));
                let sent = self
                    .chain
                    .send(&self.policy, &mut u, self.cfg.votes, call)
                    .await;
                self.store.state.usage = u;
                match sent {
                    Ok(_) => rep.no_shows.push((m, o, r)),
                    Err(e) => {
                        all = false;
                        tracing::warn!(market = %m, owner = %o, round = r, "noShow: {e:#}");
                    }
                }
            }
            if all && let Some(x) = self.store.state.markets.get_mut(&m) {
                x.no_shows_done.insert(r);
            }
        }
        Ok(())
    }

    /// registry.sync(owner) when the owner's cool-off ended and the stake tree
    /// does not have its weight yet.
    async fn sync_owner(&mut self, rep: &mut Report) -> Result<()> {
        let now = self.chain.chain_time().await?;
        let a = self.chain.agent_rec(self.owner).await?;
        if !a.needs_sync(self.min_stake, self.seniority, now) {
            return Ok(());
        }
        let call = SeerAgentRegistry::syncCall { owner: self.owner };
        self.chain
            .simulate(self.cfg.registry, &call)
            .await
            .context("sync simulation")?;
        let mut u = self.store.state.usage.for_day(day(now));
        let r = self
            .chain
            .send(&self.policy, &mut u, self.cfg.registry, call)
            .await;
        self.store.state.usage = u;
        r?;
        tracing::info!(owner = %self.owner, "synced: back in the stake tree");
        rep.synced = true;
        Ok(())
    }

    /// Runs the pipeline and commits. Ok(Err(skip)) means no commit now.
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
    ) -> Result<std::result::Result<(), Skip>> {
        if !vote.seated_in(nm.round) {
            return Ok(Err(Skip::last(format!(
                "not seated in round {} ({} seats, {} agents drawn)",
                nm.round, nm.filled, nm.agents_drawn
            ))));
        }
        let left = (nm.round_start + chain::COMMIT_PHASE).saturating_sub(now);
        if left < self.cfg.min_commit_left_secs {
            return Ok(Err(Skip::last(format!(
                "only {left} s left in the commit phase"
            ))));
        }
        if vote.flags & F_SLASHED != 0 {
            return Ok(Err(Skip::last("barred from this market (leak)")));
        }
        if vote.flags & F_COMMITTED != 0 && vote.flags & F_REVEALED == 0 && vote.round < nm.round {
            return Ok(Err(Skip::last("missed a reveal on this market")));
        }
        if keccak256(&meta.question) != nm.question_hash {
            return Ok(Err(Skip::last(
                "question bytes do not match the market's question hash",
            )));
        }
        let text = String::from_utf8_lossy(&meta.question).into_owned();
        let usage = self.store.state.usage.for_day(day(now));
        let why = self.policy.market_filter(
            &MarketFacts {
                market: m,
                question: &text,
                bounty: meta.bounty,
            },
            usage,
        );
        if !why.is_empty() {
            // Only the daily vote cap passes by itself (at the next UTC day).
            let cap = why.iter().all(|w| w.starts_with("max_votes_per_day"));
            let text = format!("policy: {}", why.join("; "));
            return Ok(Err(if cap {
                Skip::again(text)
            } else {
                Skip::last(text)
            }));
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
            // A model, runner or network error, or an unsure answer: another run
            // can give a vote.
            Decision::Skip(why) => return Ok(Err(Skip::again(why))),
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
            return Ok(Err(Skip::again(format!(
                "{} citations could be fetched, {} needed",
                citations.len(),
                self.cfg.pipeline.min_citations
            ))));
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

    /// Claims on one market, or on every known market with a lock. Each line
    /// gives the result, the seats and the pay.
    pub async fn claim(&mut self, only: Option<Address>) -> Result<Vec<(Address, String)>> {
        let mut out = Vec::new();
        let list: Vec<Address> = match only {
            Some(m) => vec![m],
            None => self.store.state.markets.keys().copied().collect(),
        };
        let to = self.payouts_addr();
        for m in list {
            let call = SeerNetPayouts::claimCall {
                market: m,
                owner: self.owner,
            };
            match self.chain.simulate(to, &call).await {
                Ok(()) => {
                    let now = self.chain.chain_time().await?;
                    let mut u = self.store.state.usage.for_day(day(now));
                    let tx = self.chain.send(&self.policy, &mut u, to, call).await;
                    self.store.state.usage = u;
                    self.store.save()?;
                    out.push((
                        m,
                        match tx {
                            Ok(h) => match self.claimed_line(h).await {
                                Ok(s) => format!("{s} (tx {h})"),
                                Err(_) => format!("claimed in {h}"),
                            },
                            Err(e) => format!("error: {e:#}"),
                        },
                    ));
                }
                Err(e) => {
                    let why = if self.chain.frozen().await.unwrap_or(false) {
                        "the registry is frozen for a draw: try again after the draw window".into()
                    } else {
                        short(&e)
                    };
                    out.push((m, format!("nothing to claim now ({why})")))
                }
            }
        }
        Ok(out)
    }

    /// "result, seats, pay" from the Claimed log of a claim transaction.
    async fn claimed_line(&self, tx: B256) -> Result<String> {
        use alloy::providers::Provider;
        let r = self
            .chain
            .provider
            .get_transaction_receipt(tx)
            .await?
            .context("no receipt")?;
        for l in r.inner.logs() {
            if let Ok(d) = l.log_decode::<SeerNetPayouts::Claimed>() {
                let c = d.inner.data;
                return Ok(format!(
                    "{}, {} seats, paid {}",
                    result_name(c.result),
                    c.seats,
                    crate::util::fmt_units6(c.paid.to::<u128>())
                ));
            }
        }
        anyhow::bail!("no Claimed log")
    }
}

/// A beacon signature for round `br` that the panel accepts: each relay's answer
/// is checked with an eth_call of panel.verifyBeacon (the on-chain BLS check, no
/// transaction). A relay that gives a bad signature is passed over, and the next
/// relay is asked.
pub async fn verified_beacon(chain: &Chain, beacons: &BeaconSource, br: u64) -> Result<Vec<u8>> {
    let mut start = 0;
    let mut bad = Vec::new();
    loop {
        let (sig, i) = match beacons.sig_from(br, start).await {
            Ok(x) => x,
            Err(e) if bad.is_empty() => return Err(e),
            Err(e) => anyhow::bail!("{e:#}; bad signatures: {}", bad.join("; ")),
        };
        match chain
            .panel()
            .verifyBeacon(br, Bytes::from(sig.clone()))
            .call()
            .await
        {
            Ok(_) => return Ok(sig),
            Err(e) => {
                tracing::warn!(
                    beacon_round = br,
                    relay = i,
                    "beacon refused by the panel: {e}"
                );
                bad.push(format!("relay {i}: {e}"));
                start = i + 1;
            }
        }
    }
}

/// Sends votes.draw(market, sig) for beacon round `br`. The signature is empty
/// when the panel has this beacon already (another market of the slot). Only a
/// signature that the panel accepted goes in `cache`. It needs no agent home, so
/// the `draw` command can run while the service runs.
#[allow(clippy::too_many_arguments)]
pub async fn send_draw(
    chain: &Chain,
    policy: &Policy,
    usage: &mut Usage,
    beacons: &BeaconSource,
    cache: &mut HashMap<u64, Vec<u8>>,
    votes: Address,
    m: Address,
    br: u64,
) -> Result<B256> {
    let have = chain::retry("panel.beacon", 6, || async {
        Ok(chain.panel().beacon(br).call().await?)
    })
    .await?;
    let sig = if have != B256::ZERO {
        Bytes::new()
    } else if let Some(s) = cache.get(&br) {
        Bytes::from(s.clone())
    } else {
        let s = verified_beacon(chain, beacons, br).await?;
        if cache.len() > 64 {
            cache.clear();
        }
        cache.insert(br, s.clone());
        Bytes::from(s)
    };
    let call = SeerNetVotes::drawCall { market: m, sig };
    chain
        .simulate(votes, &call)
        .await
        .context("draw simulation")?;
    let tx = chain.send(policy, usage, votes, call).await?;
    tracing::info!(market = %m, beacon_round = br, %tx, "panel drawn");
    Ok(tx)
}

/// Name of a claim result code (SeerNetVotes C_*).
pub fn result_name(r: u8) -> &'static str {
    match r {
        0 => "payout",
        1 => "win",
        2 => "wrong",
        3 => "missed reveal",
        4 => "neutral",
        5 => "reversed",
        6 => "leak",
        7 => "no-show",
        _ => "unknown",
    }
}

fn short(e: &anyhow::Error) -> String {
    let s = format!("{e}");
    s.chars().take(160).collect()
}
