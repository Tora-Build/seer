//! `seer-agent setup`: an interactive, resumable setup wizard.
//!
//! Each step asks one question with a default and says in one line why. The chain
//! is the truth: each run reads it again and skips the steps that are done.
//! `<home>/setup.state.json` (mode 0600) keeps only choices that are not secret.
//!
//! The owner key never comes here. The owner signs in its own wallet (a local
//! page, the app link, or `cast` commands the wizard prints). No flag and no env
//! var takes an owner key. The CLI checks every owner action on chain itself.
//!
//! Exit codes: 0 done, 10 waiting for the owner, 11 waiting for funds,
//! 2 cancelled, 1 error. With `--json`, stdout has NDJSON events only.

use crate::abi::{IERC20, SeerAgentRegistry};
use crate::config::{Config, RunnerConfig};
use crate::handoff::{self, JoinLink, JoinParams, Mode, Names, OwnerPlan, SignedJoin};
use crate::manifest::Net;
use crate::policy::Policy;
use crate::util::{fmt_units6, now, parse_units6, rfc3339, write_atomic};
use crate::{hashes, keystore, registration};
use alloy::primitives::{Address, B256, Bytes, U256};
use alloy::sol_types::SolCall;
use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::time::Duration;

pub const STATE_FILE: &str = "setup.state.json";
/// The chain the wizard sets up for (Robinhood Chain testnet).
pub const CHAIN_ID: u64 = 46630;
/// Default stake: 150 USDG.
pub const DEFAULT_STAKE: u128 = 150_000_000;
/// The operator needs at least this much ETH for gas (0.003 ETH).
pub const OP_GAS_MIN: u128 = 3_000_000_000_000_000;
/// What the owner sends to the operator when it is short (0.005 ETH).
pub const OP_GAS_SEND: u128 = 5_000_000_000_000_000;
/// The owner needs about this much ETH to send its transactions (0.0005 ETH).
pub const OWNER_GAS_MIN: u128 = 500_000_000_000_000;
/// A signature from the owner stays valid this long.
pub const SIGN_SECS: u64 = 3600;
pub const FAUCET: &str = "https://robinhood.com/us/en/support/articles/robinhood-chain-testnet";

/// Process exit codes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Exit {
    Done = 0,
    Error = 1,
    Cancelled = 2,
    Owner = 10,
    Funds = 11,
}

/// How the owner signs.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, clap::ValueEnum)]
#[serde(rename_all = "lowercase")]
pub enum OwnerSign {
    /// A local page on 127.0.0.1 finds the browser wallet.
    Page,
    /// The app link and a QR code (for a VPS or an AI agent).
    Link,
    /// Printed `cast send` commands for a cast keystore account.
    Cast,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, clap::ValueEnum)]
pub enum YesNo {
    Yes,
    No,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, clap::ValueEnum)]
pub enum PwChoice {
    /// Make a random password in <home>/operator.pw (0600).
    Generate,
    /// Type a password twice.
    Type,
}

#[derive(clap::Args, Debug, Clone)]
pub struct SetupArgs {
    /// Never prompt. A question with no flag fails, unless --yes takes its default.
    #[arg(long)]
    pub no_input: bool,
    /// NDJSON events on stdout (for AI agents and scripts).
    #[arg(long)]
    pub json: bool,
    /// Take the default of each question that moves no money.
    #[arg(long)]
    pub yes: bool,
    /// Poll the chain until the owner action (or the funds) is done.
    #[arg(long)]
    pub wait: bool,
    /// Longest wait with --wait, in seconds.
    #[arg(long, default_value_t = 3600)]
    pub wait_secs: u64,
    /// Deployments manifest: a file or an https URL (default: the built-in copy).
    #[arg(long)]
    pub manifest: Option<String>,
    /// Use a --manifest whose addresses are not the built-in ones. Only for a
    /// manifest from a source you trust (a new deploy before a new release).
    #[arg(long)]
    pub allow_foreign_manifest: bool,
    /// JSON-RPC URL.
    #[arg(long, default_value = "https://rpc.testnet.chain.robinhood.com")]
    pub rpc_url: String,
    /// Agent name for the ERC-8004 registration file.
    #[arg(long)]
    pub name: Option<String>,
    /// Operator key password: generate a 0600 file, or type it twice.
    #[arg(long, value_enum)]
    pub key_password: Option<PwChoice>,
    /// Model runner: claude, ollama or openai (an OpenAI-compatible local URL).
    #[arg(long)]
    pub runner: Option<String>,
    /// Model name (ollama, openai).
    #[arg(long)]
    pub model: Option<String>,
    /// Runner URL (ollama, openai).
    #[arg(long)]
    pub runner_url: Option<String>,
    /// Run one test prompt with the model.
    #[arg(long, value_enum)]
    pub test_prompt: Option<YesNo>,
    /// Keep the default policy limits.
    #[arg(long, value_enum)]
    pub default_policy: Option<YesNo>,
    /// Owner address (public). Never a key.
    #[arg(long)]
    pub owner: Option<Address>,
    /// How the owner signs.
    #[arg(long, value_enum)]
    pub owner_sign: Option<OwnerSign>,
    /// cast keystore account name (with --owner-sign cast). The wizard never runs
    /// cast with it and never reads its password.
    #[arg(long)]
    pub cast_account: Option<String>,
    /// auth (one EIP-3009 signature), approve (owner transactions) or permit2.
    #[arg(long, value_enum)]
    pub mode: Option<Mode>,
    /// Stake in USDG ("150").
    #[arg(long)]
    pub stake: Option<String>,
    /// ERC-8004 agent id the owner holds (0 = none).
    #[arg(long, default_value_t = 0)]
    pub agent_id: u64,
    /// The signed blob from the page or the app; the operator relays it.
    #[arg(long)]
    pub auth: Option<String>,
    /// Make an ERC-8004 identity with the registration file at this URL.
    #[arg(long)]
    pub register_uri: Option<String>,
    /// Install the background service (launchd or systemd --user).
    #[arg(long, value_enum)]
    pub service: Option<YesNo>,
    /// Base URL of the app join page.
    #[arg(long, default_value = handoff::APP_URL)]
    pub app_url: String,
}

impl Default for SetupArgs {
    fn default() -> Self {
        Self {
            no_input: true,
            json: true,
            yes: true,
            wait: false,
            wait_secs: 3600,
            manifest: None,
            allow_foreign_manifest: false,
            rpc_url: "https://rpc.testnet.chain.robinhood.com".into(),
            name: None,
            key_password: None,
            runner: None,
            model: None,
            runner_url: None,
            test_prompt: None,
            default_policy: None,
            owner: None,
            owner_sign: None,
            cast_account: None,
            mode: None,
            stake: None,
            agent_id: 0,
            auth: None,
            register_uri: None,
            service: None,
            app_url: handoff::APP_URL.into(),
        }
    }
}

// ------------------------------------------------------------------ state

/// A plan the owner may still sign: the same salt, nonce and deadline on a re-run.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PlanRec {
    pub mode: Mode,
    pub deadline: u64,
    pub salt: B256,
    pub nonce: U256,
    /// Chain block when the plan was made (start of the event scan).
    pub block: u64,
}

/// `<home>/setup.state.json`. No secrets: choices, tx hashes, the plan deadline.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct State {
    pub version: u32,
    pub name: Option<String>,
    pub operator: Option<Address>,
    /// Path of the password file (the path only, never the password).
    pub password_file: Option<PathBuf>,
    pub manifest: Option<String>,
    /// Hash of the manifest addresses (`Net::addr_hash`). A re-run with other
    /// addresses is refused.
    pub manifest_hash: Option<B256>,
    /// The human allowed this foreign manifest (same hash) with --allow-foreign-manifest.
    pub foreign_manifest_ok: bool,
    pub runner: Option<String>,
    pub runner_tested: bool,
    pub policy: bool,
    pub owner: Option<Address>,
    pub owner_sign: Option<OwnerSign>,
    pub cast_account: Option<String>,
    pub mode: Option<Mode>,
    /// Stake in base units.
    pub stake: Option<String>,
    pub agent_id: u64,
    pub plan: Option<PlanRec>,
    pub txs: Vec<(String, B256)>,
    pub register: Option<String>,
    pub service: Option<String>,
}

impl State {
    pub fn load(home: &Path) -> Result<Self> {
        let p = home.join(STATE_FILE);
        match std::fs::read_to_string(&p) {
            Ok(s) => serde_json::from_str(&s).with_context(|| format!("parse {}", p.display())),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Self {
                version: 1,
                ..Default::default()
            }),
            Err(e) => Err(e).with_context(|| format!("read {}", p.display())),
        }
    }
    pub fn save(&self, home: &Path) -> Result<()> {
        write_atomic(
            &home.join(STATE_FILE),
            serde_json::to_string_pretty(self)?.as_bytes(),
            true,
        )
    }
    pub fn stake(&self) -> Option<u128> {
        self.stake.as_deref().and_then(|s| s.parse().ok())
    }
}

// ------------------------------------------------------------------ output

/// Human text, or NDJSON events on stdout.
#[derive(Debug, Clone, Default)]
pub struct Out {
    pub json: bool,
    /// Tests: keep the events here instead of printing them.
    pub sink: Option<std::sync::Arc<std::sync::Mutex<Vec<Value>>>>,
}

impl Out {
    pub fn new(json: bool) -> Self {
        Self { json, sink: None }
    }
    pub fn emit(&self, v: Value) {
        if let Some(s) = &self.sink {
            if let Ok(mut g) = s.lock() {
                g.push(v);
            }
        } else if self.json {
            println!("{v}");
        }
    }
    pub fn step(&self, step: &str, status: &str, detail: &str) {
        if self.json {
            self.emit(json!({ "event": "step", "step": step, "status": status, "detail": detail }));
        } else {
            println!("[{status:^5}] {step}: {detail}");
        }
    }
    pub fn say(&self, text: &str) {
        if self.json {
            self.emit(json!({ "event": "note", "text": text }));
        } else {
            println!("{text}");
        }
    }
}

// ------------------------------------------------------------------ questions

/// Questions. Each has a key (its flag name), one line on why, and a default.
pub trait Ask {
    fn interactive(&self) -> bool;
    fn text(&mut self, key: &str, q: &str, why: &str, default: &str) -> Result<String>;
    fn yes(&mut self, key: &str, q: &str, why: &str, default: bool) -> Result<bool>;
    fn pick(
        &mut self,
        key: &str,
        q: &str,
        why: &str,
        items: &[String],
        default: usize,
    ) -> Result<usize>;
    /// A question about money. The default is always No, and --yes never answers it.
    fn money(&mut self, q: &str) -> Result<bool>;
    /// A new password, typed twice.
    fn new_password(&mut self) -> Result<String>;
}

/// Prompts on the terminal (stderr).
pub struct Term;

impl Ask for Term {
    fn interactive(&self) -> bool {
        true
    }
    fn text(&mut self, _key: &str, q: &str, why: &str, default: &str) -> Result<String> {
        eprintln!("  {why}");
        let mut i = dialoguer::Input::<String>::new().with_prompt(q);
        if !default.is_empty() {
            i = i.default(default.to_string());
        } else {
            i = i.allow_empty(true);
        }
        Ok(i.interact_text()?.trim().to_string())
    }
    fn yes(&mut self, _key: &str, q: &str, why: &str, default: bool) -> Result<bool> {
        eprintln!("  {why}");
        Ok(dialoguer::Confirm::new()
            .with_prompt(q)
            .default(default)
            .interact()?)
    }
    fn pick(
        &mut self,
        _key: &str,
        q: &str,
        why: &str,
        items: &[String],
        default: usize,
    ) -> Result<usize> {
        eprintln!("  {why}");
        Ok(dialoguer::Select::new()
            .with_prompt(q)
            .items(items)
            .default(default)
            .interact()?)
    }
    fn money(&mut self, q: &str) -> Result<bool> {
        Ok(dialoguer::Confirm::new()
            .with_prompt(q)
            .default(false)
            .interact()?)
    }
    fn new_password(&mut self) -> Result<String> {
        let p = rpassword::prompt_password("New operator key password: ")?;
        let q = rpassword::prompt_password("Again: ")?;
        ensure!(p == q, "the passwords are not the same");
        ensure!(!p.is_empty(), "empty password");
        Ok(p)
    }
}

/// --no-input: answers come from flags, or the default with --yes.
pub struct NoInput {
    pub yes: bool,
}

impl NoInput {
    fn need(&self, key: &str) -> anyhow::Error {
        anyhow::anyhow!("--no-input: give --{key}, or --yes to take the default")
    }
}

impl Ask for NoInput {
    fn interactive(&self) -> bool {
        false
    }
    fn text(&mut self, key: &str, _q: &str, _why: &str, default: &str) -> Result<String> {
        if self.yes {
            Ok(default.to_string())
        } else {
            Err(self.need(key))
        }
    }
    fn yes(&mut self, key: &str, _q: &str, _why: &str, default: bool) -> Result<bool> {
        if self.yes {
            Ok(default)
        } else {
            Err(self.need(key))
        }
    }
    fn pick(
        &mut self,
        key: &str,
        _q: &str,
        _why: &str,
        _items: &[String],
        default: usize,
    ) -> Result<usize> {
        if self.yes {
            Ok(default)
        } else {
            Err(self.need(key))
        }
    }
    fn money(&mut self, _q: &str) -> Result<bool> {
        Ok(false)
    }
    fn new_password(&mut self) -> Result<String> {
        bail!("--no-input cannot type a password: use --key-password generate or --password-file")
    }
}

// ------------------------------------------------------------------ the world

/// The registry record of an owner (the parts the wizard uses).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct AgentView {
    pub stake: u128,
    pub joined_at: u64,
    pub exit_at: u64,
    pub op: Address,
    pub pending_op: Address,
}

/// Registry constants.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Consts {
    pub min_stake: u128,
    pub lock: u128,
    pub seniority: u64,
}

/// How the deployed contracts point at each other (the preflight checks them
/// against the manifest).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Links {
    /// registry.token()
    pub reg_token: Address,
    /// registry.PERMIT2()
    pub reg_permit2: Address,
    /// registry.IDENTITY() (0: none)
    pub reg_identity: Address,
    /// votes.registry()
    pub votes_registry: Address,
    /// votes.adjudicator()
    pub votes_adjudicator: Address,
    /// adjudicator.votes()
    pub adj_votes: Address,
}

/// The mismatches between the contracts and the manifest. Empty: all agree.
pub fn link_errors(n: &Net, l: &Links) -> Vec<String> {
    let mut e = vec![];
    let mut chk = |what: &str, got: Address, want: Address| {
        if got != want {
            e.push(format!("{what} is {got}, the manifest says {want}"));
        }
    };
    chk("registry.token()", l.reg_token, n.token);
    chk("registry.PERMIT2()", l.reg_permit2, n.permit2);
    chk("votes.registry()", l.votes_registry, n.registry);
    chk("votes.adjudicator()", l.votes_adjudicator, n.adjudicator);
    chk("adjudicator.votes()", l.adj_votes, n.votes);
    if let Some(i) = n.identity
        && l.reg_identity != Address::ZERO
    {
        chk("registry.IDENTITY()", l.reg_identity, i);
    }
    e
}

/// What the operator key sends.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OpTx {
    Accept(Address),
    Relay(Box<SignedJoin>),
}

/// Chain reads, operator sends and local probes. Tests use a mock.
#[allow(async_fn_in_trait)]
pub trait World {
    async fn chain_id(&self) -> Result<u64>;
    async fn code(&self, a: Address) -> Result<Bytes>;
    /// votes.panel() and votes.payouts(). An error means "not deployed".
    async fn net(&self) -> Result<(Address, Address)>;
    async fn consts(&self) -> Result<Consts>;
    async fn agent(&self, owner: Address) -> Result<AgentView>;
    async fn owner_of_op(&self, op: Address) -> Result<Address>;
    /// Each address that proposed `op` (OperatorProposed) since `from`, once, in
    /// order. Anyone who joined can propose any operator: these are only hints.
    async fn proposed_owners(&self, op: Address, from: u64) -> Result<Vec<Address>>;
    /// How the contracts point at each other.
    async fn links(&self) -> Result<Links>;
    async fn token_balance(&self, a: Address) -> Result<u128>;
    async fn eth_balance(&self, a: Address) -> Result<U256>;
    async fn allowance(&self, owner: Address, spender: Address) -> Result<u128>;
    async fn chain_time(&self) -> Result<u64>;
    async fn block(&self) -> Result<u64>;
    async fn token_separator(&self) -> Result<B256>;
    /// eth_call (read only).
    async fn eth_call(&self, to: Address, data: Bytes) -> Result<Bytes>;
    async fn drand(&self) -> Result<String>;
    fn which(&self, program: &str) -> bool;
    async fn test_runner(&self, c: &RunnerConfig) -> Result<String>;
    /// Sends with the operator key (policy checked). Returns the tx hash.
    async fn send(&mut self, s: &OpTx) -> Result<B256>;
    /// Wait between two chain polls.
    fn poll(&self) -> Duration {
        Duration::from_secs(6)
    }
}

// ------------------------------------------------------------------ pure rules

/// Where the operator stands on chain.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Bind {
    /// ownerOfOp(op) == owner: joined and bound.
    Done(Address),
    /// The owner proposed this operator; it must accept.
    Pending(Address),
    /// The owner joined with no operator, or another one: bind this one.
    Joined(Address),
    /// The owner has not joined.
    NotJoined(Address),
    /// The owner is not known yet (page or link with no address).
    Unknown,
}

/// The bind state from chain reads.
pub fn bind_state(
    op: Address,
    owner: Option<Address>,
    owner_of_op: Address,
    agent: Option<AgentView>,
) -> Result<Bind> {
    if owner_of_op != Address::ZERO {
        if let Some(o) = owner {
            ensure!(
                o == owner_of_op,
                "this operator key is bound to owner {owner_of_op}, not {o}"
            );
        }
        return Ok(Bind::Done(owner_of_op));
    }
    let Some(o) = owner else {
        return Ok(Bind::Unknown);
    };
    let a = agent.unwrap_or_default();
    if a.joined_at == 0 {
        return Ok(Bind::NotJoined(o));
    }
    ensure!(
        a.exit_at == 0,
        "owner {o} asked to exit; it cannot take a new operator (withdraw, then join again)"
    );
    if a.pending_op == op {
        Ok(Bind::Pending(o))
    } else {
        Ok(Bind::Joined(o))
    }
}

/// What a token can do. `token_caps` reads the token's own runtime code (PUSH4
/// of each selector). A proxy (real USDG is one) has none of them in its own
/// code, so the preflight also asks the token for EIP-3009 with an eth_call
/// (`eip3009_probe`). Mint stays false for a proxy: the free test mint is only
/// on the plain Mock USDG.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Caps {
    pub mint: bool,
    pub auth: bool,
}

/// The calldata of `authorizationState(address(1), bytes32(0))` (EIP-3009).
pub fn eip3009_probe() -> Bytes {
    let mut d = alloy::primitives::keccak256("authorizationState(address,bytes32)")[..4].to_vec();
    d.extend_from_slice(Address::with_last_byte(1).into_word().as_slice());
    d.extend_from_slice(B256::ZERO.as_slice());
    Bytes::from(d)
}

/// True when the probe answer is one ABI bool: the token has EIP-3009.
pub fn eip3009_answer_ok(r: &Result<Bytes>) -> bool {
    match r {
        Ok(b) => b.len() == 32 && b[..31].iter().all(|x| *x == 0) && b[31] <= 1,
        Err(_) => false,
    }
}

fn has_selector(code: &[u8], sel: [u8; 4]) -> bool {
    code.windows(5).any(|w| w[0] == 0x63 && w[1..] == sel[..])
}

pub fn token_caps(code: &[u8]) -> Caps {
    // receiveWithAuthorization(address,address,uint256,uint256,uint256,bytes32,uint8,bytes32,bytes32)
    let rwa = alloy::primitives::keccak256(
        "receiveWithAuthorization(address,address,uint256,uint256,uint256,bytes32,uint8,bytes32,bytes32)",
    );
    Caps {
        mint: has_selector(code, crate::abi::IMintable::mintCall::SELECTOR),
        auth: has_selector(code, rwa[..4].try_into().unwrap_or_default()),
    }
}

/// The token's EIP-712 name and version: the known name whose domain separator
/// equals the token's DOMAIN_SEPARATOR().
pub fn resolve_domain(sep: B256, chain_id: u64, token: Address) -> Option<(String, String)> {
    hashes::TOKEN_NAMES.iter().find_map(|n| {
        (hashes::token_domain(n, "1", chain_id, token).separator() == sep)
            .then(|| (n.to_string(), "1".to_string()))
    })
}

/// What the owner or the operator lacks.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Need {
    pub who: String,
    pub address: Address,
    pub what: String,
    pub have: String,
    pub want: String,
}

/// The funding check.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Funding {
    /// Test USDG to mint in the owner's plan.
    pub mint: u128,
    /// ETH the owner sends to the operator in its plan.
    pub operator_gas: U256,
    pub needs: Vec<Need>,
}

/// Inputs of the funding check.
#[derive(Debug, Clone, Copy)]
pub struct FundIn {
    pub mode: Mode,
    pub caps: Caps,
    pub stake: u128,
    pub joined: bool,
    pub owner: Option<Address>,
    pub owner_usdg: u128,
    pub owner_eth: U256,
    pub operator: Address,
    pub op_eth: U256,
    /// The owner's token allowance to Permit2 (mode permit2 only).
    pub permit2_allowance: u128,
}

pub fn funding(f: FundIn) -> Funding {
    let mut out = Funding::default();
    let short = if f.joined || f.owner.is_none() {
        0
    } else {
        f.stake.saturating_sub(f.owner_usdg)
    };
    if short > 0 {
        if f.caps.mint {
            out.mint = short;
        } else if let Some(o) = f.owner {
            out.needs.push(Need {
                who: "owner".into(),
                address: o,
                what: "USDG".into(),
                have: fmt_units6(f.owner_usdg),
                want: fmt_units6(f.stake),
            });
        }
    }
    let op_short = f.op_eth < U256::from(OP_GAS_MIN);
    if op_short {
        if f.mode == Mode::Auth {
            out.needs.push(Need {
                who: "operator".into(),
                address: f.operator,
                what: "ETH".into(),
                have: alloy::primitives::utils::format_ether(f.op_eth),
                want: alloy::primitives::utils::format_ether(U256::from(OP_GAS_MIN)),
            });
        } else {
            out.operator_gas = U256::from(OP_GAS_SEND);
        }
    }
    // Owner gas: only when the plan has an owner transaction (mint, approve, join,
    // setOperator, gas send). Auth, and permit2 with an allowance that covers the
    // stake, need only a signature.
    let owner_txs = out.mint > 0
        || !out.operator_gas.is_zero()
        || f.joined
        || match f.mode {
            Mode::Auth => false,
            Mode::Permit2 => f.permit2_allowance < f.stake,
            _ => true,
        };
    if let Some(o) = f.owner
        && owner_txs
    {
        let want = out.operator_gas + U256::from(OWNER_GAS_MIN);
        if f.owner_eth < want {
            out.needs.push(Need {
                who: "owner".into(),
                address: o,
                what: "ETH".into(),
                have: alloy::primitives::utils::format_ether(f.owner_eth),
                want: alloy::primitives::utils::format_ether(want),
            });
        }
    }
    out
}

/// Model CLIs on PATH, in order of preference. codex is not offered: it needs a
/// second OS user (see docs/run-an-agent.md).
pub fn detect_runners<W: World>(w: &W) -> Vec<String> {
    let mut v = vec![];
    if w.which("claude") {
        v.push("claude".to_string());
    }
    if w.which("ollama") {
        v.push("ollama".to_string());
    }
    v.push("openai".to_string());
    v
}

/// True if `program` is a file in one of the PATH folders.
pub fn on_path(program: &str) -> bool {
    std::env::var("PATH")
        .unwrap_or_default()
        .split(':')
        .any(|d| !d.is_empty() && Path::new(d).join(program).is_file())
}

/// The launchd plist (macOS).
pub fn launchd_plist(label: &str, bin: &Path, home: &Path, pw: &Path, log: &Path) -> String {
    let x = |p: &Path| {
        p.display()
            .to_string()
            .replace('&', "&amp;")
            .replace('<', "&lt;")
            .replace('>', "&gt;")
    };
    let path = std::env::var("PATH").unwrap_or_else(|_| "/usr/bin:/bin".into());
    format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>{label}</string>
  <key>ProgramArguments</key>
  <array>
    <string>{bin}</string>
    <string>--home</string><string>{home}</string>
    <string>--password-file</string><string>{pw}</string>
    <string>run</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>{path}</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>StandardOutPath</key><string>{log}</string>
  <key>StandardErrorPath</key><string>{log}</string>
</dict>
</plist>
"#,
        bin = x(bin),
        home = x(home),
        pw = x(pw),
        log = x(log),
        path = path.replace('&', "&amp;").replace('<', "&lt;"),
    )
}

/// The systemd user unit (Linux).
pub fn systemd_unit(name: &str, bin: &Path, home: &Path, pw: &Path) -> String {
    let q = |p: &Path| format!("\"{}\"", p.display().to_string().replace('"', "\\\""));
    let path = std::env::var("PATH").unwrap_or_else(|_| "/usr/bin:/bin".into());
    format!(
        "[Unit]\nDescription=seer-agent {name}\nAfter=network-online.target\nWants=network-online.target\n\n\
         [Service]\nEnvironment=\"PATH={path}\"\nExecStart={} --home {} --password-file {} run\n\
         KillSignal=SIGINT\nRestart=always\nRestartSec=30\n\n[Install]\nWantedBy=default.target\n",
        q(bin),
        q(home),
        q(pw)
    )
}

/// True when this wizard installed the service file at `path` before (the state
/// names it) and the file is still there. A re-run then skips the install.
pub fn service_installed(state_service: Option<&str>, path: &Path) -> bool {
    state_service.is_some_and(|s| Path::new(s) == path) && path.is_file()
}

/// The default agent name: `seer-agent-<4 hex of the operator>`.
pub fn default_name(op: Address) -> String {
    format!("seer-agent-{}", &hex::encode(op.as_slice())[..4])
}

/// The address field of a cast keystore (no decryption).
pub fn cast_account_address(name: &str) -> Option<Address> {
    ensure_name(name).ok()?;
    let home = std::env::var("HOME").ok()?;
    let p = Path::new(&home).join(".foundry/keystores").join(name);
    let v: Value = serde_json::from_str(&std::fs::read_to_string(p).ok()?).ok()?;
    let a = v["address"].as_str()?;
    let a = if a.starts_with("0x") {
        a.to_string()
    } else {
        format!("0x{a}")
    };
    a.parse().ok()
}

fn ensure_name(n: &str) -> Result<()> {
    ensure!(
        !n.is_empty()
            && n.chars()
                .all(|c| c.is_ascii_alphanumeric() || "-_.".contains(c))
            && !n.starts_with('.'),
        "bad cast account name {n:?}"
    );
    Ok(())
}

// ------------------------------------------------------------------ the wizard

/// Everything a run of the wizard needs.
pub struct Wizard<'a, W: World, A: Ask> {
    pub w: W,
    pub ask: A,
    pub out: Out,
    pub args: &'a SetupArgs,
    pub home: PathBuf,
    pub net: Net,
    pub manifest_src: String,
    pub st: State,
    /// --password-file of the CLI.
    pub password_file: Option<PathBuf>,
}

/// What the preflight found.
#[derive(Debug, Clone)]
pub struct Pre {
    pub panel: Address,
    pub payouts: Address,
    pub caps: Caps,
    pub domain: Option<(String, String)>,
    pub consts: Consts,
}

impl<W: World, A: Ask> Wizard<'_, W, A> {
    fn save(&self) -> Result<()> {
        self.st.save(&self.home)
    }

    fn names(&self, op: Address) -> Names {
        Names {
            chain_id: self.net.chain_id,
            registry: self.net.registry,
            token: self.net.token,
            permit2: self.net.permit2,
            operator: op,
            identity: self.net.identity,
            foreign: !self.net.builtin_diff().is_empty(),
        }
    }

    /// Runs the wizard. Returns the exit code.
    pub async fn run(&mut self) -> Result<Exit> {
        // S0
        let pre = self.preflight().await?;
        // S1
        self.home_step()?;
        // S2
        let op = self.key_step()?;
        self.name_step(op)?;
        // S3
        self.config_step(&pre)?;
        // S4
        self.runner_step().await?;
        // S5
        self.policy_step()?;
        // S6
        let mut bind = self.owner_step(op).await?;
        if bind == Bind::Unknown && self.args.auth.is_none() {
            // Someone proposed this operator, but the human has not named the
            // owner: ask, or stop with exit 10. Never accept it on our own.
            match self.confirm_candidate(op, &mut vec![]).await? {
                Err(e) => return Ok(e),
                Ok(Some(o)) => {
                    self.st.owner = Some(o);
                    self.save()?;
                    bind = self.bind_now(op).await?;
                }
                Ok(None) => {}
            }
        }
        let mut relayed = false;
        if let Some(blob) = self.args.auth.clone() {
            let sj = handoff::parse_signed(&blob)?;
            if !matches!(bind, Bind::Done(_)) {
                if let Some(e) = self.relay(op, &pre, sj).await? {
                    return Ok(e);
                }
                relayed = true;
                bind = self.bind_now(op).await?;
            }
        }
        if !matches!(bind, Bind::Done(_) | Bind::Pending(_)) {
            // S7 to S10
            match self.join_steps(op, &pre, bind).await? {
                Ok(b) => bind = b,
                Err(e) => return Ok(e),
            }
        } else if !relayed {
            for s in ["stake", "funding", "confirm", "owner hand-off"] {
                self.out.step(
                    s,
                    "skip",
                    "done on chain: the owner joined and proposed or bound this operator",
                );
            }
        }
        // S11
        if let Bind::Pending(o) = bind {
            if let Some(e) = self.accept_step(op, o).await? {
                return Ok(e);
            }
            bind = self.bind_now(op).await?;
        }
        let Bind::Done(owner) = bind else {
            bail!("the operator is not bound yet ({bind:?})");
        };
        self.out.step(
            "accept operator",
            "ok",
            &format!("ownerOfOp({op}) = {owner} on chain"),
        );
        self.write_owner(owner)?;
        // S12
        self.register_step(op)?;
        // S13
        self.service_step()?;
        let a = self.w.agent(owner).await?;
        let enters = a.joined_at + pre.consts.seniority;
        self.out.emit(
            json!({ "event": "done", "operator": op.to_string(), "owner": owner.to_string(),
            "stake": a.stake.to_string(), "entersDraw": rfc3339(enters) }),
        );
        if !self.out.json {
            println!(
                "Set up. Operator {op}, owner {owner}, stake {} USDG. The agent enters the draw at {}.",
                fmt_units6(a.stake),
                rfc3339(enters)
            );
        }
        Ok(Exit::Done)
    }

    async fn preflight(&mut self) -> Result<Pre> {
        let n = self.net.clone();
        ensure!(
            n.chain_id == CHAIN_ID,
            "the manifest is for chain {}, not {CHAIN_ID}",
            n.chain_id
        );
        // A home stays on the addresses it was set up with.
        let hash = n.addr_hash();
        if let Some(h) = self.st.manifest_hash {
            ensure!(
                h == hash,
                "this home was set up with other contract addresses (manifest: {}). Give the same --manifest, or use a new --home",
                self.st.manifest.as_deref().unwrap_or("?")
            );
        }
        let diff = n.builtin_diff();
        if !diff.is_empty() {
            self.out
                .emit(json!({ "event": "warning", "what": "foreign_manifest",
                "manifest": self.manifest_src, "differs": diff,
                "text": "these addresses are not the ones built into seer-agent" }));
            if !self.out.json {
                eprintln!(
                    "WARNING: the manifest {} names other addresses than the built-in one: {}. Do not go on unless you trust its source.",
                    self.manifest_src,
                    diff.join(", ")
                );
            }
            let ok = self.args.allow_foreign_manifest
                || (self.st.foreign_manifest_ok && self.st.manifest_hash == Some(hash));
            ensure!(
                ok,
                "the manifest {} is not the built-in one ({} differ). A wrong manifest can send the stake to a fake registry. Use the built-in manifest, or pass --allow-foreign-manifest only if you trust its source",
                self.manifest_src,
                diff.join(", ")
            );
        }
        let id = self.w.chain_id().await.context("RPC")?;
        ensure!(
            id == n.chain_id,
            "the RPC gives chain {id}, not {}",
            n.chain_id
        );
        for (name, a) in [
            ("SeerAgentRegistry", n.registry),
            ("SeerNetVotes", n.votes),
            ("SeerNetAdjudicator", n.adjudicator),
            ("token", n.token),
            ("Permit2", n.permit2),
        ] {
            let c = self.w.code(a).await?;
            ensure!(
                !c.is_empty(),
                "no code at {name} {a}: wrong manifest or RPC"
            );
        }
        let (panel, payouts) = self.w.net().await.map_err(|e| {
            anyhow::anyhow!(
                "the panel is not deployed: votes.panel() fails ({e:#}). Wait for the panel deploy, then run setup again"
            )
        })?;
        ensure!(
            panel != Address::ZERO && payouts != Address::ZERO,
            "the panel is not deployed: votes.panel() or votes.payouts() is 0"
        );
        if let Some(p) = n.panel {
            ensure!(
                p == panel,
                "manifest SeerNetPanel {p} is not votes.panel() {panel}"
            );
        }
        if let Some(p) = n.payouts {
            ensure!(
                p == payouts,
                "manifest SeerNetPayouts {p} is not votes.payouts() {payouts}"
            );
        }
        for (name, a) in [("SeerNetPanel", panel), ("SeerNetPayouts", payouts)] {
            ensure!(!self.w.code(a).await?.is_empty(), "no code at {name} {a}");
        }
        let errs = link_errors(&n, &self.w.links().await?);
        ensure!(
            errs.is_empty(),
            "the manifest does not match the contracts: {}. Use the manifest of this deploy",
            errs.join("; ")
        );
        let mut caps = token_caps(&self.w.code(n.token).await?);
        if !caps.auth {
            // A proxy token: ask the token itself.
            caps.auth = eip3009_answer_ok(&self.w.eth_call(n.token, eip3009_probe()).await);
        }
        let domain = match self.w.token_separator().await {
            Ok(s) => resolve_domain(s, n.chain_id, n.token),
            Err(_) => None,
        };
        let consts = self.w.consts().await?;
        let relay = self.w.drand().await.context("drand relay")?;
        let t = self.w.chain_time().await?;
        let skew = now() as i64 - t as i64;
        ensure!(
            skew.abs() < 120,
            "the local clock is {skew} s off the chain; fix the clock (NTP)"
        );
        self.out.step(
            "preflight",
            "ok",
            &format!(
                "chain {id}; contracts found (manifest: {}); panel {panel}, payouts {payouts}; drand {relay}; clock {skew:+} s; token: {}{}",
                self.manifest_src,
                if caps.auth && domain.is_some() { "one-signature join (EIP-3009)" } else { "approve or Permit2" },
                if caps.mint { ", test mint" } else { "" }
            ),
        );
        Ok(Pre {
            panel,
            payouts,
            caps,
            domain,
            consts,
        })
    }

    fn home_step(&mut self) -> Result<()> {
        let h = &self.home;
        if h.exists() {
            let ours = ["operator.json", "config.toml", STATE_FILE];
            let other = std::fs::read_dir(h)?.filter_map(|e| e.ok()).any(|e| {
                let n = e.file_name().to_string_lossy().to_string();
                !n.starts_with('.')
                    && !ours.contains(&n.as_str())
                    && ![
                        "operator.txt",
                        "operator.pw",
                        "policy.toml",
                        "registration.json",
                        "state.json",
                        "outbox",
                        "evidence",
                    ]
                    .contains(&n.as_str())
            });
            ensure!(
                !other || h.join("operator.json").exists(),
                "{} has other files and no operator key; pick an empty folder with --home",
                h.display()
            );
        }
        std::fs::create_dir_all(h)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(h, std::fs::Permissions::from_mode(0o700))?;
        }
        if self.st.manifest.is_none() {
            self.st.manifest = Some(self.manifest_src.clone());
        }
        if self.st.manifest_hash.is_none() {
            self.st.manifest_hash = Some(self.net.addr_hash());
        }
        if !self.net.builtin_diff().is_empty() && self.args.allow_foreign_manifest {
            self.st.foreign_manifest_ok = true;
        }
        self.save()?;
        self.out.step("home", "ok", &format!("{}", h.display()));
        Ok(())
    }

    fn password_path(&self) -> Option<PathBuf> {
        self.password_file
            .clone()
            .or_else(|| self.st.password_file.clone())
            .or_else(|| {
                let p = self.home.join("operator.pw");
                p.exists().then_some(p)
            })
    }

    fn key_step(&mut self) -> Result<Address> {
        let ks = self.home.join("operator.json");
        let txt = self.home.join("operator.txt");
        if ks.exists() {
            if let Some(a) = std::fs::read_to_string(&txt)
                .ok()
                .and_then(|s| s.trim().parse::<Address>().ok())
            {
                // The only other answer is a stop, so a run with no prompts (a
                // re-run after exit 10 or 11) reuses the key with no flag.
                let reuse = !self.ask.interactive()
                    || self.ask.yes(
                        "yes",
                        &format!("Reuse the operator key {a}?"),
                        "A key exists in this home. The wizard never overwrites a key.",
                        true,
                    )?;
                ensure!(
                    reuse,
                    "the wizard never overwrites a key: use another --home for a new key"
                );
                self.st.operator = Some(a);
                if self.st.password_file.is_none() {
                    self.st.password_file = self.password_path();
                }
                self.save()?;
                self.out.step("operator key", "skip", &format!("reuse {a}"));
                return Ok(a);
            }
            // A keystore with no operator.txt: open it to learn the address.
            let pw = match self.password_path() {
                Some(p) => keystore::password(Some(&p), false)?,
                None if self.ask.interactive() => keystore::password(None, false)?,
                None => bail!("--no-input: give --password-file to open {}", ks.display()),
            };
            let s = keystore::open(&ks, &pw)?;
            write_atomic(&txt, format!("{}\n", s.address()).as_bytes(), false)?;
            self.st.operator = Some(s.address());
            self.save()?;
            self.out
                .step("operator key", "skip", &format!("reuse {}", s.address()));
            return Ok(s.address());
        }
        let choice = match (self.password_file.as_ref(), self.args.key_password) {
            (Some(_), _) => None,
            (None, Some(c)) => Some(c),
            (None, None) => Some(
                match self.ask.pick(
                    "key-password",
                    "Operator key password?",
                    "The operator key is kept encrypted. A service must read the password from a 0600 file.",
                    &[
                        "Generate one into <home>/operator.pw (0600)".into(),
                        "Type one (twice)".into(),
                    ],
                    0,
                )? {
                    0 => PwChoice::Generate,
                    _ => PwChoice::Type,
                },
            ),
        };
        let (pw, file) = match (choice, self.password_file.clone()) {
            (None, Some(f)) => (keystore::password(Some(&f), false)?, Some(f)),
            (Some(PwChoice::Generate), _) => {
                let p = hex::encode(crate::owner::random_b256().as_slice());
                let f = self.home.join("operator.pw");
                ensure!(!f.exists(), "{} exists; refusing to overwrite", f.display());
                write_atomic(&f, format!("{p}\n").as_bytes(), true)?;
                (p, Some(f))
            }
            (Some(PwChoice::Type), _) => (self.ask.new_password()?, None),
            (None, None) => bail!("no password source"),
        };
        let s = keystore::create(&ks, &pw)?;
        write_atomic(&txt, format!("{}\n", s.address()).as_bytes(), false)?;
        self.st.operator = Some(s.address());
        self.st.password_file = file.clone();
        self.save()?;
        self.out.step(
            "operator key",
            "ok",
            &format!(
                "new key {} in {} (0600){}",
                s.address(),
                ks.display(),
                file.map(|f| format!("; password file {}", f.display()))
                    .unwrap_or_default()
            ),
        );
        Ok(s.address())
    }

    fn name_step(&mut self, op: Address) -> Result<()> {
        let name = match (&self.args.name, &self.st.name) {
            (Some(n), _) => n.clone(),
            (None, Some(n)) => n.clone(),
            (None, None) => self.ask.text(
                "name",
                "Agent name?",
                "It goes in the ERC-8004 registration file. Use a distinct name, not the host name.",
                &default_name(op),
            )?,
        };
        let n = name.trim();
        ensure!(
            !n.is_empty() && !n.eq_ignore_ascii_case("seer"),
            "use a distinct agent name, not a bare \"Seer\""
        );
        self.st.name = Some(n.to_string());
        self.save()?;
        self.out.step("name", "ok", n);
        Ok(())
    }

    fn config_step(&mut self, pre: &Pre) -> Result<()> {
        let p = self.home.join("config.toml");
        let mut cfg = if p.exists() {
            Config::load(&self.home)?
        } else {
            Config::starter()
        };
        cfg.rpc_url = self.args.rpc_url.clone();
        cfg.chain_id = self.net.chain_id;
        cfg.registry = self.net.registry;
        cfg.votes = self.net.votes;
        cfg.adjudicator = self.net.adjudicator;
        cfg.token = self.net.token;
        // The agent reads them from votes; set only if the manifest names them.
        cfg.panel = self.net.panel;
        cfg.payouts = self.net.payouts;
        if cfg.from_block == 0 || cfg.from_block < self.net.deploy_block {
            cfg.from_block = self.net.deploy_block;
        }
        write_atomic(&p, toml::to_string_pretty(&cfg)?.as_bytes(), false)?;
        let reg = registration::registration(
            self.st.name.as_deref().unwrap_or("seer-agent"),
            cfg.chain_id,
            cfg.registry,
            &self
                .net
                .identity
                .map(|a| a.to_string())
                .unwrap_or_else(|| registration::IDENTITY_46630.into()),
            None,
        );
        write_atomic(
            &self.home.join("registration.json"),
            serde_json::to_string_pretty(&reg)?.as_bytes(),
            false,
        )?;
        self.out.step(
            "network config",
            "ok",
            &format!(
                "config.toml: registry {}, votes {}, from_block {} (panel {} and payouts {} come from votes)",
                cfg.registry, cfg.votes, cfg.from_block, pre.panel, pre.payouts
            ),
        );
        Ok(())
    }

    async fn runner_step(&mut self) -> Result<()> {
        let mut cfg = Config::load(&self.home)?;
        let found = detect_runners(&self.w);
        let kind = match (&self.args.runner, &self.st.runner) {
            (Some(r), _) => r.clone(),
            (None, Some(r)) => r.clone(),
            (None, None) => {
                let labels: Vec<String> = found
                    .iter()
                    .map(|k| match k.as_str() {
                        "claude" => {
                            "claude (Claude Code CLI you are logged in to; web search on)".into()
                        }
                        "ollama" => "ollama (a local model)".into(),
                        _ => {
                            "openai (an OpenAI-compatible local URL, for example LM Studio)".into()
                        }
                    })
                    .collect();
                let i = self.ask.pick(
                    "runner",
                    "Which model answers the questions?",
                    "Your own model does the work. The wizard never asks for an API key. codex needs a second OS user: see the runbook.",
                    &labels,
                    0,
                )?;
                found[i].clone()
            }
        };
        ensure!(
            matches!(kind.as_str(), "claude" | "ollama" | "openai"),
            "runner {kind:?}: the wizard sets up claude, ollama or openai. codex needs a second OS user (docs/run-an-agent.md)"
        );
        if kind == "claude" && !self.w.which("claude") {
            bail!("claude is not on PATH: install Claude Code and log in, or pick another runner");
        }
        // On a re-run with the same runner kind, keep the URL and the model of
        // config.toml. A flag changes them; a default never replaces them.
        let prev = cfg.runner.clone();
        let same = prev.kind == kind;
        let prev_url = prev.url.clone().filter(|u| same && !u.is_empty());
        let prev_model = Some(prev.model.clone()).filter(|m| same && !m.is_empty());
        cfg.runner.kind = kind.clone();
        cfg.runner.api_key_env = None;
        match kind.as_str() {
            "claude" => {
                cfg.runner.model = "claude".into();
                cfg.runner.url = None;
            }
            "ollama" => {
                let m = match (&self.args.model, prev_model) {
                    (Some(m), _) => m.clone(),
                    (None, Some(m)) => m,
                    (None, None) => self.ask.text(
                        "model",
                        "Ollama model?",
                        "The model must be pulled (ollama pull <model>).",
                        "llama3.1",
                    )?,
                };
                cfg.runner.model = m;
                cfg.runner.url = Some(
                    self.args
                        .runner_url
                        .clone()
                        .or(prev_url)
                        .unwrap_or_else(|| "http://127.0.0.1:11434".into()),
                );
            }
            _ => {
                let u = match (&self.args.runner_url, prev_url) {
                    (Some(u), _) => u.clone(),
                    (None, Some(u)) => u,
                    (None, None) => self.ask.text(
                        "runner-url",
                        "OpenAI-compatible URL?",
                        "A local server (no key). The wizard never asks for an API key.",
                        "http://127.0.0.1:1234/v1",
                    )?,
                };
                cfg.runner.url = Some(u);
                cfg.runner.model = match (&self.args.model, prev_model) {
                    (Some(m), _) => m.clone(),
                    (None, Some(m)) => m,
                    (None, None) => {
                        self.ask
                            .text("model", "Model name?", "The server's model id.", "local")?
                    }
                };
            }
        }
        // A new URL or model must pass the test prompt again.
        if !same || prev.url != cfg.runner.url || prev.model != cfg.runner.model {
            self.st.runner_tested = false;
        }
        write_atomic(
            &self.home.join("config.toml"),
            toml::to_string_pretty(&cfg)?.as_bytes(),
            false,
        )?;
        self.st.runner = Some(kind.clone());
        self.save()?;
        let test = if self.st.runner_tested {
            false
        } else {
            match self.args.test_prompt {
                Some(y) => y == YesNo::Yes,
                None => self.ask.yes(
                    "test-prompt",
                    "Run one test prompt now?",
                    "It checks that the model answers before the agent depends on it.",
                    true,
                )?,
            }
        };
        if test {
            match self.w.test_runner(&cfg.runner).await {
                Ok(r) => {
                    self.st.runner_tested = true;
                    self.save()?;
                    self.out.step(
                        "model runner",
                        "ok",
                        &format!(
                            "{kind} answered: {}",
                            r.chars().take(60).collect::<String>()
                        ),
                    );
                }
                Err(e) => {
                    self.out
                        .step("model runner", "fail", &format!("{kind}: {e:#}"));
                    bail!("the model runner did not answer");
                }
            }
        } else {
            self.out.step("model runner", "ok", &kind);
        }
        Ok(())
    }

    fn policy_step(&mut self) -> Result<()> {
        let p = self.home.join("policy.toml");
        if p.exists() {
            let pol = Policy::load(&self.home)?;
            let need = ["acceptOperator", "joinWithAuthorization", "joinWithPermit2"];
            let reg = pol
                .tx
                .allow
                .iter()
                .filter(|a| a.contract == "registry")
                .flat_map(|a| a.functions.iter())
                .cloned()
                .collect::<Vec<_>>();
            let miss: Vec<&str> = need
                .iter()
                .copied()
                .filter(|f| !reg.iter().any(|g| g == f))
                .collect();
            if miss.is_empty() {
                self.out.step(
                    "policy",
                    "skip",
                    "policy.toml exists and allows the setup calls",
                );
            } else {
                self.out.step(
                    "policy",
                    "warn",
                    &format!("policy.toml does not allow {} on the registry; the relay or accept will be refused", miss.join(", ")),
                );
            }
            self.st.policy = true;
            return self.save();
        }
        let keep = match self.args.default_policy {
            Some(y) => y == YesNo::Yes,
            None => self.ask.yes(
                "default-policy",
                "Keep the default limits (5M gas per tx, 30M gas per day, 20 votes per day, x402 0)?",
                "The policy limits what the hot operator key may sign, outside the model.",
                true,
            )?,
        };
        write_atomic(&p, Policy::EXAMPLE.as_bytes(), false)?;
        Policy::load(&self.home)?;
        self.st.policy = true;
        self.save()?;
        self.out.step(
            "policy",
            "ok",
            if keep {
                "default limits in policy.toml"
            } else {
                "policy.toml written with the defaults; edit it, then run `seer-agent policy simulate`"
            },
        );
        Ok(())
    }

    /// The bind state for the owner the human gave (--owner, the state, a
    /// signed blob the CLI checked, the wallet on the local page) or the chain
    /// bind. Never an owner that only an OperatorProposed event names: anyone who
    /// joined can propose any operator.
    async fn bind_now(&self, op: Address) -> Result<Bind> {
        let o2 = self.w.owner_of_op(op).await?;
        let owner = match self.st.owner {
            Some(o) => Some(o),
            None if o2 != Address::ZERO => Some(o2),
            None => None,
        };
        let agent = match owner {
            Some(o) => Some(self.w.agent(o).await?),
            None => None,
        };
        bind_state(op, owner, o2, agent)
    }

    /// Owners that proposed this operator and still have it pending. Only hints.
    async fn candidates(&self, op: Address) -> Result<Vec<Address>> {
        let from = self
            .st
            .plan
            .as_ref()
            .map(|p| p.block)
            .unwrap_or(self.net.deploy_block);
        let mut v = vec![];
        for c in self.w.proposed_owners(op, from).await? {
            let a = self.w.agent(c).await?;
            if a.pending_op == op && a.exit_at == 0 && !v.contains(&c) {
                v.push(c);
            }
        }
        Ok(v)
    }

    /// The owner is not known, but the chain shows owners that proposed this
    /// operator. A human must say which one is theirs. In a terminal, ask (the
    /// default is No). With --no-input, stop with exit 10 and the candidates.
    /// Ok(Some(owner)) when the human confirmed one.
    async fn confirm_candidate(
        &mut self,
        op: Address,
        refused: &mut Vec<Address>,
    ) -> Result<std::result::Result<Option<Address>, Exit>> {
        let c: Vec<Address> = self
            .candidates(op)
            .await?
            .into_iter()
            .filter(|c| !refused.contains(c))
            .collect();
        if c.is_empty() {
            return Ok(Ok(None));
        }
        if !self.ask.interactive() {
            self.out.emit(json!({ "event": "need", "need": "owner_confirm", "operator": op.to_string(),
                "candidates": c.iter().map(|a| a.to_string()).collect::<Vec<_>>(),
                "text": "an address proposed this operator, but the owner is not known. Anyone who joined can propose any operator. Ask the human for the owner wallet address, then run setup again with --owner <address>" }));
            if !self.out.json {
                println!(
                    "These addresses proposed operator {op}: {}. Run setup again with --owner <your owner wallet>.",
                    c.iter()
                        .map(|a| a.to_string())
                        .collect::<Vec<_>>()
                        .join(", ")
                );
            }
            self.out.step(
                "owner hand-off",
                "wait",
                "the owner is not confirmed: give --owner (exit 10)",
            );
            return Ok(Err(Exit::Owner));
        }
        for a in c {
            let yes = self.ask.money(&format!(
                "Owner {a} proposed this operator. Is {a} your owner wallet? (No if you do not know it)"
            ))?;
            if yes {
                return Ok(Ok(Some(a)));
            }
            refused.push(a);
        }
        Ok(Ok(None))
    }

    async fn owner_step(&mut self, op: Address) -> Result<Bind> {
        // The chain first: a bound operator names its owner.
        let o2 = self.w.owner_of_op(op).await?;
        if o2 != Address::ZERO {
            if let Some(o) = self.args.owner.or(self.st.owner) {
                ensure!(o == o2, "this operator key is bound to owner {o2}, not {o}");
            }
            self.st.owner = Some(o2);
            self.save()?;
            self.out
                .step("owner", "skip", &format!("bound on chain to owner {o2}"));
            return Ok(Bind::Done(o2));
        }
        let sign = match (self.args.owner_sign, self.st.owner_sign) {
            (Some(s), _) => s,
            (None, Some(s)) => s,
            (None, None) => {
                let items = [
                    "Browser wallet on this computer (a local page)".to_string(),
                    "A link to open on another device (QR code)".to_string(),
                    "A cast keystore account (I run the printed cast commands)".to_string(),
                ];
                let def = usize::from(!self.ask.interactive());
                match self.ask.pick(
                    "owner-sign",
                    "How does the owner sign?",
                    "The owner holds the stake. Its key never comes to this machine.",
                    &items,
                    def,
                )? {
                    0 => OwnerSign::Page,
                    1 => OwnerSign::Link,
                    _ => OwnerSign::Cast,
                }
            }
        };
        if sign == OwnerSign::Cast && !self.ask.interactive() {
            bail!(
                "--no-input refuses the cast account mode: an AI must never handle a keystore password. Use --owner-sign link"
            );
        }
        self.st.owner_sign = Some(sign);
        let mut owner = self.args.owner.or(self.st.owner);
        if sign == OwnerSign::Cast {
            let acct = match (&self.args.cast_account, &self.st.cast_account) {
                (Some(a), _) => a.clone(),
                (None, Some(a)) => a.clone(),
                (None, None) => self.ask.text(
                    "cast-account",
                    "cast account name?",
                    "The name in ~/.foundry/keystores. The wizard reads only its public address.",
                    "",
                )?,
            };
            ensure_name(&acct)?;
            if owner.is_none() {
                owner = cast_account_address(&acct);
            }
            self.st.cast_account = Some(acct);
        }
        if owner.is_none() && self.ask.interactive() {
            let t = self.ask.text(
                "owner",
                "Owner address? (Enter: connect the wallet later)",
                "The public address of the wallet that holds the stake. Never a key.",
                "",
            )?;
            if !t.is_empty() {
                owner = Some(t.parse().context("owner address")?);
            }
        }
        ensure!(
            sign != OwnerSign::Cast || owner.is_some(),
            "give the owner address of the cast account (--owner)"
        );
        if let Some(o) = owner {
            ensure!(
                o != op,
                "the owner and the operator must be different addresses"
            );
        }
        self.st.owner = owner;
        self.save()?;
        let b = self.bind_now(op).await?;
        self.out.step(
            "owner",
            "ok",
            &match owner {
                Some(o) => format!("{o} ({sign:?})"),
                None => format!("connects in the wallet ({sign:?})"),
            },
        );
        Ok(b)
    }

    fn mode(&self, pre: &Pre, sign: OwnerSign) -> Result<Mode> {
        let auth_ok = pre.caps.auth && pre.domain.is_some();
        let m = match (self.args.mode, self.st.mode) {
            (Some(m), _) => m,
            (None, Some(m)) => m,
            (None, None) if sign == OwnerSign::Cast => Mode::Approve,
            (None, None) if auth_ok => Mode::Auth,
            (None, None) => Mode::Approve,
        };
        ensure!(m != Mode::Stop, "mode stop is for stop-operator");
        ensure!(
            m != Mode::Auth || auth_ok,
            "the token has no EIP-3009 receiveWithAuthorization (or an unknown EIP-712 domain): use --mode approve or permit2"
        );
        ensure!(
            sign != OwnerSign::Cast || m == Mode::Approve,
            "the cast path prints transactions: use --mode approve"
        );
        Ok(m)
    }

    /// S7 to S10. Ok(Ok(bind)) to go on; Ok(Err(exit)) to stop with a code.
    async fn join_steps(
        &mut self,
        op: Address,
        pre: &Pre,
        bind: Bind,
    ) -> Result<std::result::Result<Bind, Exit>> {
        let sign = self.st.owner_sign.unwrap_or(OwnerSign::Link);
        let joined = matches!(bind, Bind::Joined(_));
        let owner = match bind {
            Bind::Joined(o) | Bind::NotJoined(o) => Some(o),
            _ => None,
        };
        // S7 stake
        let stake = if joined {
            let a = self.w.agent(owner.unwrap_or_default()).await?;
            self.out.step(
                "stake",
                "skip",
                &format!(
                    "the owner joined with {} USDG; only the operator is bound now",
                    fmt_units6(a.stake)
                ),
            );
            a.stake
        } else {
            let min = pre.consts.min_stake;
            let lock = pre.consts.lock.max(1);
            let s = match (&self.args.stake, self.st.stake()) {
                (Some(s), _) => parse_units6(s)?,
                (None, Some(s)) => s,
                (None, None) => parse_units6(&self.ask.text(
                    "stake",
                    "Stake (USDG)?",
                    &format!(
                        "Seats are drawn by stake. An owner holds at most free stake / {} USDG seats in one draw. Minimum {} USDG.",
                        fmt_units6(lock),
                        fmt_units6(min)
                    ),
                    &fmt_units6(DEFAULT_STAKE.max(min)),
                )?)?,
            };
            ensure!(
                s >= min,
                "stake {} USDG is below the registry MIN_STAKE {} USDG",
                fmt_units6(s),
                fmt_units6(min)
            );
            self.st.stake = Some(s.to_string());
            self.st.agent_id = self.args.agent_id.max(self.st.agent_id);
            self.save()?;
            self.out.step(
                "stake",
                "ok",
                &format!(
                    "{} USDG: room for {} seats in one draw (each seat locks {} USDG)",
                    fmt_units6(s),
                    s / lock,
                    fmt_units6(lock)
                ),
            );
            s
        };
        let mode = if joined {
            Mode::Approve
        } else {
            self.mode(pre, sign)?
        };
        self.st.mode = Some(mode);
        self.save()?;
        // S8 funding. With --wait (or a terminal), wait for the funds and go on.
        let (f, op_eth, permit2_allowance) = loop {
            let (owner_usdg, owner_eth) = match owner {
                Some(o) => (self.w.token_balance(o).await?, self.w.eth_balance(o).await?),
                None => (0, U256::ZERO),
            };
            let permit2_allowance = match owner {
                Some(o) if mode == Mode::Permit2 => self.w.allowance(o, self.net.permit2).await?,
                _ => 0,
            };
            let op_eth = self.w.eth_balance(op).await?;
            let f = funding(FundIn {
                mode,
                caps: pre.caps,
                stake,
                joined,
                owner,
                owner_usdg,
                owner_eth,
                operator: op,
                op_eth,
                permit2_allowance,
            });
            if f.needs.is_empty() {
                break (f, op_eth, permit2_allowance);
            }
            if let Some(e) = self.need_funds(&f.needs).await? {
                return Ok(Err(e));
            }
        };
        self.out.step(
            "funding",
            "ok",
            &format!(
                "operator {} ETH{}{}",
                alloy::primitives::utils::format_ether(op_eth),
                if f.mint > 0 {
                    format!("; the plan mints {} test USDG first", fmt_units6(f.mint))
                } else {
                    String::new()
                },
                if f.operator_gas.is_zero() {
                    String::new()
                } else {
                    "; the plan sends 0.005 ETH to the operator".into()
                }
            ),
        );
        // The plan (kept on a re-run while it is valid).
        let t = self.w.chain_time().await?;
        let plan_rec = match &self.st.plan {
            Some(p) if p.mode == mode && p.deadline > t + 300 => p.clone(),
            _ => PlanRec {
                mode,
                deadline: t + SIGN_SECS,
                salt: crate::owner::random_b256(),
                nonce: U256::from_be_bytes(crate::owner::random_b256().0),
                block: self.w.block().await?,
            },
        };
        self.st.plan = Some(plan_rec.clone());
        self.save()?;
        let (tn, tv) = pre
            .domain
            .clone()
            .unwrap_or_else(|| (hashes::USDG_NAME.into(), hashes::USDG_VERSION.into()));
        let names = self.names(op);
        let agent_id = U256::from(self.st.agent_id);
        let link = JoinLink {
            chain_id: self.net.chain_id,
            op,
            amount: stake,
            agent_id,
            mode,
            owner,
        };
        let url = link.url(&self.args.app_url);
        let plan = match owner {
            Some(o) => Some(handoff::join_plan(
                &names,
                &JoinParams {
                    owner: o,
                    amount: stake,
                    agent_id,
                    mode,
                    mint: f.mint,
                    permit2_allowance,
                    operator_gas: f.operator_gas,
                    joined,
                    deadline: plan_rec.deadline,
                    salt: plan_rec.salt,
                    nonce: plan_rec.nonce,
                    token_name: tn.clone(),
                    token_version: tv.clone(),
                },
            )?),
            None => None,
        };
        // S9 confirm
        if let Some(p) = &plan {
            self.show_plan(p);
        } else {
            self.out.say(&format!(
                "The owner connects in the wallet. The page then shows each call. Mode {}: {}",
                mode.as_str(),
                match mode {
                    Mode::Auth => "one signature, no owner transaction (a test mint first if the owner is short).",
                    Mode::Permit2 => "an exact approve to Permit2 if needed, then one signature.",
                    _ => "approve (exact amount), join, setOperator; then this CLI accepts.",
                }
            ));
        }
        if self.ask.interactive() {
            let ok = self
                .ask
                .money("Send these to the owner's wallet? (you approve each one in the wallet)")?;
            if !ok {
                self.out
                    .step("confirm", "stop", "cancelled; nothing was sent");
                return Ok(Err(Exit::Cancelled));
            }
            self.out
                .step("confirm", "ok", "the owner signs in its wallet");
        } else {
            self.out.step(
                "confirm",
                "skip",
                "--no-input: the human checks each call in the wallet against the list",
            );
        }
        // S10 owner hand-off
        self.handoff(op, pre, sign, mode, &url, plan.as_ref(), &f)
            .await
    }

    fn show_plan(&self, p: &OwnerPlan) {
        if self.out.json {
            return;
        }
        println!("The owner does this, in its own wallet:");
        for (i, c) in p.calls.iter().enumerate() {
            println!("  {}. {} [{} on {}]", i + 1, c.words, c.function, c.to);
        }
        if let Some(s) = &p.sign {
            println!("  {}. {}", p.calls.len() + 1, s.words);
        }
        println!("Then: {}", p.then);
    }

    /// Reports what is short. Some(Exit::Funds) to stop; None when the funds
    /// arrived while it waited (--wait or a terminal), and the caller goes on.
    async fn need_funds(&mut self, needs: &[Need]) -> Result<Option<Exit>> {
        self.out
            .emit(json!({ "event": "need", "need": "funds", "needs": needs,
            "faucet": FAUCET }));
        if !self.out.json {
            for n in needs {
                println!(
                    "Short: {} {} has {} {}, needs {}.",
                    n.who, n.address, n.have, n.what, n.want
                );
            }
            println!("Testnet ETH: {FAUCET}");
        }
        if !(self.args.wait || self.ask.interactive()) {
            self.out
                .step("funding", "wait", "waiting for funds (exit 11)");
            return Ok(Some(Exit::Funds));
        }
        self.out.step("funding", "wait", "waiting for funds");
        let until = now() + self.args.wait_secs;
        while now() < until {
            tokio::time::sleep(self.w.poll()).await;
            let mut ok = true;
            for n in needs {
                let have = if n.what == "ETH" {
                    self.w.eth_balance(n.address).await?
                } else {
                    U256::from(self.w.token_balance(n.address).await?)
                };
                let want: U256 = if n.what == "ETH" {
                    alloy::primitives::utils::parse_ether(&n.want).unwrap_or_default()
                } else {
                    U256::from(parse_units6(&n.want).unwrap_or_default())
                };
                ok &= have >= want;
            }
            if ok {
                self.out.step("funding", "ok", "funds arrived; going on");
                return Ok(None);
            }
        }
        Ok(Some(Exit::Funds))
    }

    #[allow(clippy::too_many_arguments)]
    async fn handoff(
        &mut self,
        op: Address,
        pre: &Pre,
        sign: OwnerSign,
        mode: Mode,
        url: &str,
        plan: Option<&OwnerPlan>,
        f: &Funding,
    ) -> Result<std::result::Result<Bind, Exit>> {
        let expires = self.st.plan.as_ref().map(|p| p.deadline).unwrap_or(0);
        let calls = plan.map(|p| p.calls.clone()).unwrap_or_default();
        match sign {
            OwnerSign::Cast => {
                let acct = self.st.cast_account.clone().unwrap_or_default();
                let cmds = handoff::cast_commands(&self.args.rpc_url, &acct, &calls);
                println!(
                    "Run these with the owner account (cast asks for its password, not this wizard):"
                );
                for c in &cmds {
                    println!("  {c}");
                }
                self.out.step(
                    "owner hand-off",
                    "wait",
                    "waiting for the owner's transactions on chain",
                );
            }
            OwnerSign::Link => {
                self.out.emit(json!({ "event": "need", "need": "owner_action", "url": url,
                    "mode": mode.as_str(), "calls": calls, "sign": plan.and_then(|p| p.sign.as_ref()).map(|s| &s.words),
                    "typedData": plan.and_then(|p| p.sign.as_ref()).map(|s| &s.typed_data),
                    "salt": self.st.plan.as_ref().map(|p| p.salt.to_string()),
                    "nonce": self.st.plan.as_ref().map(|p| p.nonce.to_string()),
                    "expires": expires, "then": plan.map(|p| p.then.clone()),
                    "relay": "after a signature: seer-agent setup --auth '<blob the page shows>'" }));
                if !self.out.json {
                    println!("Open this link with the owner wallet:\n  {url}");
                    if let Ok(q) = handoff::qr(url) {
                        println!("{q}");
                    }
                }
                if !self.args.wait && !self.ask.interactive() {
                    self.out
                        .step("owner hand-off", "wait", "waiting for the owner (exit 10)");
                    return Ok(Err(Exit::Owner));
                }
                if self.ask.interactive() && mode != Mode::Approve {
                    let b = self.ask.text(
                        "auth",
                        "Paste the signed blob the page shows (Enter: wait for the chain)",
                        "The operator relays the owner's signature and pays the gas.",
                        "",
                    )?;
                    if !b.is_empty() {
                        let sj = handoff::parse_signed(&b)?;
                        if let Some(e) = self.relay(op, pre, sj).await? {
                            return Ok(Err(e));
                        }
                        return Ok(Ok(self.bind_now(op).await?));
                    }
                }
            }
            OwnerSign::Page => {
                if !self.ask.interactive() && !self.args.wait {
                    // The page lives only while this process runs: give the link.
                    self.out
                        .emit(json!({ "event": "need", "need": "owner_action", "url": url,
                        "mode": mode.as_str(), "calls": calls, "expires": expires,
                        "note": "a local page needs --wait; this is the app link" }));
                    return Ok(Err(Exit::Owner));
                }
                return self.page(op, pre, mode, f).await;
            }
        }
        self.wait_bind(op).await
    }

    /// Polls the chain until the owner joined and named this operator.
    async fn wait_bind(&mut self, op: Address) -> Result<std::result::Result<Bind, Exit>> {
        let until = now() + self.args.wait_secs;
        let mut refused = vec![];
        loop {
            let mut b = self.bind_now(op).await?;
            if b == Bind::Unknown {
                match self.confirm_candidate(op, &mut refused).await? {
                    Err(e) => return Ok(Err(e)),
                    Ok(Some(o)) => {
                        self.st.owner = Some(o);
                        self.save()?;
                        b = self.bind_now(op).await?;
                    }
                    Ok(None) => {}
                }
            }
            if matches!(b, Bind::Done(_) | Bind::Pending(_)) {
                if let Bind::Done(o) | Bind::Pending(o) = b {
                    self.st.owner = Some(o);
                    self.save()?;
                }
                self.out.step("owner hand-off", "ok", "seen on chain");
                return Ok(Ok(b));
            }
            if now() >= until {
                self.out.step(
                    "owner hand-off",
                    "wait",
                    "not on chain yet; run setup again (or with --wait)",
                );
                return Ok(Err(Exit::Owner));
            }
            tokio::time::sleep(self.w.poll()).await;
        }
    }

    async fn page(
        &mut self,
        op: Address,
        pre: &Pre,
        mode: Mode,
        f: &Funding,
    ) -> Result<std::result::Result<Bind, Exit>> {
        let info = json!({ "title": "Seer agent: owner step", "chainId": self.net.chain_id,
            "chainName": "Robinhood Chain testnet", "mode": mode.as_str(),
            "owner": self.st.owner.map(|o| o.to_string()) });
        let planfn = self.plan_fn(op, pre, mode, f)?;
        let mut served = handoff::serve(info, planfn).await?;
        self.out.emit(json!({ "event": "page", "url": served.url }));
        if !self.out.json {
            println!(
                "Open this page in the browser that has the owner wallet:\n  {}",
                served.url
            );
        }
        let _ = open_browser(&served.url);
        let until = now() + self.args.wait_secs;
        let mut refused = vec![];
        loop {
            tokio::select! {
                r = served.results.recv() => {
                    let Some(v) = r else { continue };
                    // The wallet the human connected on this local page (it has a
                    // random token): the owner to accept for.
                    if self.st.owner.is_none()
                        && let Some(o) = v["owner"].as_str().and_then(|s| s.parse::<Address>().ok())
                        && o != op
                    {
                        self.st.owner = Some(o);
                        self.save()?;
                    }
                    if v["kind"] == "signed" {
                        let sj = handoff::parse_signed(&v["blob"].to_string())?;
                        if let Some(e) = self.relay(op, pre, sj).await? {
                            return Ok(Err(e));
                        }
                    }
                }
                _ = tokio::time::sleep(self.w.poll()) => {}
            }
            let mut b = self.bind_now(op).await?;
            if b == Bind::Unknown {
                match self.confirm_candidate(op, &mut refused).await? {
                    Err(e) => return Ok(Err(e)),
                    Ok(Some(o)) => {
                        self.st.owner = Some(o);
                        self.save()?;
                        b = self.bind_now(op).await?;
                    }
                    Ok(None) => {}
                }
            }
            if let Bind::Done(o) | Bind::Pending(o) = b {
                self.st.owner = Some(o);
                self.save()?;
                self.out.step("owner hand-off", "ok", "seen on chain");
                return Ok(Ok(b));
            }
            if now() >= until {
                self.out.step(
                    "owner hand-off",
                    "wait",
                    "not on chain yet; run setup again",
                );
                return Ok(Err(Exit::Owner));
            }
        }
    }

    fn plan_fn(&self, op: Address, pre: &Pre, mode: Mode, f: &Funding) -> Result<handoff::PlanFn> {
        let rec = self.st.plan.clone().context("no plan")?;
        let (tn, tv) = pre
            .domain
            .clone()
            .unwrap_or_else(|| (hashes::USDG_NAME.into(), hashes::USDG_VERSION.into()));
        let ctx = PlanCtx {
            names: self.names(op),
            stake: self.st.stake().unwrap_or(DEFAULT_STAKE),
            agent_id: U256::from(self.st.agent_id),
            mode,
            mint_ok: pre.caps.mint,
            operator_gas: f.operator_gas,
            rec,
            token_name: tn,
            token_version: tv,
            expect: self.st.owner,
            rpc: self.args.rpc_url.clone(),
        };
        Ok(std::sync::Arc::new(move |owner: Address| {
            let ctx = ctx.clone();
            Box::pin(async move { ctx.plan_for(owner).await })
        }))
    }

    /// Relays a signed join with the operator key, after local checks.
    async fn relay(&mut self, op: Address, pre: &Pre, sj: SignedJoin) -> Result<Option<Exit>> {
        ensure!(
            sj.operator == op,
            "the blob names operator {}, not this key {op}",
            sj.operator
        );
        if let Some(o) = self.st.owner {
            ensure!(
                sj.owner == o,
                "the blob is from {}, not the owner {o}",
                sj.owner
            );
        }
        if let Some(s) = self.st.stake() {
            ensure!(
                sj.amount == s,
                "the blob stakes {} USDG, not the chosen {}",
                fmt_units6(sj.amount),
                fmt_units6(s)
            );
        }
        ensure!(
            sj.amount >= pre.consts.min_stake,
            "the blob stakes less than MIN_STAKE"
        );
        if matches!(sj.kind, handoff::Signed::Auth { .. }) {
            let (n, v) = pre
                .domain
                .clone()
                .context("the token's EIP-712 domain is unknown: use permit2 or approve")?;
            sj.check_auth(&self.names(op), &n, &v, now())?;
        }
        let op_eth = self.w.eth_balance(op).await?;
        if op_eth < U256::from(OP_GAS_MIN) {
            let need = Need {
                who: "operator".into(),
                address: op,
                what: "ETH".into(),
                have: alloy::primitives::utils::format_ether(op_eth),
                want: alloy::primitives::utils::format_ether(U256::from(OP_GAS_MIN)),
            };
            if let Some(e) = self.need_funds(&[need]).await? {
                return Ok(Some(e));
            }
        }
        let tx = self.w.send(&OpTx::Relay(Box::new(sj.clone()))).await?;
        self.st.owner = Some(sj.owner);
        self.st.txs.push(("join relay".into(), tx));
        self.save()?;
        self.out.step(
            "owner hand-off",
            "ok",
            &format!("relayed the owner's signature in {tx}"),
        );
        Ok(None)
    }

    async fn accept_step(&mut self, op: Address, owner: Address) -> Result<Option<Exit>> {
        let op_eth = self.w.eth_balance(op).await?;
        if op_eth < U256::from(OP_GAS_MIN) {
            let need = Need {
                who: "operator".into(),
                address: op,
                what: "ETH".into(),
                have: alloy::primitives::utils::format_ether(op_eth),
                want: alloy::primitives::utils::format_ether(U256::from(OP_GAS_MIN)),
            };
            if let Some(e) = self.need_funds(&[need]).await? {
                return Ok(Some(e));
            }
        }
        let tx = self.w.send(&OpTx::Accept(owner)).await?;
        self.st.txs.push(("acceptOperator".into(), tx));
        self.save()?;
        self.out
            .step("accept operator", "ok", &format!("acceptOperator in {tx}"));
        Ok(None)
    }

    fn write_owner(&mut self, owner: Address) -> Result<()> {
        let mut cfg = Config::load(&self.home)?;
        if cfg.owner != Some(owner) {
            cfg.owner = Some(owner);
            write_atomic(
                &self.home.join("config.toml"),
                toml::to_string_pretty(&cfg)?.as_bytes(),
                false,
            )?;
        }
        self.st.owner = Some(owner);
        self.save()
    }

    fn register_step(&mut self, op: Address) -> Result<()> {
        if self.st.register.is_some() && self.args.register_uri.is_none() {
            self.out.step("ERC-8004", "skip", "chosen before");
            return Ok(());
        }
        let Some(identity) = self.net.identity else {
            self.out.step(
                "ERC-8004",
                "skip",
                "the manifest names no identity registry",
            );
            return Ok(());
        };
        let uri = match &self.args.register_uri {
            Some(u) => Some(u.clone()),
            None => {
                let y = self.ask.yes(
                    "register-uri",
                    "Make an ERC-8004 identity for this agent now?",
                    "Optional. It lists the agent in the ERC-8004 registry. You can do it later.",
                    false,
                )?;
                if y {
                    Some(self.ask.text(
                        "register-uri",
                        "URL of your uploaded registration.json?",
                        "Upload <home>/registration.json (IPFS or a web page) first.",
                        "",
                    )?)
                } else {
                    None
                }
            }
        };
        let Some(uri) = uri.filter(|u| !u.is_empty()) else {
            self.st.register = Some("skip".into());
            self.save()?;
            self.out.step("ERC-8004", "skip", "not now");
            return Ok(());
        };
        let names = self.names(op);
        let c = handoff::decode(
            &names,
            identity,
            U256::ZERO,
            &crate::abi::IIdentityRegistry::registerCall {
                agentURI: uri.clone(),
            }
            .abi_encode(),
        )?;
        self.out.emit(
            json!({ "event": "owner_optional", "what": "erc8004", "calls": [c],
            "then": "registry.setAgentId(<new agent id>) from the owner" }),
        );
        if !self.out.json {
            println!("Owner, optional: {} [register on {identity}]", c.words);
            println!("  data: {}", c.data);
            if let Some(a) = &self.st.cast_account {
                for l in handoff::cast_commands(&self.args.rpc_url, a, &[c]) {
                    println!("  {l}");
                }
            }
            println!("Then send registry.setAgentId(<the new agent id>) from the owner.");
        }
        self.st.register = Some(uri);
        self.save()?;
        self.out
            .step("ERC-8004", "ok", "printed the owner's register call");
        Ok(())
    }

    fn service_step(&mut self) -> Result<()> {
        if let Some(s) = &self.st.service
            && self.args.service.is_none()
        {
            self.out.step("service", "skip", s);
            return Ok(());
        }
        let want = match self.args.service {
            Some(y) => y == YesNo::Yes,
            None => self.ask.yes(
                "service",
                "Install a background service that runs the agent?",
                "An agent that is down misses reveals, and a missed reveal costs a strike.",
                self.ask.interactive(),
            )?,
        };
        if !want {
            self.st.service = Some("skip".into());
            self.save()?;
            self.out.step(
                "service",
                "skip",
                "not installed; run `seer-agent run` yourself",
            );
            return Ok(());
        }
        let Some(pw) = self.password_path() else {
            self.out.step(
                "service",
                "skip",
                "a service needs a password file (--password-file); not installed",
            );
            return Ok(());
        };
        let bin = std::env::current_exe()?;
        let name = self.st.name.clone().unwrap_or_else(|| "seer-agent".into());
        let safe: String = name
            .chars()
            .map(|c| {
                if c.is_ascii_alphanumeric() || c == '-' {
                    c
                } else {
                    '-'
                }
            })
            .collect();
        let homedir = PathBuf::from(std::env::var("HOME").context("HOME")?);
        let (path, text, start): (PathBuf, String, Vec<Vec<String>>) = if cfg!(target_os = "macos")
        {
            let label = format!("zone.seer.{safe}");
            let p = homedir.join(format!("Library/LaunchAgents/{label}.plist"));
            let log = self.home.join("agent.log");
            let uid = std::process::Command::new("id")
                .arg("-u")
                .output()
                .ok()
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
                .unwrap_or_default();
            (
                p.clone(),
                launchd_plist(&label, &bin, &self.home, &pw, &log),
                vec![vec![
                    "launchctl".into(),
                    "bootstrap".into(),
                    format!("gui/{uid}"),
                    p.display().to_string(),
                ]],
            )
        } else {
            let unit = format!("seer-agent-{safe}.service");
            let p = homedir.join(".config/systemd/user").join(&unit);
            (
                p,
                systemd_unit(&name, &bin, &self.home, &pw),
                vec![
                    vec!["systemctl".into(), "--user".into(), "daemon-reload".into()],
                    vec![
                        "systemctl".into(),
                        "--user".into(),
                        "enable".into(),
                        "--now".into(),
                        unit,
                    ],
                ],
            )
        };
        if service_installed(self.st.service.as_deref(), &path) {
            self.out.step(
                "service",
                "skip",
                &format!("installed before: {}", path.display()),
            );
            return Ok(());
        }
        ensure!(
            !path.exists(),
            "{} exists; remove it first or skip the service",
            path.display()
        );
        write_atomic(&path, text.as_bytes(), false)?;
        let mut started = true;
        for c in &start {
            let ok = std::process::Command::new(&c[0])
                .args(&c[1..])
                .status()
                .map(|s| s.success())
                .unwrap_or(false);
            started &= ok;
        }
        self.st.service = Some(path.display().to_string());
        self.save()?;
        self.out.step(
            "service",
            if started { "ok" } else { "warn" },
            &format!(
                "{}{}",
                path.display(),
                if started {
                    " (started)"
                } else {
                    " (written; start it by hand)"
                }
            ),
        );
        Ok(())
    }
}

fn open_browser(url: &str) -> Result<()> {
    let prog = if cfg!(target_os = "macos") {
        "open"
    } else {
        "xdg-open"
    };
    std::process::Command::new(prog)
        .arg(url)
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()?;
    Ok(())
}

/// What the local page's plan endpoint needs (it runs in the server task).
#[derive(Clone)]
struct PlanCtx {
    names: Names,
    stake: u128,
    agent_id: U256,
    mode: Mode,
    mint_ok: bool,
    operator_gas: U256,
    rec: PlanRec,
    token_name: String,
    token_version: String,
    expect: Option<Address>,
    rpc: String,
}

impl PlanCtx {
    async fn plan_for(&self, owner: Address) -> Result<Value> {
        if let Some(e) = self.expect {
            ensure!(owner == e, "connect the owner {e}, not {owner}");
        }
        ensure!(
            owner != self.names.operator,
            "the owner cannot be the operator key"
        );
        let p = alloy::providers::ProviderBuilder::new()
            .connect_http(self.rpc.parse::<url::Url>().context("rpc url")?);
        let reg = SeerAgentRegistry::new(self.names.registry, &p);
        let a = reg.agents(owner).call().await?;
        ensure!(a.exitAt == 0, "this owner asked to exit");
        let joined = a.joinedAt != 0;
        let tok = IERC20::new(self.names.token, &p);
        let bal = tok.balanceOf(owner).call().await?.to::<u128>();
        let short = if joined {
            0
        } else {
            self.stake.saturating_sub(bal)
        };
        ensure!(
            short == 0 || self.mint_ok,
            "the owner has {} USDG, needs {}",
            fmt_units6(bal),
            fmt_units6(self.stake)
        );
        let allow = if self.mode == Mode::Permit2 {
            tok.allowance(owner, self.names.permit2)
                .call()
                .await?
                .to::<u128>()
        } else {
            0
        };
        let plan = handoff::join_plan(
            &self.names,
            &JoinParams {
                owner,
                amount: self.stake,
                agent_id: self.agent_id,
                mode: self.mode,
                mint: short,
                permit2_allowance: allow,
                operator_gas: self.operator_gas,
                joined,
                deadline: self.rec.deadline,
                salt: self.rec.salt,
                nonce: self.rec.nonce,
                token_name: self.token_name.clone(),
                token_version: self.token_version.clone(),
            },
        )?;
        let mut v = handoff::plan_json(&plan, self.names.chain_id);
        v["blobBase"] = json!({ "owner": owner.to_string(), "amount": self.stake.to_string(),
            "agentId": self.agent_id.to_string(), "operator": self.names.operator.to_string() });
        Ok(v)
    }
}

// ------------------------------------------------------------------ RPC world

/// The real world: JSON-RPC reads, and sends with the operator key.
pub struct RpcWorld {
    pub chain: crate::chain::Chain,
    pub net: Net,
    pub home: PathBuf,
    pub password_file: Option<PathBuf>,
    pub interactive: bool,
    /// drand relays for the preflight check (default: the config defaults).
    pub drand_urls: Vec<String>,
    signer: Option<crate::chain::Chain>,
}

impl RpcWorld {
    pub async fn new(
        rpc_url: &str,
        net: Net,
        home: PathBuf,
        password_file: Option<PathBuf>,
        interactive: bool,
    ) -> Result<Self> {
        let mut cfg = Config::starter();
        cfg.rpc_url = rpc_url.to_string();
        cfg.chain_id = net.chain_id;
        cfg.registry = net.registry;
        cfg.votes = net.votes;
        cfg.adjudicator = net.adjudicator;
        cfg.token = net.token;
        let chain = crate::chain::Chain::connect(&cfg, None).await?;
        Ok(Self {
            chain,
            net,
            home,
            password_file,
            interactive,
            drand_urls: crate::config::DrandConfig::default().urls,
            signer: None,
        })
    }

    async fn signer(&mut self) -> Result<&crate::chain::Chain> {
        if self.signer.is_none() {
            let cfg = Config::load(&self.home)?;
            let st = State::load(&self.home)?;
            let pwf = self.password_file.clone().or(st.password_file).or_else(|| {
                let p = self.home.join("operator.pw");
                p.exists().then_some(p)
            });
            let pw = match pwf {
                Some(f) => keystore::password(Some(&f), false)?,
                None if self.interactive => keystore::password(None, false)?,
                None => bail!("--no-input: give --password-file to sign with the operator key"),
            };
            let s = keystore::open(&cfg.keystore_path(&self.home), &pw)?;
            let mut c = crate::chain::Chain::connect(&cfg, Some(s)).await?;
            c.check_chain_id().await?;
            c.bind_net().await?;
            self.signer = Some(c);
        }
        self.signer.as_ref().context("signer")
    }
}

impl World for RpcWorld {
    async fn chain_id(&self) -> Result<u64> {
        use alloy::providers::Provider;
        Ok(self.chain.provider.get_chain_id().await?)
    }
    async fn code(&self, a: Address) -> Result<Bytes> {
        use alloy::providers::Provider;
        Ok(self.chain.provider.get_code_at(a).await?)
    }
    async fn net(&self) -> Result<(Address, Address)> {
        let v = self.chain.votes();
        Ok((v.panel().call().await?, v.payouts().call().await?))
    }
    async fn consts(&self) -> Result<Consts> {
        let r = self.chain.registry();
        Ok(Consts {
            min_stake: r.MIN_STAKE().call().await?.to::<u128>(),
            lock: r.LOCK().call().await?.to::<u128>(),
            seniority: r.SENIORITY().call().await?,
        })
    }
    async fn agent(&self, owner: Address) -> Result<AgentView> {
        let a = self.chain.registry().agents(owner).call().await?;
        Ok(AgentView {
            stake: a.stake.to::<u128>(),
            joined_at: a.joinedAt,
            exit_at: a.exitAt,
            op: a.op,
            pending_op: a.pendingOp,
        })
    }
    async fn owner_of_op(&self, op: Address) -> Result<Address> {
        Ok(self.chain.registry().ownerOfOp(op).call().await?)
    }
    async fn links(&self) -> Result<Links> {
        let r = self.chain.registry();
        let v = self.chain.votes();
        let adj = crate::abi::SeerNetAdjudicator::new(self.net.adjudicator, &self.chain.provider);
        Ok(Links {
            reg_token: r.token().call().await?,
            reg_permit2: r.PERMIT2().call().await?,
            reg_identity: r.IDENTITY().call().await?,
            votes_registry: v.registry().call().await?,
            votes_adjudicator: v.adjudicator().call().await?,
            adj_votes: adj.votes().call().await?,
        })
    }
    async fn proposed_owners(&self, op: Address, from: u64) -> Result<Vec<Address>> {
        use alloy::providers::Provider;
        use alloy::sol_types::SolEvent;
        let to = self.chain.provider.get_block_number().await?;
        let mut all: Vec<Address> = vec![];
        let mut a = from;
        while a <= to {
            let b = (a + 9_999).min(to);
            let f = alloy::rpc::types::Filter::new()
                .address(self.net.registry)
                .event_signature(SeerAgentRegistry::OperatorProposed::SIGNATURE_HASH)
                .topic2(op.into_word())
                .from_block(a)
                .to_block(b);
            for l in self.chain.provider.get_logs(&f).await? {
                if let Some(t) = l.topics().get(1) {
                    let o = Address::from_word(*t);
                    if !all.contains(&o) {
                        all.push(o);
                    }
                }
            }
            a = b + 1;
        }
        Ok(all)
    }
    async fn token_balance(&self, a: Address) -> Result<u128> {
        Ok(IERC20::new(self.net.token, &self.chain.provider)
            .balanceOf(a)
            .call()
            .await?
            .to::<u128>())
    }
    async fn eth_balance(&self, a: Address) -> Result<U256> {
        use alloy::providers::Provider;
        Ok(self.chain.provider.get_balance(a).await?)
    }
    async fn allowance(&self, owner: Address, spender: Address) -> Result<u128> {
        Ok(IERC20::new(self.net.token, &self.chain.provider)
            .allowance(owner, spender)
            .call()
            .await?
            .to::<u128>())
    }
    async fn chain_time(&self) -> Result<u64> {
        self.chain.chain_time().await
    }
    async fn block(&self) -> Result<u64> {
        use alloy::providers::Provider;
        Ok(self.chain.provider.get_block_number().await?)
    }
    async fn token_separator(&self) -> Result<B256> {
        Ok(IERC20::new(self.net.token, &self.chain.provider)
            .DOMAIN_SEPARATOR()
            .call()
            .await?)
    }
    async fn eth_call(&self, to: Address, data: Bytes) -> Result<Bytes> {
        use alloy::providers::Provider;
        let tx = alloy::rpc::types::TransactionRequest::default()
            .to(to)
            .input(data.into());
        Ok(self.chain.provider.call(tx).await?)
    }
    async fn drand(&self) -> Result<String> {
        let c = crate::config::DrandConfig::default();
        crate::drand::BeaconSource::http(&self.drand_urls, c.timeout_secs)
            .check_info()
            .await
    }
    fn which(&self, program: &str) -> bool {
        on_path(program)
    }
    async fn test_runner(&self, c: &RunnerConfig) -> Result<String> {
        let r = crate::runner::Runner::from_config(c)?;
        let reply = r
            .ask("This is a connection test. Reply with the single word: ready")
            .await?;
        Ok(reply.text.trim().to_string())
    }
    async fn send(&mut self, s: &OpTx) -> Result<B256> {
        let policy = Policy::load(&self.home)?;
        let reg = self.net.registry;
        let c = self.signer().await?;
        let mut u = Default::default();
        match s {
            OpTx::Accept(owner) => {
                c.send(
                    &policy,
                    &mut u,
                    reg,
                    SeerAgentRegistry::acceptOperatorCall { owner: *owner },
                )
                .await
            }
            OpTx::Relay(sj) => {
                let d = sj.relay_data();
                match &sj.kind {
                    handoff::Signed::Auth { .. } => {
                        let call = SeerAgentRegistry::joinWithAuthorizationCall::abi_decode(&d)?;
                        c.send(&policy, &mut u, reg, call).await
                    }
                    handoff::Signed::Permit2 { .. } => {
                        let call = SeerAgentRegistry::joinWithPermit2Call::abi_decode(&d)?;
                        c.send(&policy, &mut u, reg, call).await
                    }
                }
            }
        }
    }
}

// ------------------------------------------------------------------ tests

#[cfg(test)]
mod tests {
    use super::*;
    use crate::handoff::Signed;
    use alloy::signers::{SignerSync, local::PrivateKeySigner};
    use std::cell::RefCell;
    use std::collections::{HashMap, VecDeque};

    /// A chain in memory.
    #[derive(Default)]
    struct Mock {
        net_ok: bool,
        agents: HashMap<Address, AgentView>,
        owner_of: HashMap<Address, Address>,
        usdg: HashMap<Address, u128>,
        eth: HashMap<Address, U256>,
        token_code: Vec<u8>,
        sep: B256,
        sent: RefCell<Vec<OpTx>>,
        /// Applied on send: the relay binds at once; accept binds.
        auto: bool,
        /// The token answers authorizationState (EIP-3009 behind a proxy).
        eip3009_call: bool,
        /// Override of the contract links (default: as the manifest says).
        links: Option<Links>,
        /// The owner's allowance to Permit2.
        p2_allow: u128,
        /// ETH that arrives at an address after this many balance reads.
        eth_later: RefCell<Option<(Address, u32, U256)>>,
    }

    fn net() -> Net {
        crate::manifest::parse(crate::manifest::EMBEDDED).unwrap()
    }

    impl World for Mock {
        async fn chain_id(&self) -> Result<u64> {
            Ok(CHAIN_ID)
        }
        async fn code(&self, a: Address) -> Result<Bytes> {
            if a == net().token {
                return Ok(Bytes::from(self.token_code.clone()));
            }
            Ok(Bytes::from_static(&[0x60, 0x80]))
        }
        async fn net(&self) -> Result<(Address, Address)> {
            if self.net_ok {
                Ok((Address::repeat_byte(0xa1), Address::repeat_byte(0xa2)))
            } else {
                bail!("execution reverted")
            }
        }
        async fn consts(&self) -> Result<Consts> {
            Ok(Consts {
                min_stake: 100_000_000,
                lock: 20_000_000,
                seniority: 86_400,
            })
        }
        async fn agent(&self, owner: Address) -> Result<AgentView> {
            Ok(self.agents.get(&owner).copied().unwrap_or_default())
        }
        async fn owner_of_op(&self, op: Address) -> Result<Address> {
            Ok(self.owner_of.get(&op).copied().unwrap_or_default())
        }
        async fn proposed_owners(&self, op: Address, _from: u64) -> Result<Vec<Address>> {
            let mut v: Vec<Address> = self
                .agents
                .iter()
                .filter(|(_, a)| a.pending_op == op)
                .map(|(o, _)| *o)
                .collect();
            v.sort();
            Ok(v)
        }
        async fn links(&self) -> Result<Links> {
            let n = net();
            Ok(self.links.unwrap_or(Links {
                reg_token: n.token,
                reg_permit2: n.permit2,
                reg_identity: n.identity.unwrap_or_default(),
                votes_registry: n.registry,
                votes_adjudicator: n.adjudicator,
                adj_votes: n.votes,
            }))
        }
        async fn eth_call(&self, to: Address, data: Bytes) -> Result<Bytes> {
            if to == net().token && data == eip3009_probe() && self.eip3009_call {
                return Ok(Bytes::from(vec![0u8; 32]));
            }
            bail!("execution reverted: FacetNotFound")
        }
        async fn token_balance(&self, a: Address) -> Result<u128> {
            Ok(self.usdg.get(&a).copied().unwrap_or_default())
        }
        async fn eth_balance(&self, a: Address) -> Result<U256> {
            if let Some((who, n, v)) = self.eth_later.borrow_mut().as_mut()
                && *who == a
            {
                if *n == 0 {
                    return Ok(*v);
                }
                *n -= 1;
            }
            Ok(self.eth.get(&a).copied().unwrap_or_default())
        }
        async fn allowance(&self, _o: Address, _s: Address) -> Result<u128> {
            Ok(self.p2_allow)
        }
        async fn chain_time(&self) -> Result<u64> {
            Ok(now())
        }
        async fn block(&self) -> Result<u64> {
            Ok(100)
        }
        async fn token_separator(&self) -> Result<B256> {
            Ok(self.sep)
        }
        async fn drand(&self) -> Result<String> {
            Ok("https://api.drand.sh".into())
        }
        fn which(&self, p: &str) -> bool {
            p == "claude"
        }
        async fn test_runner(&self, _c: &RunnerConfig) -> Result<String> {
            Ok("ready".into())
        }
        async fn send(&mut self, s: &OpTx) -> Result<B256> {
            self.sent.borrow_mut().push(s.clone());
            if self.auto {
                match s {
                    OpTx::Relay(sj) => {
                        self.agents.insert(
                            sj.owner,
                            AgentView {
                                stake: sj.amount,
                                joined_at: now(),
                                exit_at: 0,
                                op: sj.operator,
                                pending_op: Address::ZERO,
                            },
                        );
                        self.owner_of.insert(sj.operator, sj.owner);
                    }
                    OpTx::Accept(o) => {
                        let a = self.agents.get_mut(o).unwrap();
                        let op = a.pending_op;
                        a.op = op;
                        a.pending_op = Address::ZERO;
                        self.owner_of.insert(op, *o);
                    }
                }
            }
            Ok(B256::repeat_byte(0xee))
        }
        fn poll(&self) -> Duration {
            Duration::from_millis(1)
        }
    }

    /// Scripted answers for an interactive run.
    struct Script(VecDeque<String>);
    impl Ask for Script {
        fn interactive(&self) -> bool {
            true
        }
        fn text(&mut self, k: &str, _: &str, _: &str, d: &str) -> Result<String> {
            let a = self
                .0
                .pop_front()
                .with_context(|| format!("no answer for {k}"))?;
            Ok(if a.is_empty() { d.into() } else { a })
        }
        fn yes(&mut self, k: &str, _: &str, _: &str, d: bool) -> Result<bool> {
            let a = self
                .0
                .pop_front()
                .with_context(|| format!("no answer for {k}"))?;
            Ok(if a.is_empty() { d } else { a == "y" })
        }
        fn pick(&mut self, k: &str, _: &str, _: &str, _: &[String], d: usize) -> Result<usize> {
            let a = self
                .0
                .pop_front()
                .with_context(|| format!("no answer for {k}"))?;
            Ok(if a.is_empty() { d } else { a.parse()? })
        }
        fn money(&mut self, _q: &str) -> Result<bool> {
            Ok(self.0.pop_front().as_deref() == Some("y"))
        }
        fn new_password(&mut self) -> Result<String> {
            Ok("pw".into())
        }
    }

    fn mock_token(auth: bool) -> (Vec<u8>, B256) {
        let mut code = vec![0x63];
        code.extend_from_slice(&crate::abi::IMintable::mintCall::SELECTOR);
        if auth {
            let s = alloy::primitives::keccak256(
                "receiveWithAuthorization(address,address,uint256,uint256,uint256,bytes32,uint8,bytes32,bytes32)",
            );
            code.push(0x63);
            code.extend_from_slice(&s[..4]);
        }
        let sep = hashes::token_domain("Mock USDG", "1", CHAIN_ID, net().token).separator();
        (code, sep)
    }

    fn wizard<'a, A: Ask>(
        w: Mock,
        ask: A,
        args: &'a SetupArgs,
        home: &Path,
    ) -> Wizard<'a, Mock, A> {
        Wizard {
            w,
            ask,
            out: Out {
                json: true,
                sink: Some(Default::default()),
            },
            args,
            home: home.to_path_buf(),
            net: net(),
            manifest_src: "test".into(),
            st: State::load(home).unwrap(),
            password_file: None,
        }
    }

    fn events(o: &Out) -> Vec<Value> {
        o.sink.as_ref().unwrap().lock().unwrap().clone()
    }

    fn base_args() -> SetupArgs {
        SetupArgs {
            runner: Some("claude".into()),
            test_prompt: Some(YesNo::No),
            service: Some(YesNo::No),
            ..Default::default()
        }
    }

    #[test]
    fn state_round_trip_0600() {
        let d = tempfile::tempdir().unwrap();
        let mut s = State::load(d.path()).unwrap();
        assert_eq!(s.version, 1);
        s.owner = Some(Address::repeat_byte(1));
        s.stake = Some("150000000".into());
        s.plan = Some(PlanRec {
            mode: Mode::Auth,
            deadline: 5,
            salt: B256::repeat_byte(2),
            nonce: U256::from(3),
            block: 4,
        });
        s.save(d.path()).unwrap();
        let t = State::load(d.path()).unwrap();
        assert_eq!(s, t);
        assert_eq!(t.stake(), Some(150_000_000));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let m = std::fs::metadata(d.path().join(STATE_FILE))
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(m, 0o600);
        }
        // No secret in the file.
        let raw = std::fs::read_to_string(d.path().join(STATE_FILE)).unwrap();
        assert!(!raw.to_lowercase().contains("password\":\""));
    }

    #[test]
    fn bind_rules() {
        let op = Address::repeat_byte(9);
        let o = Address::repeat_byte(1);
        assert_eq!(bind_state(op, None, o, None).unwrap(), Bind::Done(o));
        assert!(bind_state(op, Some(Address::repeat_byte(2)), o, None).is_err());
        assert_eq!(
            bind_state(op, None, Address::ZERO, None).unwrap(),
            Bind::Unknown
        );
        assert_eq!(
            bind_state(op, Some(o), Address::ZERO, Some(AgentView::default())).unwrap(),
            Bind::NotJoined(o)
        );
        let mut a = AgentView {
            stake: 1,
            joined_at: 5,
            ..Default::default()
        };
        assert_eq!(
            bind_state(op, Some(o), Address::ZERO, Some(a)).unwrap(),
            Bind::Joined(o)
        );
        a.pending_op = op;
        assert_eq!(
            bind_state(op, Some(o), Address::ZERO, Some(a)).unwrap(),
            Bind::Pending(o)
        );
        a.exit_at = 9;
        assert!(bind_state(op, Some(o), Address::ZERO, Some(a)).is_err());
    }

    #[test]
    fn caps_domain_funding() {
        let (code, sep) = mock_token(true);
        assert_eq!(
            token_caps(&code),
            Caps {
                mint: true,
                auth: true
            }
        );
        assert_eq!(token_caps(&[0x60, 0x80]), Caps::default());
        let n = net();
        assert_eq!(
            resolve_domain(sep, CHAIN_ID, n.token),
            Some(("Mock USDG".into(), "1".into()))
        );
        assert_eq!(resolve_domain(B256::ZERO, CHAIN_ID, n.token), None);
        let o = Address::repeat_byte(1);
        let op = Address::repeat_byte(2);
        let base = FundIn {
            mode: Mode::Auth,
            caps: Caps {
                mint: true,
                auth: true,
            },
            stake: 150_000_000,
            joined: false,
            owner: Some(o),
            owner_usdg: 50_000_000,
            owner_eth: U256::ZERO,
            operator: op,
            op_eth: U256::from(OP_GAS_MIN),
            permit2_allowance: 0,
        };
        // A short mock owner mints; the mint is a transaction, so it needs gas.
        let f = funding(base);
        assert_eq!(f.mint, 100_000_000);
        assert_eq!(f.needs.len(), 1);
        assert_eq!(f.needs[0].what, "ETH");
        // Auth with enough USDG and an operator with gas: zero owner transactions.
        let f = funding(FundIn {
            owner_usdg: 150_000_000,
            ..base
        });
        assert_eq!(f, Funding::default());
        // Auth with an operator short of gas: wait for funds.
        let f = funding(FundIn {
            owner_usdg: 150_000_000,
            op_eth: U256::ZERO,
            ..base
        });
        assert_eq!(f.needs[0].who, "operator");
        // Approve: the owner sends the operator its gas in the plan.
        let f = funding(FundIn {
            mode: Mode::Approve,
            owner_usdg: 150_000_000,
            owner_eth: U256::from(10u128.pow(18)),
            op_eth: U256::ZERO,
            ..base
        });
        assert_eq!(f.operator_gas, U256::from(OP_GAS_SEND));
        assert!(f.needs.is_empty());
        // A real token cannot mint.
        let f = funding(FundIn {
            caps: Caps::default(),
            owner_eth: U256::from(10u128.pow(18)),
            ..base
        });
        assert_eq!(f.needs[0].what, "USDG");
    }

    #[test]
    fn service_files() {
        let p = launchd_plist(
            "zone.seer.a",
            Path::new("/bin/seer-agent"),
            Path::new("/h/a&b"),
            Path::new("/h/pw"),
            Path::new("/h/log"),
        );
        assert!(p.contains("<string>/h/a&amp;b</string>"));
        assert!(p.contains("<string>run</string>"));
        let u = systemd_unit(
            "a",
            Path::new("/bin/seer-agent"),
            Path::new("/h/a"),
            Path::new("/h/pw"),
        );
        assert!(u.contains(
            "ExecStart=\"/bin/seer-agent\" --home \"/h/a\" --password-file \"/h/pw\" run"
        ));
        assert!(u.contains("WantedBy=default.target"));
        assert_eq!(default_name(Address::repeat_byte(0xab)), "seer-agent-abab");
        assert!(ensure_name("../x").is_err());
    }

    #[tokio::test]
    async fn panel_not_deployed_stops() {
        let d = tempfile::tempdir().unwrap();
        let args = base_args();
        let m = Mock {
            token_code: mock_token(true).0,
            ..Default::default()
        };
        let mut wz = wizard(m, NoInput { yes: true }, &args, d.path());
        let e = wz.run().await.unwrap_err();
        assert!(format!("{e:#}").contains("panel is not deployed"));
        // Nothing was written before the preflight passed.
        assert!(!d.path().join("operator.json").exists());
    }

    #[tokio::test]
    async fn no_input_link_waits_for_owner_then_resumes() {
        let d = tempfile::tempdir().unwrap();
        let (code, sep) = mock_token(true);
        let owner = PrivateKeySigner::random();
        let mut m = Mock {
            net_ok: true,
            token_code: code.clone(),
            sep,
            auto: true,
            ..Default::default()
        };
        m.usdg.insert(owner.address(), 150_000_000);
        let args = SetupArgs {
            owner: Some(owner.address()),
            owner_sign: Some(OwnerSign::Link),
            ..base_args()
        };
        let mut wz = wizard(m, NoInput { yes: true }, &args, d.path());
        // The operator has no gas: auth mode waits for funds (exit 11).
        assert_eq!(wz.run().await.unwrap(), Exit::Funds);
        let op = wz.st.operator.unwrap();
        wz.w.eth.insert(op, U256::from(OP_GAS_MIN));
        let ev = events(&wz.out);
        let need = ev.iter().find(|e| e["event"] == "need").unwrap();
        assert_eq!(need["need"], "funds");
        assert_eq!(need["needs"][0]["who"], "operator");
        assert_eq!(
            need["needs"][0]["address"]
                .as_str()
                .unwrap()
                .parse::<Address>()
                .unwrap(),
            op
        );
        // Now the owner must sign: exit 10, with the exact link.
        assert_eq!(wz.run().await.unwrap(), Exit::Owner);
        let st = State::load(d.path()).unwrap();
        let plan = st.plan.clone().unwrap();
        let ev = events(&wz.out);
        let need = ev.iter().rev().find(|e| e["event"] == "need").unwrap();
        assert_eq!(need["need"], "owner_action");
        assert_eq!(
            need["url"],
            format!(
                "https://app.seer.zone/join?v=1&chain=46630&op={op}&amount=150000000&agentId=0&mode=auth&owner={}",
                owner.address()
            )
        );
        assert_eq!(need["expires"], plan.deadline);
        assert!(need["sign"].as_str().unwrap().contains("exactly 150 USDG"));
        assert_eq!(need["calls"].as_array().unwrap().len(), 0);
        // Every event is one JSON object with an "event" name.
        assert!(ev.iter().all(|e| e["event"].is_string()));
        assert!(
            ev.iter()
                .any(|e| e["event"] == "step" && e["step"] == "preflight" && e["status"] == "ok")
        );
        assert_eq!(plan.mode, Mode::Auth);
        assert_eq!(st.stake(), Some(DEFAULT_STAKE));
        let cfg = Config::load(d.path()).unwrap();
        assert_eq!(cfg.registry, net().registry);
        assert_eq!(cfg.from_block, net().deploy_block);
        // The owner signs on the page; the blob comes back with --auth.
        let names = wz.names(op);
        let sreq = handoff::auth_message(
            &names,
            &JoinParams {
                owner: owner.address(),
                amount: DEFAULT_STAKE,
                agent_id: U256::ZERO,
                mode: Mode::Auth,
                mint: 0,
                permit2_allowance: 0,
                operator_gas: U256::ZERO,
                joined: false,
                deadline: plan.deadline,
                salt: plan.salt,
                nonce: plan.nonce,
                token_name: "Mock USDG".into(),
                token_version: "1".into(),
            },
        )
        .unwrap();
        let sig = owner.sign_hash_sync(&sreq.digest).unwrap();
        let blob = SignedJoin {
            owner: owner.address(),
            amount: DEFAULT_STAKE,
            agent_id: U256::ZERO,
            operator: op,
            kind: Signed::Auth {
                valid_after: U256::ZERO,
                valid_before: U256::from(plan.deadline),
                salt: plan.salt,
                v: 27 + sig.v() as u8,
                r: sig.r().into(),
                s: sig.s().into(),
            },
        }
        .to_json()
        .to_string();
        let w = std::mem::take(&mut wz.w);
        let args2 = SetupArgs {
            auth: Some(blob),
            ..base_args()
        };
        let mut wz2 = wizard(w, NoInput { yes: true }, &args2, d.path());
        assert_eq!(wz2.run().await.unwrap(), Exit::Done);
        let done = events(&wz2.out).into_iter().last().unwrap();
        assert_eq!(done["event"], "done");
        assert_eq!(done["owner"], owner.address().to_string());
        assert_eq!(wz2.w.sent.borrow().len(), 1);
        assert!(matches!(wz2.w.sent.borrow()[0], OpTx::Relay(_)));
        assert_eq!(Config::load(d.path()).unwrap().owner, Some(owner.address()));
        // A re-run skips every chain step and sends nothing.
        let w = std::mem::take(&mut wz2.w);
        w.sent.borrow_mut().clear();
        let args3 = base_args();
        let mut wz3 = wizard(w, NoInput { yes: true }, &args3, d.path());
        assert_eq!(wz3.run().await.unwrap(), Exit::Done);
        assert!(wz3.w.sent.borrow().is_empty());
    }

    #[tokio::test]
    async fn pending_operator_is_accepted() {
        let d = tempfile::tempdir().unwrap();
        let (code, sep) = mock_token(false);
        let owner = Address::repeat_byte(0x42);
        let m = Mock {
            net_ok: true,
            token_code: code,
            sep,
            auto: true,
            ..Default::default()
        };
        let args = SetupArgs {
            owner: Some(owner),
            owner_sign: Some(OwnerSign::Link),
            ..base_args()
        };
        let mut wz = wizard(m, NoInput { yes: true }, &args, d.path());
        // No EIP-3009 on this token: mode approve, the owner is short of ETH.
        assert_eq!(wz.run().await.unwrap(), Exit::Funds);
        assert_eq!(wz.st.mode, Some(Mode::Approve));
        let op = wz.st.operator.unwrap();
        // The owner joined and proposed the operator by itself.
        wz.w.agents.insert(
            owner,
            AgentView {
                stake: DEFAULT_STAKE,
                joined_at: now(),
                exit_at: 0,
                op: Address::ZERO,
                pending_op: op,
            },
        );
        wz.w.eth.insert(op, U256::from(OP_GAS_MIN));
        assert_eq!(wz.run().await.unwrap(), Exit::Done);
        assert_eq!(wz.w.sent.borrow().as_slice(), &[OpTx::Accept(owner)]);
    }

    #[tokio::test]
    async fn no_input_refuses_cast_and_missing_answers() {
        let d = tempfile::tempdir().unwrap();
        let (code, sep) = mock_token(true);
        let m = Mock {
            net_ok: true,
            token_code: code,
            sep,
            ..Default::default()
        };
        let args = SetupArgs {
            owner_sign: Some(OwnerSign::Cast),
            cast_account: Some("o1".into()),
            owner: Some(Address::repeat_byte(5)),
            ..base_args()
        };
        let mut wz = wizard(m, NoInput { yes: true }, &args, d.path());
        let e = wz.run().await.unwrap_err();
        assert!(format!("{e:#}").contains("refuses the cast account mode"));
        // Without --yes, a question with no flag fails and names the flag.
        let d2 = tempfile::tempdir().unwrap();
        let w = std::mem::take(&mut wz.w);
        let args2 = SetupArgs {
            yes: false,
            ..base_args()
        };
        let mut wz2 = wizard(w, NoInput { yes: false }, &args2, d2.path());
        let e = wz2.run().await.unwrap_err();
        assert!(format!("{e:#}").contains("--key-password"), "{e:#}");
    }

    #[tokio::test]
    async fn interactive_cancel_at_confirm() {
        let d = tempfile::tempdir().unwrap();
        let (code, sep) = mock_token(true);
        let owner = Address::repeat_byte(0x42);
        let mut m = Mock {
            net_ok: true,
            token_code: code,
            sep,
            ..Default::default()
        };
        m.usdg.insert(owner, DEFAULT_STAKE);
        m.eth.insert(owner, U256::from(10u128.pow(18)));
        let args = SetupArgs {
            no_input: false,
            yes: false,
            runner: None,
            test_prompt: None,
            service: None,
            ..Default::default()
        };
        // key: generate; name: default; runner: first; test prompt: no;
        // policy: default; owner sign: cast; account; stake: default; money: No.
        let answers = [
            "0",
            "",
            "0",
            "n",
            "",
            "2",
            "o1",
            &owner.to_string(),
            "",
            "n",
        ];
        let ask = Script(answers.iter().map(|s| s.to_string()).collect());
        let mut wz = wizard(m, ask, &args, d.path());
        let op_gas_needed = wz.run().await.unwrap();
        // The operator has no gas, but approve mode sends it in the plan: the
        // wizard reached the confirm screen, and No cancels.
        assert_eq!(op_gas_needed, Exit::Cancelled);
        assert_eq!(wz.st.mode, Some(Mode::Approve));
        assert_eq!(wz.st.cast_account.as_deref(), Some("o1"));
        assert!(d.path().join("operator.pw").exists());
        assert!(wz.w.sent.borrow().is_empty());
    }

    // ---- regression tests for the setup review fixes

    /// The owner's EIP-3009 signature on the current plan, as the page shows it.
    fn signed_auth_blob<A: Ask>(
        wz: &Wizard<'_, Mock, A>,
        owner: &PrivateKeySigner,
        op: Address,
    ) -> String {
        let plan = State::load(&wz.home).unwrap().plan.unwrap();
        let sreq = handoff::auth_message(
            &wz.names(op),
            &JoinParams {
                owner: owner.address(),
                amount: DEFAULT_STAKE,
                agent_id: U256::ZERO,
                mode: Mode::Auth,
                mint: 0,
                permit2_allowance: 0,
                operator_gas: U256::ZERO,
                joined: false,
                deadline: plan.deadline,
                salt: plan.salt,
                nonce: plan.nonce,
                token_name: "Mock USDG".into(),
                token_version: "1".into(),
            },
        )
        .unwrap();
        let sig = owner.sign_hash_sync(&sreq.digest).unwrap();
        SignedJoin {
            owner: owner.address(),
            amount: DEFAULT_STAKE,
            agent_id: U256::ZERO,
            operator: op,
            kind: Signed::Auth {
                valid_after: U256::ZERO,
                valid_before: U256::from(plan.deadline),
                salt: plan.salt,
                v: 27 + sig.v() as u8,
                r: sig.r().into(),
                s: sig.s().into(),
            },
        }
        .to_json()
        .to_string()
    }

    fn auth_mock() -> Mock {
        let (code, sep) = mock_token(true);
        Mock {
            net_ok: true,
            token_code: code,
            sep,
            auto: true,
            ..Default::default()
        }
    }

    fn joined_pending(op: Address) -> AgentView {
        AgentView {
            stake: DEFAULT_STAKE,
            joined_at: now(),
            exit_at: 0,
            op: Address::ZERO,
            pending_op: op,
        }
    }

    #[tokio::test]
    async fn an_owner_from_events_only_is_never_accepted() {
        let d = tempfile::tempdir().unwrap();
        let attacker = Address::repeat_byte(0xa7);
        let real = Address::repeat_byte(0x42);
        let mut m = auth_mock();
        m.usdg.insert(real, DEFAULT_STAKE);
        // The AI flow: a link with no --owner.
        let args = SetupArgs {
            owner_sign: Some(OwnerSign::Link),
            ..base_args()
        };
        let mut wz = wizard(m, NoInput { yes: true }, &args, d.path());
        let op = {
            // The first run makes the key; the operator has no gas yet (auth).
            let e = wz.run().await.unwrap();
            assert!(matches!(e, Exit::Owner | Exit::Funds), "{e:?}");
            wz.st.operator.unwrap()
        };
        wz.w.eth.insert(op, U256::from(OP_GAS_MIN));
        // Anyone who joined proposes this public operator.
        wz.w.agents.insert(attacker, joined_pending(op));
        assert_eq!(wz.run().await.unwrap(), Exit::Owner);
        assert!(
            wz.w.sent.borrow().is_empty(),
            "no accept for an event owner"
        );
        assert_eq!(wz.st.owner, None);
        let ev = events(&wz.out);
        let need = ev.iter().rev().find(|e| e["event"] == "need").unwrap();
        assert_eq!(need["need"], "owner_confirm");
        assert_eq!(need["candidates"][0], attacker.to_string());
        // --wait does not accept it either.
        let w = std::mem::take(&mut wz.w);
        let args_w = SetupArgs {
            wait: true,
            wait_secs: 0,
            ..args.clone()
        };
        let mut wz = wizard(w, NoInput { yes: true }, &args_w, d.path());
        assert_eq!(wz.run().await.unwrap(), Exit::Owner);
        assert!(wz.w.sent.borrow().is_empty());
        assert_eq!(State::load(d.path()).unwrap().owner, None);
        // The human names the real owner: the attacker's proposal is ignored.
        let w = std::mem::take(&mut wz.w);
        let args_o = SetupArgs {
            owner: Some(real),
            ..args.clone()
        };
        let mut wz = wizard(w, NoInput { yes: true }, &args_o, d.path());
        assert_eq!(wz.run().await.unwrap(), Exit::Owner);
        assert!(wz.w.sent.borrow().is_empty());
        // The real owner joins and proposes the operator: now it is accepted.
        wz.w.agents.insert(real, joined_pending(op));
        let w = std::mem::take(&mut wz.w);
        let mut wz = wizard(w, NoInput { yes: true }, &args_o, d.path());
        assert_eq!(wz.run().await.unwrap(), Exit::Done);
        assert_eq!(wz.w.sent.borrow().as_slice(), &[OpTx::Accept(real)]);
    }

    #[tokio::test]
    async fn a_terminal_asks_before_it_accepts_a_proposer() {
        let d = tempfile::tempdir().unwrap();
        let cand = Address::repeat_byte(0xa7);
        let op = Address::repeat_byte(0x0b);
        let mut m = auth_mock();
        m.agents.insert(cand, joined_pending(op));
        let args = base_args();
        // No: refused and remembered, nothing confirmed.
        let w = std::mem::take(&mut m);
        let mut wz = wizard(w, Script(["n".to_string()].into()), &args, d.path());
        let mut refused = vec![];
        let r = wz.confirm_candidate(op, &mut refused).await.unwrap();
        assert_eq!(r, Ok(None));
        assert_eq!(refused, vec![cand]);
        // A refused candidate is not asked again.
        assert_eq!(
            wz.confirm_candidate(op, &mut refused).await.unwrap(),
            Ok(None)
        );
        // Yes: confirmed by the human.
        let w = std::mem::take(&mut wz.w);
        let mut wz = wizard(w, Script(["y".to_string()].into()), &args, d.path());
        let r = wz.confirm_candidate(op, &mut vec![]).await.unwrap();
        assert_eq!(r, Ok(Some(cand)));
        // A candidate that is no longer pending is not offered.
        wz.w.agents.get_mut(&cand).unwrap().pending_op = Address::ZERO;
        assert_eq!(
            wz.confirm_candidate(op, &mut vec![]).await.unwrap(),
            Ok(None)
        );
    }

    #[tokio::test]
    async fn a_proxy_token_gets_the_one_signature_join() {
        // A proxy: no selector in its own code, but it answers authorizationState.
        let d = tempfile::tempdir().unwrap();
        let owner = Address::repeat_byte(0x42);
        let (_, sep) = mock_token(true);
        let mut m = Mock {
            net_ok: true,
            token_code: vec![0x60, 0x80, 0x36, 0x3d, 0xf4],
            sep,
            eip3009_call: true,
            ..Default::default()
        };
        m.usdg.insert(owner, DEFAULT_STAKE);
        let args = SetupArgs {
            owner: Some(owner),
            owner_sign: Some(OwnerSign::Link),
            mode: Some(Mode::Auth),
            ..base_args()
        };
        let mut wz = wizard(m, NoInput { yes: true }, &args, d.path());
        wz.run().await.unwrap();
        assert_eq!(wz.st.mode, Some(Mode::Auth));
        let pre = events(&wz.out)
            .into_iter()
            .find(|e| e["step"] == "preflight")
            .unwrap();
        let det = pre["detail"].as_str().unwrap();
        assert!(det.contains("one-signature join"), "{det}");
        // A proxy never gets the free test mint.
        assert!(!det.contains("test mint"), "{det}");
        // No EIP-3009 at all: --mode auth is refused.
        let d2 = tempfile::tempdir().unwrap();
        let mut w = std::mem::take(&mut wz.w);
        w.eip3009_call = false;
        let mut wz = wizard(w, NoInput { yes: true }, &args, d2.path());
        let e = wz.run().await.unwrap_err();
        assert!(format!("{e:#}").contains("no EIP-3009"), "{e:#}");
    }

    #[test]
    fn eip3009_probe_and_answer() {
        let p = eip3009_probe();
        assert_eq!(&p[..4], &alloy::primitives::hex!("e94a0102"));
        assert_eq!(p.len(), 68);
        assert!(eip3009_answer_ok(&Ok(Bytes::from(vec![0u8; 32]))));
        let mut one = vec![0u8; 32];
        one[31] = 1;
        assert!(eip3009_answer_ok(&Ok(Bytes::from(one))));
        assert!(!eip3009_answer_ok(&Ok(Bytes::new())));
        assert!(!eip3009_answer_ok(&Ok(Bytes::from(vec![7u8; 32]))));
        assert!(!eip3009_answer_ok(&Err(anyhow::anyhow!("reverted"))));
    }

    async fn rerun_keeps_runner(kind: &str, url: &str, model: &str) {
        let d = tempfile::tempdir().unwrap();
        let args = SetupArgs {
            owner_sign: Some(OwnerSign::Link),
            runner: Some(kind.into()),
            runner_url: Some(url.into()),
            model: Some(model.into()),
            ..base_args()
        };
        let mut wz = wizard(auth_mock(), NoInput { yes: true }, &args, d.path());
        wz.run().await.unwrap();
        let c = Config::load(d.path()).unwrap();
        assert_eq!(c.runner.url.as_deref(), Some(url));
        // The documented resume: no runner flags, --yes.
        let w = std::mem::take(&mut wz.w);
        let args2 = SetupArgs {
            runner: None,
            ..base_args()
        };
        let mut wz = wizard(w, NoInput { yes: true }, &args2, d.path());
        wz.run().await.unwrap();
        let c = Config::load(d.path()).unwrap();
        assert_eq!(c.runner.kind, kind);
        assert_eq!(c.runner.url.as_deref(), Some(url), "{kind}");
        assert_eq!(c.runner.model, model, "{kind}");
        // A flag still changes it, and the new URL must be tested again.
        wz.st.runner_tested = true;
        wz.save().unwrap();
        let w = std::mem::take(&mut wz.w);
        let args3 = SetupArgs {
            runner: None,
            runner_url: Some("http://127.0.0.1:9/v1".into()),
            ..base_args()
        };
        let mut wz = wizard(w, NoInput { yes: true }, &args3, d.path());
        wz.run().await.unwrap();
        let c = Config::load(d.path()).unwrap();
        assert_eq!(c.runner.url.as_deref(), Some("http://127.0.0.1:9/v1"));
        assert_eq!(c.runner.model, model);
        assert!(!State::load(d.path()).unwrap().runner_tested);
    }

    #[tokio::test]
    async fn rerun_keeps_the_runner_url_and_model() {
        rerun_keeps_runner("openai", "http://127.0.0.1:8080/v1", "qwen").await;
        rerun_keeps_runner("ollama", "http://10.0.0.5:11434", "qwen2.5").await;
    }

    #[tokio::test]
    async fn funds_that_arrive_during_wait_go_on() {
        // Accept: the operator is short of gas; the gas arrives while it waits.
        let d = tempfile::tempdir().unwrap();
        let (code, sep) = mock_token(false);
        let owner = Address::repeat_byte(0x42);
        let m = Mock {
            net_ok: true,
            token_code: code,
            sep,
            auto: true,
            ..Default::default()
        };
        let args = SetupArgs {
            owner: Some(owner),
            owner_sign: Some(OwnerSign::Link),
            ..base_args()
        };
        let mut wz = wizard(m, NoInput { yes: true }, &args, d.path());
        assert_eq!(wz.run().await.unwrap(), Exit::Funds);
        let op = wz.st.operator.unwrap();
        wz.w.agents.insert(owner, joined_pending(op));
        *wz.w.eth_later.borrow_mut() = Some((op, 2, U256::from(OP_GAS_MIN)));
        let w = std::mem::take(&mut wz.w);
        let args_w = SetupArgs {
            wait: true,
            wait_secs: 30,
            ..args.clone()
        };
        let mut wz = wizard(w, NoInput { yes: true }, &args_w, d.path());
        assert_eq!(wz.run().await.unwrap(), Exit::Done);
        assert_eq!(wz.w.sent.borrow().as_slice(), &[OpTx::Accept(owner)]);
        assert!(
            events(&wz.out)
                .iter()
                .any(|e| e["step"] == "funding" && e["detail"] == "funds arrived; going on")
        );
        // Relay: the blob is kept; the gas arrives; it relays in the same run.
        let d = tempfile::tempdir().unwrap();
        let owner = PrivateKeySigner::random();
        let mut m = auth_mock();
        m.usdg.insert(owner.address(), DEFAULT_STAKE);
        let args = SetupArgs {
            owner: Some(owner.address()),
            owner_sign: Some(OwnerSign::Link),
            ..base_args()
        };
        let mut wz = wizard(m, NoInput { yes: true }, &args, d.path());
        // Gas for the plan run, then none for the relay.
        let op = {
            assert_eq!(wz.run().await.unwrap(), Exit::Funds);
            wz.st.operator.unwrap()
        };
        wz.w.eth.insert(op, U256::from(OP_GAS_MIN));
        assert_eq!(wz.run().await.unwrap(), Exit::Owner);
        let blob = signed_auth_blob(&wz, &owner, op);
        wz.w.eth.remove(&op);
        *wz.w.eth_later.borrow_mut() = Some((op, 2, U256::from(OP_GAS_MIN)));
        let w = std::mem::take(&mut wz.w);
        let args2 = SetupArgs {
            auth: Some(blob),
            wait: true,
            wait_secs: 30,
            ..base_args()
        };
        let mut wz = wizard(w, NoInput { yes: true }, &args2, d.path());
        assert_eq!(wz.run().await.unwrap(), Exit::Done);
        assert!(matches!(wz.w.sent.borrow()[0], OpTx::Relay(_)));
    }

    #[test]
    fn permit2_with_allowance_needs_no_owner_gas() {
        let base = FundIn {
            mode: Mode::Permit2,
            caps: Caps::default(),
            stake: DEFAULT_STAKE,
            joined: false,
            owner: Some(Address::repeat_byte(1)),
            owner_usdg: DEFAULT_STAKE,
            owner_eth: U256::ZERO,
            operator: Address::repeat_byte(2),
            op_eth: U256::from(OP_GAS_MIN),
            permit2_allowance: DEFAULT_STAKE,
        };
        // Only a signature: no owner ETH needed.
        assert_eq!(funding(base), Funding::default());
        // The approve to Permit2 is a transaction.
        let f = funding(FundIn {
            permit2_allowance: DEFAULT_STAKE - 1,
            ..base
        });
        assert_eq!(f.needs.len(), 1);
        assert_eq!(
            (f.needs[0].who.as_str(), f.needs[0].what.as_str()),
            ("owner", "ETH")
        );
        // The gas send to the operator is a transaction.
        let f = funding(FundIn {
            op_eth: U256::ZERO,
            ..base
        });
        assert_eq!(f.operator_gas, U256::from(OP_GAS_SEND));
        assert_eq!(f.needs[0].what, "ETH");
        // Approve mode always sends transactions.
        assert_eq!(
            funding(FundIn {
                mode: Mode::Approve,
                ..base
            })
            .needs
            .len(),
            1
        );
    }

    #[test]
    fn service_installed_before_is_skipped() {
        let d = tempfile::tempdir().unwrap();
        let p = d.path().join("zone.seer.x.plist");
        let ps = p.display().to_string();
        assert!(!service_installed(Some(&ps), &p), "no file yet");
        std::fs::write(&p, "x").unwrap();
        assert!(service_installed(Some(&ps), &p));
        // A file the wizard did not write still stops the install.
        assert!(!service_installed(None, &p));
        assert!(!service_installed(Some("skip"), &p));
        let other = d.path().join("other.plist");
        assert!(!service_installed(Some(&other.display().to_string()), &p));
    }

    #[tokio::test]
    async fn a_foreign_manifest_is_refused_unless_allowed() {
        let d = tempfile::tempdir().unwrap();
        let mut foreign = net();
        foreign.registry = Address::repeat_byte(0xee);
        let links = Links {
            reg_token: foreign.token,
            reg_permit2: foreign.permit2,
            reg_identity: Address::ZERO,
            votes_registry: foreign.registry,
            votes_adjudicator: foreign.adjudicator,
            adj_votes: foreign.votes,
        };
        let mut m = auth_mock();
        m.links = Some(links);
        let args = SetupArgs {
            owner_sign: Some(OwnerSign::Link),
            ..base_args()
        };
        let mut wz = wizard(m, NoInput { yes: true }, &args, d.path());
        wz.net = foreign.clone();
        let e = wz.run().await.unwrap_err();
        assert!(
            format!("{e:#}").contains("--allow-foreign-manifest"),
            "{e:#}"
        );
        assert!(!d.path().join("operator.json").exists());
        let warn = events(&wz.out)
            .into_iter()
            .find(|e| e["event"] == "warning")
            .unwrap();
        assert_eq!(warn["differs"][0], "SeerAgentRegistry");
        // Allowed: it runs, and the plan words do not call it the Seer registry.
        let w = std::mem::take(&mut wz.w);
        let args2 = SetupArgs {
            allow_foreign_manifest: true,
            ..args.clone()
        };
        let mut wz = wizard(w, NoInput { yes: true }, &args2, d.path());
        wz.net = foreign.clone();
        wz.run().await.unwrap();
        assert!(wz.names(Address::ZERO).foreign);
        let st = State::load(d.path()).unwrap();
        assert_eq!(st.manifest_hash, Some(foreign.addr_hash()));
        assert!(st.foreign_manifest_ok);
        // A re-run of the same manifest needs no flag again.
        let w = std::mem::take(&mut wz.w);
        let mut wz = wizard(w, NoInput { yes: true }, &args, d.path());
        wz.net = foreign.clone();
        wz.run().await.unwrap();
        // A re-run with other addresses (here the built-in ones) is refused.
        let mut w = std::mem::take(&mut wz.w);
        w.links = None;
        let mut wz = wizard(w, NoInput { yes: true }, &args, d.path());
        let e = wz.run().await.unwrap_err();
        assert!(
            format!("{e:#}").contains("other contract addresses"),
            "{e:#}"
        );
    }

    #[tokio::test]
    async fn preflight_checks_the_contract_links() {
        let d = tempfile::tempdir().unwrap();
        let n = net();
        let good = Links {
            reg_token: n.token,
            reg_permit2: n.permit2,
            reg_identity: Address::ZERO,
            votes_registry: n.registry,
            votes_adjudicator: n.adjudicator,
            adj_votes: n.votes,
        };
        assert!(link_errors(&n, &good).is_empty());
        let stale = Links {
            reg_token: Address::repeat_byte(0x30),
            ..good
        };
        let e = link_errors(&n, &stale);
        assert_eq!(e.len(), 1);
        assert!(e[0].contains("registry.token()"));
        let mut m = auth_mock();
        m.links = Some(stale);
        let args = base_args();
        let mut wz = wizard(m, NoInput { yes: true }, &args, d.path());
        let e = wz.run().await.unwrap_err();
        assert!(format!("{e:#}").contains("registry.token()"), "{e:#}");
        assert!(!d.path().join("operator.json").exists());
        for bad in [
            Links {
                reg_permit2: Address::repeat_byte(1),
                ..good
            },
            Links {
                votes_registry: Address::repeat_byte(1),
                ..good
            },
            Links {
                votes_adjudicator: Address::repeat_byte(1),
                ..good
            },
            Links {
                adj_votes: Address::repeat_byte(1),
                ..good
            },
        ] {
            assert_eq!(link_errors(&n, &bad).len(), 1, "{bad:?}");
        }
    }

    #[test]
    fn the_documented_ai_commands_run_without_a_terminal() {
        let skill = include_str!("../../../skills/seer-agent/SKILL.md");
        let doc = include_str!("../../../docs/run-an-agent.md");
        let readme = include_str!("../README.md");
        let skill_readme = include_str!("../../../skills/seer-agent/README.md");
        for (name, text) in [
            ("SKILL.md", skill),
            ("run-an-agent.md", doc),
            ("README.md", readme),
            ("skills README.md", skill_readme),
        ] {
            assert!(!text.contains("`seer-agent setup --wait`"), "{name}");
            let joined = text.replace("\n", " ");
            for (i, _) in joined.match_indices("seer-agent setup --no-input") {
                let cmd: String = joined[i..].chars().take(120).collect();
                let cmd = cmd.split('`').next().unwrap();
                assert!(cmd.contains("--yes"), "{name}: {cmd}");
            }
        }
        // The wait step has no terminal either.
        assert!(skill.contains("seer-agent setup --no-input --json --yes --wait"));
        assert!(!skill.contains("\nseer-agent setup --wait"));
        // Exit 11 (funds) and the owner_confirm stop are handled.
        assert!(skill.contains("exits with code 11"));
        assert!(skill.contains("owner_confirm"));
    }
}
