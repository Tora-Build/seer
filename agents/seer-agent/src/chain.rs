//! Chain access: reads, chunked log scans with backoff, and policy-checked sends.

use crate::abi::{
    ITruthMarket, SeerAgentRegistry, SeerNetAdjudicator, SeerNetPanel, SeerNetPayouts, SeerNetVotes,
};
use crate::config::Config;
use crate::policy::{Policy, Usage};
use alloy::network::EthereumWallet;
use alloy::primitives::{Address, B256, Bytes, U256, keccak256};
use alloy::providers::{DynProvider, Provider, ProviderBuilder};
use alloy::rpc::types::{Filter, TransactionRequest};
use alloy::signers::local::PrivateKeySigner;
use alloy::sol_types::{SolCall, SolEvent};
use anyhow::{Context, Result, bail};
use std::future::Future;
use std::time::Duration;

/// SeerNetVotes timing (constants in the contract).
pub const COMMIT_PHASE: u64 = 12 * 3600;
pub const REVEAL_PHASE: u64 = 6 * 3600;
pub const ROUND: u64 = COMMIT_PHASE + REVEAL_PHASE;
/// Panel timing (NetTime in the contracts): draws are at whole hours; the beacon
/// round is at the slot start plus DRAW_DELAY; the draw window ends DRAW_WINDOW
/// after the slot start.
pub const SLOT: u64 = 3600;
pub const DRAW_DELAY: u64 = 60;
pub const DRAW_WINDOW: u64 = 600;
/// Seats per round, and in a re-vote.
pub const K: u8 = 7;
pub const REVOTE_K: u8 = 15;
/// Seats that must reveal for an answer (normal round, re-vote).
pub const MIN_SEATS: u16 = 5;
pub const MIN_RESEATS: u16 = 11;
/// Free stake (in seats) the runbook asks for: room for a full re-vote.
pub const ROOM_SEATS: u128 = 15;

/// NetState values.
pub const NS_VOTING: u8 = 1;
pub const NS_ATTESTED: u8 = 2;
/// V4 phases.
pub const V4_ACTIVE: u8 = 1;
pub const V4_SETTLED: u8 = 4;
/// Vote flags (SeerNetVotes F_*).
pub const F_COMMITTED: u8 = 2;
pub const F_REVEALED: u8 = 4;
pub const F_SLASHED: u8 = 8;
/// Position flags (SeerNetPayouts P_*).
pub const P_SEATED: u8 = 1;
pub const P_CLAIMED: u8 = 2;
pub const P_WINNER: u8 = 4;

/// Longest wait for a receipt. After it, the send gives an error, and the next tick
/// reads the chain (voteOf) to see if the transaction landed.
pub const RECEIPT_TIMEOUT: Duration = Duration::from_secs(180);

/// Failed eth_getLogs calls in a row before a scan stops for this tick.
pub const LOG_TRIES: u32 = 13;

/// Backoff from 0.128 s, doubling, up to about 131 s (uAgents defaults).
pub const BACKOFF_START_MS: u64 = 128;
pub const BACKOFF_MAX_MS: u64 = 131_072;

/// Runs `f` until it works, with backoff. Gives up after `tries`.
pub async fn retry<T, F, Fut>(what: &str, tries: u32, mut f: F) -> Result<T>
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Result<T>>,
{
    let mut wait = BACKOFF_START_MS;
    let mut n = 0;
    loop {
        match f().await {
            Ok(v) => return Ok(v),
            Err(e) => {
                n += 1;
                if n >= tries {
                    return Err(e.context(format!("{what}: gave up after {n} tries")));
                }
                tracing::warn!("{what}: {e:#}; retry in {wait} ms");
                tokio::time::sleep(Duration::from_millis(wait)).await;
                wait = (wait * 2).min(BACKOFF_MAX_MS);
            }
        }
    }
}

/// The parts of SeerNetVotes.netMarket the agent uses.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct NetMarket {
    pub creator: Address,
    /// Commit phase start of the current round (the draw time).
    pub round_start: u64,
    pub state: u8,
    pub round: u8,
    pub resolve_after: u64,
    /// Slot start of the draw of the current round.
    pub draw_at: u64,
    /// 0 = the current round is not drawn yet.
    pub drawn_at: u64,
    /// Seats asked for, seats drawn, distinct owners drawn, distinct revealers.
    pub k: u8,
    pub filled: u8,
    pub agents_drawn: u8,
    pub revealers: u8,
    /// Revealed seats in the current round.
    pub revealed: u16,
    pub question_hash: B256,
    pub clarifications_root: B256,
    pub revote: u8,
}

/// Words of the netMarket return data. The struct is static: 32 words, in order
/// creator, roundStart, state, round, clarifications, netOutcome, resolveAfter,
/// drawAt, drawnAt, k, filled, agentsDrawn, revealers, revealed, tally[5],
/// questionHash, resolutionSpecHash, clarificationsRoot, last[5], base, ansRound,
/// reOutcome, revote, challenger.
pub const NET_MARKET_WORDS: usize = 32;

/// Decodes the netMarket return data (see NET_MARKET_WORDS).
pub fn decode_net_market(b: &[u8]) -> Result<NetMarket> {
    if b.len() != NET_MARKET_WORDS * 32 {
        bail!(
            "netMarket: {} bytes, want {} (is the votes address of this version?)",
            b.len(),
            NET_MARKET_WORDS * 32
        );
    }
    let w = |i: usize| -> &[u8] { &b[i * 32..(i + 1) * 32] };
    let u = |i: usize| U256::from_be_slice(w(i));
    Ok(NetMarket {
        creator: Address::from_slice(&w(0)[12..]),
        round_start: u(1).to::<u64>(),
        state: u(2).to::<u8>(),
        round: u(3).to::<u8>(),
        resolve_after: u(6).to::<u64>(),
        draw_at: u(7).to::<u64>(),
        drawn_at: u(8).to::<u64>(),
        k: u(9).to::<u8>(),
        filled: u(10).to::<u8>(),
        agents_drawn: u(11).to::<u8>(),
        revealers: u(12).to::<u8>(),
        revealed: u(13).to::<u16>(),
        question_hash: B256::from_slice(w(19)),
        clarifications_root: B256::from_slice(w(21)),
        revote: u(30).to::<u8>(),
    })
}

impl NetMarket {
    /// The panel of the current round is drawn.
    pub fn drawn(&self) -> bool {
        self.drawn_at != 0
    }
    pub fn commit_open(&self, now: u64) -> bool {
        self.drawn() && now >= self.round_start && now < self.round_start + COMMIT_PHASE
    }
    pub fn reveal_open(&self, now: u64) -> bool {
        self.drawn() && now >= self.round_start + COMMIT_PHASE && now < self.round_start + ROUND
    }
    /// The round is over: its reveal phase ended, or its draw window ended with
    /// no draw (finalize may run).
    pub fn round_over(&self, now: u64) -> bool {
        if self.drawn() {
            now >= self.round_start + ROUND
        } else {
            now >= self.draw_at + DRAW_WINDOW
        }
    }
    /// A round runs (first rounds, TOO_EARLY reopens, or a re-vote).
    pub fn voting(&self) -> bool {
        self.state == NS_VOTING || self.revote == 1
    }
    /// End of the draw window of the current round.
    pub fn draw_ends(&self) -> u64 {
        self.draw_at + DRAW_WINDOW
    }
    /// Seats that must reveal for an answer in this round.
    pub fn min_seats(&self) -> u16 {
        if self.revote == 1 {
            MIN_RESEATS
        } else {
            MIN_SEATS
        }
    }
}

/// Beacon timing of a panel (its GENESIS and PERIOD immutables).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct BeaconClock {
    pub genesis: u64,
    pub period: u64,
}

impl BeaconClock {
    /// The beacon round of a slot: the first at or after slot + DRAW_DELAY
    /// (SeerNetPanel.beaconRoundOf).
    pub fn round_of(&self, slot: u64) -> u64 {
        let p = self.period.max(1);
        (slot + DRAW_DELAY).saturating_sub(self.genesis).div_ceil(p) + 1
    }
    /// The time drand publishes `round` (SeerNetPanel.beaconTime).
    pub fn time_of(&self, round: u64) -> u64 {
        self.genesis + round.saturating_sub(1) * self.period
    }
}

/// The first slot strictly after `t` (the next possible draw slot).
pub fn next_slot(t: u64) -> u64 {
    (t / SLOT + 1) * SLOT
}

/// A registry agent record (SeerAgentRegistry.agents).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct AgentRec {
    pub stake: u128,
    pub locked: u128,
    pub joined_at: u64,
    pub exit_at: u64,
    pub cool_until: u64,
    pub weight: u128,
}

impl AgentRec {
    /// The draw weight the registry would send now (its _weight rule): only once
    /// the owner is `seniority` old.
    pub fn due_weight(&self, min_stake: u128, seniority: u64, now: u64) -> u128 {
        if self.joined_at != 0
            && self.exit_at == 0
            && self.stake >= min_stake
            && now >= self.cool_until
            && now >= self.joined_at.saturating_add(seniority)
        {
            self.stake
        } else {
            0
        }
    }
    /// The tree weight is behind: a sync would put the owner in (once it is
    /// `seniority` old, or after a cool-off). Every other change syncs itself.
    pub fn needs_sync(&self, min_stake: u128, seniority: u64, now: u64) -> bool {
        self.due_weight(min_stake, seniority, now) != self.weight
    }
    /// Free stake, in seats of `lock`.
    pub fn room(&self, lock: u128) -> u128 {
        self.stake
            .saturating_sub(self.locked)
            .checked_div(lock)
            .unwrap_or(0)
    }
    /// Why the owner is not in the stake tree (None if it is).
    pub fn out_of_tree(&self, min_stake: u128, seniority: u64, now: u64) -> Option<String> {
        if self.weight != 0 {
            return None;
        }
        Some(if self.joined_at == 0 {
            "not joined".into()
        } else if self.exit_at != 0 {
            "exit requested".into()
        } else if self.stake < min_stake {
            "stake is below MIN_STAKE".into()
        } else if now < self.cool_until {
            format!("cool-off until {}", crate::util::rfc3339(self.cool_until))
        } else if now < self.joined_at.saturating_add(seniority) {
            format!(
                "too new: enters the draw at {}",
                crate::util::rfc3339(self.joined_at.saturating_add(seniority))
            )
        } else {
            "sync needed (registry.sync): seniority reached or cool-off ended".into()
        })
    }
}

#[derive(Debug, Clone, Copy, Default)]
pub struct MarketState {
    pub phase: u8,
    pub outcome: u8,
    pub deadline: u64,
    pub veto_ends_at: u64,
}

#[derive(Debug, Clone, Copy, Default)]
pub struct Vote {
    pub commit_hash: B256,
    pub round: u8,
    pub outcome: u8,
    pub flags: u8,
    /// Seats in the round of the last commit.
    pub seats: u8,
    /// Seats in the latest round with seats.
    pub drawn: u8,
    /// Round bitmaps (bit r = round r): seated, committed, no-show struck.
    pub seated: u8,
    pub committed: u8,
    pub struck: u8,
}

impl Vote {
    /// The owner holds seats in `round`.
    pub fn seated_in(&self, round: u8) -> bool {
        round < 8 && self.seated & (1 << round) != 0
    }
}

/// A NetOpened event.
#[derive(Debug, Clone)]
pub struct Opened {
    pub market: Address,
    pub question: Bytes,
    pub question_hash: B256,
    pub spec_hash: B256,
    pub resolve_after: u64,
    pub bounty: u128,
    pub block: u64,
}

/// Result of a NetOpened scan that may stop early.
#[derive(Debug)]
pub struct Scan {
    pub found: Vec<Opened>,
    /// First block not read. `to + 1` when the scan is complete.
    pub next: u64,
    pub error: Option<anyhow::Error>,
}

pub struct Chain {
    pub provider: DynProvider,
    /// The settings. After bind_net, cfg.panel and cfg.payouts are set.
    pub cfg: Config,
    /// Beacon timing of the panel (after bind_net).
    pub clock: BeaconClock,
    /// The hot key address, if a key is loaded.
    pub operator: Option<Address>,
    /// Longest wait for one receipt (RECEIPT_TIMEOUT; tests set less).
    pub receipt_timeout: Duration,
    /// Failed eth_getLogs calls in a row before a scan stops (LOG_TRIES).
    pub log_tries: u32,
}

impl Chain {
    pub async fn connect(cfg: &Config, signer: Option<PrivateKeySigner>) -> Result<Self> {
        let url: url::Url = cfg.rpc_url.parse().context("rpc_url")?;
        let operator = signer.as_ref().map(|s| s.address());
        // The simple nonce filler reads the pending nonce from the chain for each
        // send. alloy's default (cached) nonce would stay one ahead after a failed
        // send, and every later commit and reveal would then fail or wait. The
        // other fillers are the recommended ones (gas, chain id).
        let provider = match signer {
            Some(s) => ProviderBuilder::default()
                .with_gas_estimation()
                .with_simple_nonce_management()
                .with_chain_id(cfg.chain_id)
                .wallet(EthereumWallet::from(s))
                .connect_http(url)
                .erased(),
            None => ProviderBuilder::new().connect_http(url).erased(),
        };
        Ok(Self {
            provider,
            cfg: cfg.clone(),
            operator,
            clock: BeaconClock::default(),
            receipt_timeout: RECEIPT_TIMEOUT,
            log_tries: LOG_TRIES,
        })
    }

    /// Stops on a chain id that is not the configured one.
    pub async fn check_chain_id(&self) -> Result<u64> {
        let id = retry("eth_chainId", 5, || async {
            Ok(self.provider.get_chain_id().await?)
        })
        .await?;
        if id != self.cfg.chain_id {
            bail!(
                "RPC chain id {id} is not the configured {}",
                self.cfg.chain_id
            );
        }
        Ok(id)
    }

    /// Time of the latest block. Phases follow chain time, not the local clock.
    pub async fn chain_time(&self) -> Result<u64> {
        retry("latest block", 6, || async {
            let b = self
                .provider
                .get_block_by_number(alloy::eips::BlockNumberOrTag::Latest)
                .await?
                .context("no latest block")?;
            Ok(b.header.timestamp)
        })
        .await
    }

    pub fn votes(&self) -> SeerNetVotes::SeerNetVotesInstance<&DynProvider> {
        SeerNetVotes::new(self.cfg.votes, &self.provider)
    }
    pub fn registry(&self) -> SeerAgentRegistry::SeerAgentRegistryInstance<&DynProvider> {
        SeerAgentRegistry::new(self.cfg.registry, &self.provider)
    }
    pub fn adjudicator(&self) -> SeerNetAdjudicator::SeerNetAdjudicatorInstance<&DynProvider> {
        SeerNetAdjudicator::new(self.cfg.adjudicator, &self.provider)
    }

    pub fn panel(&self) -> SeerNetPanel::SeerNetPanelInstance<&DynProvider> {
        SeerNetPanel::new(self.cfg.panel.unwrap_or_default(), &self.provider)
    }
    pub fn payouts(&self) -> SeerNetPayouts::SeerNetPayoutsInstance<&DynProvider> {
        SeerNetPayouts::new(self.cfg.payouts.unwrap_or_default(), &self.provider)
    }

    /// Reads the panel and payouts addresses from the votes contract (they are
    /// immutables there), checks them against the config, and reads the beacon
    /// clock of the panel.
    pub async fn bind_net(&mut self) -> Result<()> {
        let v = self.votes();
        let panel = retry("votes.panel", 5, || async { Ok(v.panel().call().await?) }).await?;
        let payouts = retry("votes.payouts", 5, || async {
            Ok(v.payouts().call().await?)
        })
        .await?;
        for (name, set, got) in [
            ("panel", self.cfg.panel, panel),
            ("payouts", self.cfg.payouts, payouts),
        ] {
            if let Some(a) = set {
                anyhow::ensure!(
                    a == got,
                    "config {name} {a} is not votes.{name}() {got}: remove it or fix it"
                );
            }
        }
        anyhow::ensure!(
            panel != Address::ZERO && payouts != Address::ZERO,
            "the votes contract has no panel or payouts (wrong version?)"
        );
        self.cfg.panel = Some(panel);
        self.cfg.payouts = Some(payouts);
        let p = self.panel();
        let genesis = retry("panel.GENESIS", 5, || async {
            Ok(p.GENESIS().call().await?)
        })
        .await?;
        let period = retry("panel.PERIOD", 5, || async { Ok(p.PERIOD().call().await?) }).await?;
        self.clock = BeaconClock { genesis, period };
        Ok(())
    }

    /// The registry record of an owner.
    pub async fn agent_rec(&self, owner: Address) -> Result<AgentRec> {
        let a = retry("registry.agents", 6, || async {
            Ok(self.registry().agents(owner).call().await?)
        })
        .await?;
        Ok(AgentRec {
            stake: a.stake.to::<u128>(),
            locked: a.locked.to::<u128>(),
            joined_at: a.joinedAt,
            exit_at: a.exitAt,
            cool_until: a.coolUntil,
            weight: a.weight.to::<u128>(),
        })
    }

    /// The registry is frozen now (a draw is due in this slot).
    pub async fn frozen(&self) -> Result<bool> {
        retry("panel.frozen", 6, || async {
            Ok(self.panel().frozen().call().await?)
        })
        .await
    }

    /// The panel of one round: members and their seats.
    pub async fn panel_of(&self, market: Address, round: u8) -> Result<(Vec<Address>, Vec<u8>)> {
        let r = retry("panelOf", 6, || async {
            Ok(self
                .panel()
                .panelOf(self.cfg.votes, market, round)
                .call()
                .await?)
        })
        .await?;
        Ok((r.members, r.seats))
    }

    pub async fn net_market(&self, market: Address) -> Result<NetMarket> {
        let sel = &keccak256("netMarket(address)")[..4];
        let mut data = sel.to_vec();
        data.extend_from_slice(&[0u8; 12]);
        data.extend_from_slice(market.as_slice());
        let tx = TransactionRequest::default()
            .to(self.cfg.votes)
            .input(Bytes::from(data).into());
        let out = retry("netMarket", 6, || async {
            Ok(self.provider.call(tx.clone()).await?)
        })
        .await?;
        decode_net_market(&out)
    }

    pub async fn market_state(&self, market: Address) -> Result<MarketState> {
        let s = retry("getMarketState", 6, || async {
            Ok(self.adjudicator().getMarketState(market).call().await?)
        })
        .await?;
        Ok(MarketState {
            phase: s.phase,
            outcome: s.outcome,
            deadline: s.deadline,
            veto_ends_at: s.vetoEndsAt,
        })
    }

    pub async fn is_settled(&self, market: Address) -> Result<bool> {
        retry("isSettled", 6, || async {
            Ok(ITruthMarket::new(market, &self.provider)
                .isSettled()
                .call()
                .await?)
        })
        .await
    }

    pub async fn vote_of(&self, market: Address, owner: Address) -> Result<Vote> {
        let v = retry("voteOf", 6, || async {
            Ok(self.votes().voteOf(market, owner).call().await?)
        })
        .await?;
        Ok(Vote {
            commit_hash: v.commitHash,
            round: v.round,
            outcome: v.outcome,
            flags: v.flags,
            seats: v.seats,
            drawn: v.drawn,
            seated: v.seated,
            committed: v.committed,
            struck: v.struck,
        })
    }

    /// The owner behind the operator key (registry.resolve).
    pub async fn owner_of(&self, operator: Address) -> Result<Address> {
        Ok(self.registry().resolve(operator).call().await?)
    }

    pub async fn latest_block(&self) -> Result<u64> {
        retry("eth_blockNumber", 6, || async {
            Ok(self.provider.get_block_number().await?)
        })
        .await
    }

    /// Reads NetOpened logs in [from, to], in chunks. A refused chunk is halved
    /// and retried with backoff. `market` limits it to one market.
    pub async fn scan_opened(
        &self,
        from: u64,
        to: u64,
        market: Option<Address>,
    ) -> Result<Vec<Opened>> {
        let s = self.scan_opened_partial(from, to, market).await;
        match s.error {
            Some(e) => Err(e),
            None => Ok(s.found),
        }
    }

    /// As scan_opened, but keeps the progress when the RPC keeps failing: the logs
    /// found so far and the first block that was not read (`next`).
    pub async fn scan_opened_partial(&self, from: u64, to: u64, market: Option<Address>) -> Scan {
        let mut out = Vec::new();
        let mut chunk = self.cfg.log_chunk.max(1);
        let mut start = from;
        let mut wait = BACKOFF_START_MS;
        let mut fails = 0u32;
        while start <= to {
            let end = (start + chunk - 1).min(to);
            let mut f = Filter::new()
                .address(self.cfg.votes)
                .event_signature(SeerNetVotes::NetOpened::SIGNATURE_HASH)
                .from_block(start)
                .to_block(end);
            if let Some(m) = market {
                f = f.topic1(m.into_word());
            }
            match self.provider.get_logs(&f).await {
                Ok(logs) => {
                    for l in logs {
                        let block = l.block_number.unwrap_or(start);
                        // A log that does not decode is not a real NetOpened: skip it.
                        let Ok(d) = l.log_decode::<SeerNetVotes::NetOpened>() else {
                            tracing::warn!(block, "NetOpened log does not decode; skipped");
                            continue;
                        };
                        let e = d.inner.data;
                        out.push(Opened {
                            market: e.market,
                            question: e.question,
                            question_hash: e.questionHash,
                            spec_hash: e.resolutionSpecHash,
                            resolve_after: e.resolveAfter,
                            bounty: e.bounty.to::<u128>(),
                            block,
                        });
                    }
                    start = end + 1;
                    wait = BACKOFF_START_MS;
                    fails = 0;
                }
                Err(e) => {
                    fails += 1;
                    if fails >= self.log_tries.max(1) {
                        return Scan {
                            found: out,
                            next: start,
                            error: Some(anyhow::anyhow!("eth_getLogs keeps failing: {e}")),
                        };
                    }
                    if chunk > 100 {
                        chunk /= 2;
                    }
                    tracing::warn!(
                        "eth_getLogs {start}..{end}: {e}; chunk {chunk}, retry in {wait} ms"
                    );
                    tokio::time::sleep(Duration::from_millis(wait)).await;
                    wait = (wait * 2).min(BACKOFF_MAX_MS);
                }
            }
        }
        Scan {
            found: out,
            next: to.saturating_add(1).max(from),
            error: None,
        }
    }

    /// Clarification URIs of a market (the text is off chain).
    pub async fn clarifications(&self, market: Address, from: u64, to: u64) -> Result<Vec<String>> {
        let f = Filter::new()
            .address(self.cfg.votes)
            .event_signature(SeerNetVotes::ClarificationPosted::SIGNATURE_HASH)
            .topic1(market.into_word())
            .from_block(from)
            .to_block(to);
        let logs = retry("clarification logs", 4, || async {
            Ok(self.provider.get_logs(&f).await?)
        })
        .await?;
        let mut v = Vec::new();
        for l in logs {
            let e = l
                .log_decode::<SeerNetVotes::ClarificationPosted>()?
                .inner
                .data;
            v.push(format!("#{} hash {} uri {}", e.index, e.textHash, e.uri));
        }
        Ok(v)
    }

    /// Simulates a call from the operator. Ok(()) if it would not revert.
    pub async fn simulate<C: SolCall>(&self, to: Address, call: &C) -> Result<()> {
        let from = self.operator.context("no operator key loaded")?;
        let tx = TransactionRequest::default()
            .from(from)
            .to(to)
            .input(Bytes::from(call.abi_encode()).into());
        self.provider.call(tx).await?;
        Ok(())
    }

    /// Sends a call with the operator key, after the policy check. Returns the tx
    /// hash and adds the gas used to `usage`.
    pub async fn send<C: SolCall>(
        &self,
        policy: &Policy,
        usage: &mut Usage,
        to: Address,
        call: C,
    ) -> Result<B256> {
        let from = self.operator.context("no operator key loaded")?;
        let name = C::SIGNATURE.split('(').next().unwrap_or(C::SIGNATURE);
        let tx = TransactionRequest::default()
            .from(from)
            .to(to)
            .input(Bytes::from(call.abi_encode()).into());
        let est = self
            .provider
            .estimate_gas(tx.clone())
            .await
            .with_context(|| format!("{name}: gas estimate failed (the call would revert)"))?;
        let gas = est + est / 5 + 10_000;
        policy.check_tx(&self.cfg, to, name, gas, *usage)?;
        let pending = self.provider.send_transaction(tx.gas_limit(gas)).await?;
        let hash = *pending.tx_hash();
        let wait = self.receipt_timeout;
        // Never wait for ever: a stuck transaction must not stop the loop.
        let receipt = match tokio::time::timeout(
            wait,
            pending.with_timeout(Some(wait)).get_receipt(),
        )
        .await
        {
            Ok(r) => r.with_context(|| format!("{name}: receipt of {hash}"))?,
            Err(_) => bail!("{name}: no receipt for {hash} after {wait:?}"),
        };
        usage.gas = usage.gas.saturating_add(receipt.gas_used);
        if !receipt.status() {
            bail!("{name} reverted in tx {}", receipt.transaction_hash);
        }
        tracing::info!(%to, function = name, tx = %receipt.transaction_hash, gas = receipt.gas_used, "sent");
        Ok(receipt.transaction_hash)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decode_words() {
        let mut b = vec![0u8; NET_MARKET_WORDS * 32];
        let put = |b: &mut Vec<u8>, i: usize, v: U256| {
            b[i * 32..(i + 1) * 32].copy_from_slice(&v.to_be_bytes::<32>())
        };
        put(
            &mut b,
            0,
            U256::from_be_slice(Address::repeat_byte(7).as_slice()),
        );
        put(&mut b, 1, U256::from(1000));
        put(&mut b, 2, U256::from(1));
        put(&mut b, 3, U256::from(2));
        put(&mut b, 6, U256::from(500));
        put(&mut b, 7, U256::from(3600));
        put(&mut b, 8, U256::from(1000));
        put(&mut b, 9, U256::from(15));
        put(&mut b, 10, U256::from(14));
        put(&mut b, 11, U256::from(4));
        put(&mut b, 12, U256::from(3));
        put(&mut b, 13, U256::from(12));
        b[19 * 32..20 * 32].copy_from_slice(B256::repeat_byte(0xaa).as_slice());
        b[21 * 32..22 * 32].copy_from_slice(B256::repeat_byte(0xbb).as_slice());
        put(&mut b, 30, U256::from(1));
        let n = decode_net_market(&b).unwrap();
        assert_eq!(n.creator, Address::repeat_byte(7));
        assert_eq!(
            (n.round_start, n.state, n.round, n.resolve_after),
            (1000, 1, 2, 500)
        );
        assert_eq!((n.draw_at, n.drawn_at), (3600, 1000));
        assert_eq!(
            (n.k, n.filled, n.agents_drawn, n.revealers, n.revealed),
            (15, 14, 4, 3, 12)
        );
        assert_eq!(n.question_hash, B256::repeat_byte(0xaa));
        assert_eq!(n.clarifications_root, B256::repeat_byte(0xbb));
        assert_eq!(n.revote, 1);
        assert_eq!(n.min_seats(), MIN_RESEATS);
        assert!(n.commit_open(1000) && !n.commit_open(1000 + COMMIT_PHASE));
        assert!(n.reveal_open(1000 + COMMIT_PHASE) && n.round_over(1000 + ROUND));
        // The old 33-word layout is refused.
        assert!(decode_net_market(&b[..32]).is_err());
        assert!(decode_net_market(&[0u8; 33 * 32]).is_err());
    }

    #[test]
    fn not_drawn_round() {
        let n = NetMarket {
            state: NS_VOTING,
            draw_at: 7200,
            ..Default::default()
        };
        // No commit or reveal phase before the draw.
        assert!(!n.commit_open(7300) && !n.reveal_open(7300));
        assert!(!n.round_over(7200 + DRAW_WINDOW - 1));
        assert!(n.round_over(7200 + DRAW_WINDOW));
        assert_eq!(n.min_seats(), MIN_SEATS);
    }

    #[test]
    fn beacon_clock() {
        // quicknet: slot 1797102000 gives round 34766232 at slot + 60 s.
        let c = BeaconClock {
            genesis: crate::drand::QUICKNET_GENESIS,
            period: crate::drand::QUICKNET_PERIOD,
        };
        let r = c.round_of(1_797_102_000);
        assert_eq!(r, 34_766_232);
        assert_eq!(c.time_of(r), 1_797_102_060);
        // A period that does not divide: the first round at or after slot + 60.
        let c = BeaconClock {
            genesis: 1000,
            period: 7,
        };
        let r = c.round_of(3600);
        assert!(c.time_of(r) >= 3660 && c.time_of(r) < 3667);
        assert_eq!(next_slot(3600), 7200);
        assert_eq!(next_slot(3599), 3600);
    }

    #[test]
    fn agent_rec_rules() {
        let min = 100;
        let sen = 50;
        let a = AgentRec {
            stake: 300,
            locked: 40,
            joined_at: 1,
            cool_until: 500,
            ..Default::default()
        };
        // Cooling: weight 0 is right, no sync.
        assert!(!a.needs_sync(min, sen, 499));
        assert!(
            a.out_of_tree(min, sen, 499)
                .unwrap()
                .contains("cool-off until")
        );
        // Cool-off over, weight still 0: sync.
        assert!(a.needs_sync(min, sen, 500));
        assert!(
            a.out_of_tree(min, sen, 500)
                .unwrap()
                .contains("sync needed")
        );
        let b = AgentRec { weight: 300, ..a };
        assert!(!b.needs_sync(min, sen, 500) && b.out_of_tree(min, sen, 500).is_none());
        assert_eq!(a.room(20), 13);
        assert_eq!(a.room(0), 0);
        let c = AgentRec { exit_at: 9, ..a };
        assert!(!c.needs_sync(min, sen, 600));
        assert_eq!(c.out_of_tree(min, sen, 600).unwrap(), "exit requested");
        // New: no weight until seniority, then a sync puts it in.
        let n = AgentRec {
            joined_at: 1000,
            cool_until: 0,
            ..a
        };
        assert!(!n.needs_sync(min, sen, 1049));
        assert!(
            n.out_of_tree(min, sen, 1049)
                .unwrap()
                .contains("enters the draw")
        );
        assert!(n.needs_sync(min, sen, 1050));
        assert!(
            n.out_of_tree(min, sen, 1050)
                .unwrap()
                .contains("sync needed")
        );
    }
}
