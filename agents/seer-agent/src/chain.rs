//! Chain access: reads, chunked log scans with backoff, and policy-checked sends.

use crate::abi::{ITruthMarket, SeerAgentRegistry, SeerNetAdjudicator, SeerNetVotes};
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

/// NetState values.
pub const NS_VOTING: u8 = 1;
pub const NS_ATTESTED: u8 = 2;
/// V4 phases.
pub const V4_ACTIVE: u8 = 1;
pub const V4_SETTLED: u8 = 4;
/// Vote flags (SeerNetVotes F_*).
pub const F_LOCKED: u8 = 1;
pub const F_COMMITTED: u8 = 2;
pub const F_REVEALED: u8 = 4;
pub const F_SLASHED: u8 = 8;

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
    pub round_start: u64,
    pub state: u8,
    pub round: u8,
    pub resolve_after: u64,
    pub bounty: u128,
    pub question_hash: B256,
    pub clarifications_root: B256,
    pub revote: u8,
}

/// Decodes the netMarket return data. The struct is static: 33 words, in order
/// creator, roundStart, state, round, clarifications, netOutcome, resolveAfter,
/// revealed, bounty, collected, paid, tally[5], questionHash, resolutionSpecHash,
/// clarificationsRoot, last[5], base, ansRound, reOutcome, revote, bondDone,
/// challenger, bond, reward, rewardPaid.
pub fn decode_net_market(b: &[u8]) -> Result<NetMarket> {
    if b.len() != 33 * 32 {
        bail!("netMarket: {} bytes, want {}", b.len(), 33 * 32);
    }
    let w = |i: usize| -> &[u8] { &b[i * 32..(i + 1) * 32] };
    let u = |i: usize| U256::from_be_slice(w(i));
    Ok(NetMarket {
        creator: Address::from_slice(&w(0)[12..]),
        round_start: u(1).to::<u64>(),
        state: u(2).to::<u8>(),
        round: u(3).to::<u8>(),
        resolve_after: u(6).to::<u64>(),
        bounty: u(8).to::<u128>(),
        question_hash: B256::from_slice(w(16)),
        clarifications_root: B256::from_slice(w(18)),
        revote: u(27).to::<u8>(),
    })
}

impl NetMarket {
    pub fn commit_open(&self, now: u64) -> bool {
        now >= self.round_start && now < self.round_start + COMMIT_PHASE
    }
    pub fn reveal_open(&self, now: u64) -> bool {
        now >= self.round_start + COMMIT_PHASE && now < self.round_start + ROUND
    }
    pub fn round_over(&self, now: u64) -> bool {
        now >= self.round_start + ROUND
    }
    /// A round runs (first rounds, TOO_EARLY reopens, or a re-vote).
    pub fn voting(&self) -> bool {
        self.state == NS_VOTING || self.revote == 1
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
    pub cfg: Config,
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
        let mut b = vec![0u8; 33 * 32];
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
        put(&mut b, 8, U256::from(30_000_000u64));
        b[16 * 32..17 * 32].copy_from_slice(B256::repeat_byte(0xaa).as_slice());
        b[18 * 32..19 * 32].copy_from_slice(B256::repeat_byte(0xbb).as_slice());
        put(&mut b, 27, U256::from(1));
        let n = decode_net_market(&b).unwrap();
        assert_eq!(n.creator, Address::repeat_byte(7));
        assert_eq!(
            (n.round_start, n.state, n.round, n.resolve_after, n.bounty),
            (1000, 1, 2, 500, 30_000_000)
        );
        assert_eq!(n.question_hash, B256::repeat_byte(0xaa));
        assert_eq!(n.clarifications_root, B256::repeat_byte(0xbb));
        assert_eq!(n.revote, 1);
        assert!(n.commit_open(1000) && !n.commit_open(1000 + COMMIT_PHASE));
        assert!(n.reveal_open(1000 + COMMIT_PHASE) && n.round_over(1000 + ROUND));
        assert!(decode_net_market(&b[..32]).is_err());
    }
}
