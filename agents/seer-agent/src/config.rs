//! Agent settings (config.toml in the agent home folder).

use alloy::primitives::Address;
use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

/// The settings file. It holds no secret: the operator key is in the keystore,
/// and its password comes from the prompt, a file or SEER_AGENT_PASSWORD.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Config {
    /// JSON-RPC URL of the chain.
    pub rpc_url: String,
    /// The chain id. The agent stops if the RPC gives another one.
    pub chain_id: u64,
    /// SeerAgentRegistry.
    pub registry: Address,
    /// SeerNetVotes (adjudicator.votes()).
    pub votes: Address,
    /// SeerNetAdjudicator.
    pub adjudicator: Address,
    /// Stake and bounty token.
    pub token: Address,
    /// SeerNetPanel (the stake tree and the draw). Empty: the agent reads
    /// votes.panel(). If set, it must be the same.
    #[serde(default)]
    pub panel: Option<Address>,
    /// SeerNetPayouts (claims, locks, bounties). Empty: the agent reads
    /// votes.payouts(). If set, it must be the same.
    #[serde(default)]
    pub payouts: Option<Address>,
    /// Cold owner address (public). The agent never holds its key.
    #[serde(default)]
    pub owner: Option<Address>,
    /// First block to read events from.
    #[serde(default)]
    pub from_block: u64,
    /// Blocks per eth_getLogs call. The agent halves it when the RPC refuses.
    #[serde(default = "d_log_chunk")]
    pub log_chunk: u64,
    /// Seconds between two loop runs.
    #[serde(default = "d_poll")]
    pub poll_secs: u64,
    /// Keystore file, relative to the home folder.
    #[serde(default = "d_keystore")]
    pub keystore: String,
    /// Optional fast feed of due markets (the app's /api/net/due). Chain data is
    /// always the source of truth.
    #[serde(default)]
    pub feed_url: Option<String>,
    /// Optional evidence upload URL. The agent sends a POST with the evidence JSON at
    /// reveal time. The reveal uses `<evidence_base_url>/<evidenceHash>` as its URI.
    #[serde(default)]
    pub evidence_upload_url: Option<String>,
    #[serde(default)]
    pub evidence_base_url: Option<String>,
    /// Send finalize after a reveal phase if nobody did.
    #[serde(default = "d_true")]
    pub auto_finalize: bool,
    /// Send claim for the owner after a market is final.
    #[serde(default = "d_true")]
    pub auto_claim: bool,
    /// Seconds of the commit phase that must be left to start a model run.
    #[serde(default = "d_min_commit_left")]
    pub min_commit_left_secs: u64,
    /// Fetch cited pages to hash them. Off only in tests.
    #[serde(default = "d_true")]
    pub fetch_citations: bool,
    /// Relay the drand beacon and draw the panel when a draw is due. Any agent may
    /// do it; the first one wins, and the others see the draw done.
    #[serde(default = "d_true")]
    pub relay_draws: bool,
    /// Seconds after the beacon time to wait before this agent relays a draw. The
    /// agent adds a fixed part from its key, so agents do not all send at once.
    #[serde(default = "d_draw_spread")]
    pub draw_spread_secs: u64,
    /// Send noShow for other seated owners that did not commit (one strike each).
    /// It costs gas and helps nobody directly, so it is off by default.
    #[serde(default)]
    pub strike_no_shows: bool,
    /// Call registry.sync(owner) when the owner's cool-off ended and its weight is
    /// not back in the stake tree.
    #[serde(default = "d_true")]
    pub auto_sync: bool,
    #[serde(default)]
    pub drand: DrandConfig,
    pub runner: RunnerConfig,
    #[serde(default)]
    pub pipeline: PipelineConfig,
}

/// Which model runs, and how.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RunnerConfig {
    /// claude, codex, ollama, openai or mock.
    pub kind: String,
    /// Model name. For CLI runners it is only written to the evidence file.
    #[serde(default)]
    pub model: String,
    /// Base URL for ollama (http://127.0.0.1:11434) or an OpenAI-compatible API
    /// (https://host/v1).
    #[serde(default)]
    pub url: Option<String>,
    /// Name of an env var that holds the operator's own key for an
    /// OpenAI-compatible URL. Never set it for the CLI runners.
    #[serde(default)]
    pub api_key_env: Option<String>,
    /// Program for CLI runners (default "claude" or "codex").
    #[serde(default)]
    pub program: Option<String>,
    /// Arguments for CLI runners. The prompt goes in on stdin. Defaults: see runner.rs.
    #[serde(default)]
    pub args: Option<Vec<String>>,
    /// Extra env vars to pass to the CLI. Names that end in API_KEY or TOKEN are
    /// refused.
    #[serde(default)]
    pub pass_env: Vec<String>,
    #[serde(default = "d_timeout")]
    pub timeout_secs: u64,
    /// For the evidence file.
    #[serde(default)]
    pub provider: Option<String>,
    #[serde(default)]
    pub model_version: Option<String>,
}

/// drand relays for the panel beacon. The chain hash is fixed in the code
/// (quicknet), and the panel checks each beacon on chain.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DrandConfig {
    /// HTTP relays, tried in order.
    #[serde(default = "d_drand_urls")]
    pub urls: Vec<String>,
    #[serde(default = "d_drand_timeout")]
    pub timeout_secs: u64,
}

impl Default for DrandConfig {
    fn default() -> Self {
        Self {
            urls: d_drand_urls(),
            timeout_secs: d_drand_timeout(),
        }
    }
}

/// Pipeline settings.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PipelineConfig {
    /// Citations a YES or NO answer needs.
    #[serde(default = "d_one")]
    pub min_citations: usize,
    /// Ask the question both ways and skip on a mismatch.
    #[serde(default = "d_true")]
    pub both_ways: bool,
    /// Pipeline name for the leaderboard (per-pipeline accuracy).
    #[serde(default = "d_pipeline")]
    pub name: String,
}

impl Default for PipelineConfig {
    fn default() -> Self {
        Self {
            min_citations: 1,
            both_ways: true,
            name: d_pipeline(),
        }
    }
}

fn d_log_chunk() -> u64 {
    10_000
}
fn d_poll() -> u64 {
    60
}
fn d_keystore() -> String {
    "operator.json".into()
}
fn d_true() -> bool {
    true
}
fn d_one() -> usize {
    1
}
fn d_min_commit_left() -> u64 {
    20 * 60
}
fn d_timeout() -> u64 {
    600
}
fn d_draw_spread() -> u64 {
    240
}
fn d_drand_urls() -> Vec<String> {
    crate::drand::DEFAULT_URLS
        .iter()
        .map(|s| s.to_string())
        .collect()
}
fn d_drand_timeout() -> u64 {
    10
}
fn d_pipeline() -> String {
    "route-solve-oversee-v1".into()
}

impl Config {
    pub fn load(home: &Path) -> Result<Self> {
        let p = home.join("config.toml");
        let s = std::fs::read_to_string(&p)
            .with_context(|| format!("read {} (run `seer-agent init` first)", p.display()))?;
        toml::from_str(&s).with_context(|| format!("parse {}", p.display()))
    }

    pub fn keystore_path(&self, home: &Path) -> PathBuf {
        home.join(&self.keystore)
    }

    /// A starter config for `init`. Addresses are 0 until the operator sets them.
    pub fn starter() -> Self {
        Self {
            rpc_url: "https://rpc.testnet.chain.robinhood.com".into(),
            chain_id: 46630,
            registry: Address::ZERO,
            votes: Address::ZERO,
            adjudicator: Address::ZERO,
            token: Address::ZERO,
            panel: None,
            payouts: None,
            owner: None,
            from_block: 0,
            log_chunk: d_log_chunk(),
            poll_secs: d_poll(),
            keystore: d_keystore(),
            feed_url: None,
            evidence_upload_url: None,
            evidence_base_url: None,
            auto_finalize: true,
            auto_claim: true,
            min_commit_left_secs: d_min_commit_left(),
            fetch_citations: true,
            relay_draws: true,
            draw_spread_secs: d_draw_spread(),
            strike_no_shows: false,
            auto_sync: true,
            drand: DrandConfig::default(),
            runner: RunnerConfig {
                kind: "claude".into(),
                model: String::new(),
                url: None,
                api_key_env: None,
                program: None,
                args: None,
                pass_env: vec![],
                timeout_secs: d_timeout(),
                provider: None,
                model_version: None,
            },
            pipeline: PipelineConfig::default(),
        }
    }
}

/// The agent home folder: --home, SEER_AGENT_HOME, or ~/.seer-agent.
pub fn home_dir(arg: Option<PathBuf>) -> PathBuf {
    if let Some(h) = arg {
        return h;
    }
    if let Ok(h) = std::env::var("SEER_AGENT_HOME") {
        return PathBuf::from(h);
    }
    let base = std::env::var("HOME").unwrap_or_else(|_| ".".into());
    PathBuf::from(base).join(".seer-agent")
}
