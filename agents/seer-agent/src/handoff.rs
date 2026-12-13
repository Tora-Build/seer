//! Owner hand-off: the calls and messages the owner signs in its own wallet, in
//! plain words; the join link of the app; cast commands; a terminal QR code; and a
//! local page on 127.0.0.1 that finds the browser wallet (EIP-6963).
//!
//! The owner key never comes here. The CLI checks the result on chain itself: a
//! page or a link only helps the owner sign.

use crate::abi::{IERC20, IIdentityRegistry, IMintable, SeerAgentRegistry};
use crate::hashes::{self, types};
use crate::util::fmt_units6;
use alloy::dyn_abi::TypedData;
use alloy::primitives::{Address, B256, Bytes, Signature, U256, aliases::U96};
use alloy::sol_types::{SolCall, SolStruct};
use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::mpsc;

/// Base URL of the hosted app (the join page).
pub const APP_URL: &str = "https://app.seer.zone";

/// How the owner pays the stake (the `mode` of the join link).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, clap::ValueEnum)]
#[serde(rename_all = "lowercase")]
pub enum Mode {
    /// One EIP-3009 signature; the operator relays joinWithAuthorization.
    Auth,
    /// Owner transactions: approve (exact), join, setOperator; then acceptOperator.
    Approve,
    /// Exact approve to Permit2 if needed, one Permit2 signature; the operator relays.
    Permit2,
    /// The kill switch: a RemoveOperator signature that anyone can relay.
    Stop,
}

impl Mode {
    pub fn as_str(self) -> &'static str {
        match self {
            Mode::Auth => "auth",
            Mode::Approve => "approve",
            Mode::Permit2 => "permit2",
            Mode::Stop => "stop",
        }
    }
    pub fn parse(s: &str) -> Result<Self> {
        Ok(match s {
            "auth" => Mode::Auth,
            "approve" => Mode::Approve,
            "permit2" => Mode::Permit2,
            "stop" => Mode::Stop,
            _ => bail!("unknown mode {s:?}"),
        })
    }
}

// ------------------------------------------------------------------ the link

/// The join link of the app. The format is shared with the MCP server, the skill
/// and the app; keep it exactly:
/// `https://app.seer.zone/join?v=1&chain=<id>&op=<0x>&amount=<base units>&agentId=<n>&mode=<m>[&owner=<0x>]`
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JoinLink {
    pub chain_id: u64,
    pub op: Address,
    /// USDG base units (6 decimals). 0 for mode=stop.
    pub amount: u128,
    pub agent_id: U256,
    pub mode: Mode,
    pub owner: Option<Address>,
}

impl JoinLink {
    pub fn url(&self, base: &str) -> String {
        let mut s = format!(
            "{}/join?v=1&chain={}&op={}&amount={}&agentId={}&mode={}",
            base.trim_end_matches('/'),
            self.chain_id,
            self.op,
            self.amount,
            self.agent_id,
            self.mode.as_str()
        );
        if let Some(o) = self.owner {
            s.push_str(&format!("&owner={o}"));
        }
        s
    }

    /// Parses a join link (the reverse of `url`).
    pub fn parse(link: &str) -> Result<Self> {
        let u: url::Url = link.parse().context("join link")?;
        ensure!(u.path() == "/join", "join link: path is not /join");
        let q: std::collections::HashMap<_, _> = u.query_pairs().into_owned().collect();
        let get = |k: &str| q.get(k).with_context(|| format!("join link: no {k}"));
        ensure!(get("v")? == "1", "join link: version is not 1");
        Ok(Self {
            chain_id: get("chain")?.parse()?,
            op: get("op")?.parse()?,
            amount: get("amount")?.parse()?,
            agent_id: get("agentId")?.parse()?,
            mode: Mode::parse(get("mode")?)?,
            owner: q.get("owner").map(|s| s.parse()).transpose()?,
        })
    }
}

/// A QR code of `text` for the terminal (two rows per line).
pub fn qr(text: &str) -> Result<String> {
    use qrcode::render::unicode::Dense1x2;
    let c = qrcode::QrCode::new(text.as_bytes()).context("QR code")?;
    Ok(c.render::<Dense1x2>()
        .dark_color(Dense1x2::Light)
        .light_color(Dense1x2::Dark)
        .build())
}

// ------------------------------------------------------------------ calls

/// The addresses the plan talks about, for plain words.
#[derive(Debug, Clone)]
pub struct Names {
    pub chain_id: u64,
    pub registry: Address,
    pub token: Address,
    pub permit2: Address,
    pub operator: Address,
    pub identity: Option<Address>,
    /// The addresses come from a manifest that is not the built-in one. Then the
    /// words never call them "the Seer agent registry" or "the USDG token".
    pub foreign: bool,
}

impl Names {
    fn who(&self, a: Address) -> String {
        if a == self.operator {
            format!("your operator key ({a})")
        } else if self.foreign && (a == self.registry || a == self.token || a == self.permit2) {
            format!("{a} (from a manifest that is not the built-in one: NOT checked as Seer)")
        } else if a == self.registry {
            format!("the Seer agent registry ({a})")
        } else if a == self.permit2 {
            format!("Permit2 ({a})")
        } else if a == self.token {
            format!("the USDG token ({a})")
        } else {
            format!("{a}")
        }
    }
}

/// One owner transaction, decoded.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct Call {
    pub to: Address,
    /// Wei, as a 0x hex quantity (for eth_sendTransaction).
    pub value: String,
    pub data: Bytes,
    /// Function name ("send ETH" for a plain transfer).
    pub function: String,
    /// The cast signature and arguments of this call.
    pub sig: String,
    pub args: Vec<String>,
    /// What it does, in plain words.
    pub words: String,
}

fn eth(wei: U256) -> String {
    let s = alloy::primitives::utils::format_ether(wei);
    let s = s.trim_end_matches('0').trim_end_matches('.');
    format!("{s} ETH")
}

/// Decodes an owner transaction into plain words. Only the calls a plan can hold
/// decode; any other call is an error, so nothing unknown is shown as safe.
pub fn decode(n: &Names, to: Address, value: U256, data: &[u8]) -> Result<Call> {
    let mk = |function: &str, sig: &str, args: Vec<String>, words: String| Call {
        to,
        value: format!("{value:#x}"),
        data: Bytes::copy_from_slice(data),
        function: function.into(),
        sig: sig.into(),
        args,
        words,
    };
    if data.is_empty() {
        ensure!(!value.is_zero(), "an empty call with no value");
        return Ok(mk(
            "send ETH",
            "",
            vec![],
            format!("Send {} to {} for its gas.", eth(value), n.who(to)),
        ));
    }
    ensure!(value.is_zero(), "a contract call with ETH value");
    ensure!(data.len() >= 4, "call data is shorter than a selector");
    let sel: [u8; 4] = data[..4].try_into().unwrap_or_default();
    if to == n.token {
        if sel == IERC20::approveCall::SELECTOR {
            let c = IERC20::approveCall::abi_decode(data)?;
            ensure!(
                c.spender == n.registry || c.spender == n.permit2,
                "approve to an unknown spender {}",
                c.spender
            );
            ensure!(c.amount != U256::MAX, "an unlimited approval");
            let amt = c.amount.to::<u128>();
            return Ok(mk(
                "approve",
                "approve(address,uint256)",
                vec![c.spender.to_string(), c.amount.to_string()],
                format!(
                    "Let {} take exactly {} USDG from your wallet. No more.",
                    n.who(c.spender),
                    fmt_units6(amt)
                ),
            ));
        }
        if sel == IMintable::mintCall::SELECTOR {
            let c = IMintable::mintCall::abi_decode(data)?;
            return Ok(mk(
                "mint",
                "mint(address,uint256)",
                vec![c.to.to_string(), c.amount.to_string()],
                format!(
                    "Mint {} test USDG to {}. It is a test token with no value.",
                    fmt_units6(c.amount.to::<u128>()),
                    c.to
                ),
            ));
        }
    }
    if to == n.registry {
        if sel == SeerAgentRegistry::joinCall::SELECTOR {
            let c = SeerAgentRegistry::joinCall::abi_decode(data)?;
            let id = if c.agentId.is_zero() {
                "none".to_string()
            } else {
                c.agentId.to_string()
            };
            return Ok(mk(
                "join",
                "join(uint96,uint256,string)",
                vec![
                    c.amount.to_string(),
                    c.agentId.to_string(),
                    format!("{:?}", c.uri),
                ],
                format!(
                    "Stake {} USDG in the registry and join the network (ERC-8004 agent id: {id}). You can exit later; the stake comes back after the unbond time.",
                    fmt_units6(c.amount.to::<u128>())
                ),
            ));
        }
        if sel == SeerAgentRegistry::topUpCall::SELECTOR {
            let c = SeerAgentRegistry::topUpCall::abi_decode(data)?;
            return Ok(mk(
                "topUp",
                "topUp(uint96)",
                vec![c.amount.to_string()],
                format!(
                    "Add {} USDG to your stake.",
                    fmt_units6(c.amount.to::<u128>())
                ),
            ));
        }
        if sel == SeerAgentRegistry::setOperatorCall::SELECTOR {
            let c = SeerAgentRegistry::setOperatorCall::abi_decode(data)?;
            return Ok(mk(
                "setOperator",
                "setOperator(address)",
                vec![c.newOp.to_string()],
                format!(
                    "Name {} as your operator. It can vote and claim for you. It cannot move or withdraw your stake. It must accept next.",
                    n.who(c.newOp)
                ),
            ));
        }
        if sel == SeerAgentRegistry::removeOperatorCall::SELECTOR {
            return Ok(mk(
                "removeOperator",
                "removeOperator()",
                vec![],
                "Remove your operator key at once. It can no longer vote for you.".into(),
            ));
        }
        if sel == SeerAgentRegistry::setAgentIdCall::SELECTOR {
            let c = SeerAgentRegistry::setAgentIdCall::abi_decode(data)?;
            return Ok(mk(
                "setAgentId",
                "setAgentId(uint256)",
                vec![c.agentId.to_string()],
                format!("Link ERC-8004 agent id {} to your stake.", c.agentId),
            ));
        }
    }
    if Some(to) == n.identity && sel == IIdentityRegistry::registerCall::SELECTOR {
        let c = IIdentityRegistry::registerCall::abi_decode(data)?;
        return Ok(mk(
            "register",
            "register(string)",
            vec![format!("{:?}", c.agentURI)],
            format!(
                "Make an ERC-8004 identity for this agent with the file at {}.",
                c.agentURI
            ),
        ));
    }
    bail!("unknown call to {to} (selector 0x{})", hex::encode(sel))
}

fn call<C: SolCall>(n: &Names, to: Address, c: C) -> Result<Call> {
    decode(n, to, U256::ZERO, &c.abi_encode())
}

/// An EIP-712 message for the owner, with the JSON for eth_signTypedData_v4.
#[derive(Debug, Clone, Serialize)]
pub struct SignReq {
    pub what: String,
    #[serde(rename = "typedData")]
    pub typed_data: Value,
    pub digest: B256,
    pub words: String,
}

/// What the owner does.
#[derive(Debug, Clone, Serialize)]
pub struct OwnerPlan {
    pub mode: Mode,
    pub owner: Address,
    pub calls: Vec<Call>,
    pub sign: Option<SignReq>,
    /// What the operator (or anyone) sends after the owner.
    pub then: String,
    /// Unix time when the signature stops being valid (0 = no signature).
    pub expires: u64,
    /// Permit2 nonce or EIP-3009 salt the CLI chose (to rebuild the relay call).
    pub salt: B256,
    pub nonce: U256,
}

/// Inputs of a join plan. The CLI reads the chain to fill them.
#[derive(Debug, Clone)]
pub struct JoinParams {
    pub owner: Address,
    pub amount: u128,
    pub agent_id: U256,
    pub mode: Mode,
    /// Test USDG to mint first (mock token only; 0 = none).
    pub mint: u128,
    /// The owner's Permit2 allowance now.
    pub permit2_allowance: u128,
    /// Wei to send to the operator for gas (0 = none). Not in mode auth: the
    /// operator needs its gas before it can relay.
    pub operator_gas: U256,
    /// The owner joined already (with no operator): only bind the operator.
    pub joined: bool,
    pub deadline: u64,
    pub salt: B256,
    pub nonce: U256,
    /// EIP-712 name and version of the token (mode auth).
    pub token_name: String,
    pub token_version: String,
}

fn uint(v: U256) -> Value {
    Value::String(v.to_string())
}

/// eth_signTypedData_v4 JSON: uints as decimal strings, chainId as a number.
fn typed(
    domain: Value,
    primary: &str,
    types: Value,
    message: Value,
    digest: B256,
) -> Result<Value> {
    let mut t = types;
    t["EIP712Domain"] = domain["__types"].clone();
    let mut d = domain;
    d.as_object_mut().context("domain")?.remove("__types");
    let v = json!({ "types": t, "primaryType": primary, "domain": d, "message": message });
    // The JSON must give the same digest as the contract types.
    let td: TypedData = serde_json::from_value(v.clone()).context("typed data JSON")?;
    ensure!(
        td.eip712_signing_hash()? == digest,
        "typed data JSON does not match the digest"
    );
    Ok(v)
}

fn dom(name: &str, version: Option<&str>, chain_id: u64, verifying: Address) -> Value {
    let mut types = vec![json!({"name":"name","type":"string"})];
    let mut d = json!({ "name": name });
    if let Some(v) = version {
        types.push(json!({"name":"version","type":"string"}));
        d["version"] = json!(v);
    }
    types.push(json!({"name":"chainId","type":"uint256"}));
    types.push(json!({"name":"verifyingContract","type":"address"}));
    d["chainId"] = json!(chain_id);
    d["verifyingContract"] = json!(verifying.to_string());
    d["__types"] = Value::Array(types);
    d
}

/// ReceiveWithAuthorization for joinWithAuthorization (nonce = joinNonce).
pub fn auth_message(n: &Names, p: &JoinParams) -> Result<SignReq> {
    let nonce = hashes::join_nonce(
        n.registry, n.chain_id, p.owner, n.operator, p.agent_id, p.amount, p.salt,
    );
    let msg = types::ReceiveWithAuthorization {
        from: p.owner,
        to: n.registry,
        value: U256::from(p.amount),
        validAfter: U256::ZERO,
        validBefore: U256::from(p.deadline),
        nonce,
    };
    let domain = hashes::token_domain(&p.token_name, &p.token_version, n.chain_id, n.token);
    let digest = msg.eip712_signing_hash(&domain);
    let f = |n: &str, t: &str| json!({"name": n, "type": t});
    let td = typed(
        dom(&p.token_name, Some(&p.token_version), n.chain_id, n.token),
        "ReceiveWithAuthorization",
        json!({ "ReceiveWithAuthorization": [
            f("from","address"), f("to","address"), f("value","uint256"),
            f("validAfter","uint256"), f("validBefore","uint256"), f("nonce","bytes32") ] }),
        json!({ "from": p.owner.to_string(), "to": n.registry.to_string(),
                "value": uint(U256::from(p.amount)), "validAfter": "0",
                "validBefore": uint(U256::from(p.deadline)), "nonce": nonce.to_string() }),
        digest,
    )?;
    Ok(SignReq {
        what: "USDG ReceiveWithAuthorization (EIP-3009)".into(),
        typed_data: td,
        digest,
        words: format!(
            "Sign: let {} take exactly {} USDG from you once, before {}. The signature binds your operator {} and agent id {}, so nobody can change them.",
            n.who(n.registry),
            fmt_units6(p.amount),
            crate::util::rfc3339(p.deadline),
            n.operator,
            p.agent_id
        ),
    })
}

/// Permit2 PermitWitnessTransferFrom with the SeerStake witness.
pub fn permit2_message(n: &Names, p: &JoinParams) -> Result<SignReq> {
    let msg = types::stake::PermitWitnessTransferFrom {
        permitted: types::stake::TokenPermissions {
            token: n.token,
            amount: U256::from(p.amount),
        },
        spender: n.registry,
        nonce: p.nonce,
        deadline: U256::from(p.deadline),
        witness: types::stake::SeerStake {
            operator: n.operator,
            agentId: p.agent_id,
            amount: U256::from(p.amount),
        },
    };
    let digest = msg.eip712_signing_hash(&hashes::permit2_domain(n.chain_id));
    let f = |n: &str, t: &str| json!({"name": n, "type": t});
    let td = typed(
        dom("Permit2", None, n.chain_id, n.permit2),
        "PermitWitnessTransferFrom",
        json!({
            "PermitWitnessTransferFrom": [ f("permitted","TokenPermissions"), f("spender","address"),
                f("nonce","uint256"), f("deadline","uint256"), f("witness","SeerStake") ],
            "TokenPermissions": [ f("token","address"), f("amount","uint256") ],
            "SeerStake": [ f("operator","address"), f("agentId","uint256"), f("amount","uint256") ]
        }),
        json!({
            "permitted": { "token": n.token.to_string(), "amount": uint(U256::from(p.amount)) },
            "spender": n.registry.to_string(), "nonce": uint(p.nonce),
            "deadline": uint(U256::from(p.deadline)),
            "witness": { "operator": n.operator.to_string(), "agentId": uint(p.agent_id),
                         "amount": uint(U256::from(p.amount)) }
        }),
        digest,
    )?;
    Ok(SignReq {
        what: "Permit2 PermitWitnessTransferFrom (SeerStake witness)".into(),
        typed_data: td,
        digest,
        words: format!(
            "Sign: let {} take exactly {} USDG through Permit2 once, before {}, to stake with operator {} and agent id {}.",
            n.who(n.registry),
            fmt_units6(p.amount),
            crate::util::rfc3339(p.deadline),
            n.operator,
            p.agent_id
        ),
    })
}

/// RemoveOperator on the registry domain (removeOperatorBySig).
pub fn remove_message(n: &Names, owner: Address, nonce: U256, deadline: u64) -> Result<SignReq> {
    let msg = types::RemoveOperator {
        owner,
        nonce,
        deadline: U256::from(deadline),
    };
    let digest = msg.eip712_signing_hash(&hashes::registry_domain(n.chain_id, n.registry));
    let f = |n: &str, t: &str| json!({"name": n, "type": t});
    let td = typed(
        dom("SeerAgentRegistry", Some("1"), n.chain_id, n.registry),
        "RemoveOperator",
        json!({ "RemoveOperator": [ f("owner","address"), f("nonce","uint256"), f("deadline","uint256") ] }),
        json!({ "owner": owner.to_string(), "nonce": uint(nonce), "deadline": uint(U256::from(deadline)) }),
        digest,
    )?;
    Ok(SignReq {
        what: "SeerAgentRegistry RemoveOperator".into(),
        typed_data: td,
        digest,
        words: format!(
            "Sign: remove the operator key of {owner} (valid until {}). Anyone can send it; it moves no money. Any later owner signature on the registry makes this one stale, so sign it again after each.",
            crate::util::rfc3339(deadline)
        ),
    })
}

/// The owner's join plan.
pub fn join_plan(n: &Names, p: &JoinParams) -> Result<OwnerPlan> {
    let mut calls = vec![];
    if p.mint > 0 {
        calls.push(call(
            n,
            n.token,
            IMintable::mintCall {
                to: p.owner,
                amount: U256::from(p.mint),
            },
        )?);
    }
    let mode = if p.joined { Mode::Approve } else { p.mode };
    let mut sign = None;
    let then;
    match mode {
        _ if p.joined => {
            calls.push(call(
                n,
                n.registry,
                SeerAgentRegistry::setOperatorCall { newOp: n.operator },
            )?);
            then = "The operator key sends acceptOperator.".to_string();
        }
        Mode::Approve => {
            calls.push(call(
                n,
                n.token,
                IERC20::approveCall {
                    spender: n.registry,
                    amount: U256::from(p.amount),
                },
            )?);
            calls.push(call(
                n,
                n.registry,
                SeerAgentRegistry::joinCall {
                    amount: U96::from(p.amount),
                    agentId: p.agent_id,
                    uri: String::new(),
                },
            )?);
            calls.push(call(
                n,
                n.registry,
                SeerAgentRegistry::setOperatorCall { newOp: n.operator },
            )?);
            then = "The operator key sends acceptOperator.".into();
        }
        Mode::Permit2 => {
            if p.permit2_allowance < p.amount {
                calls.push(call(
                    n,
                    n.token,
                    IERC20::approveCall {
                        spender: n.permit2,
                        amount: U256::from(p.amount),
                    },
                )?);
            }
            sign = Some(permit2_message(n, p)?);
            then = "The operator key sends joinWithPermit2; it binds the operator in the same transaction.".into();
        }
        Mode::Auth => {
            sign = Some(auth_message(n, p)?);
            then = "The operator key sends joinWithAuthorization; it binds the operator in the same transaction.".into();
        }
        Mode::Stop => bail!("mode stop is not a join"),
    }
    if !p.operator_gas.is_zero() && mode != Mode::Auth {
        calls.push(decode(n, n.operator, p.operator_gas, &[])?);
    }
    Ok(OwnerPlan {
        mode,
        owner: p.owner,
        calls,
        expires: if sign.is_some() { p.deadline } else { 0 },
        sign,
        then,
        salt: p.salt,
        nonce: p.nonce,
    })
}

/// The owner's kill-switch plan: a RemoveOperator signature (anyone relays it),
/// or the removeOperator() transaction.
pub fn stop_plan(n: &Names, owner: Address, nonce: U256, deadline: u64) -> Result<OwnerPlan> {
    Ok(OwnerPlan {
        mode: Mode::Stop,
        owner,
        calls: vec![],
        sign: Some(remove_message(n, owner, nonce, deadline)?),
        then: format!(
            "Anyone sends removeOperatorBySig. Or the owner sends removeOperator() to {} itself.",
            n.registry
        ),
        expires: deadline,
        salt: B256::ZERO,
        nonce,
    })
}

/// Exact `cast send` commands for the owner. The CLI only prints them: it never
/// runs cast with the owner key and never reads its password.
pub fn cast_commands(rpc: &str, account: &str, calls: &[Call]) -> Vec<String> {
    let q = |s: &str| format!("'{}'", s.replace('\'', r"'\''"));
    calls
        .iter()
        .map(|c| {
            if c.sig.is_empty() {
                let wei =
                    U256::from_str_radix(c.value.trim_start_matches("0x"), 16).unwrap_or_default();
                format!(
                    "cast send --rpc-url {rpc} --account {} --value {wei} {}",
                    q(account),
                    c.to
                )
            } else {
                let args: Vec<String> = c.args.iter().map(|a| q(a.trim_matches('"'))).collect();
                format!(
                    "cast send --rpc-url {rpc} --account {} {} {} {}",
                    q(account),
                    c.to,
                    q(&c.sig),
                    args.join(" ")
                )
                .trim_end()
                .to_string()
            }
        })
        .collect()
}

// ------------------------------------------------------------------ signed blobs

/// A signed join from the page or the app, for the operator to relay.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SignedJoin {
    pub owner: Address,
    pub amount: u128,
    pub agent_id: U256,
    pub operator: Address,
    pub kind: Signed,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Signed {
    /// EIP-3009 (joinWithAuthorization).
    Auth {
        valid_after: U256,
        valid_before: U256,
        salt: B256,
        v: u8,
        r: B256,
        s: B256,
    },
    /// Permit2 (joinWithPermit2).
    Permit2 {
        nonce: U256,
        deadline: U256,
        sig: Bytes,
    },
}

fn num(v: &Value, what: &str) -> Result<U256> {
    match v {
        Value::String(s) => s.parse().with_context(|| format!("{what}: bad number")),
        Value::Number(n) => n
            .as_u64()
            .map(U256::from)
            .with_context(|| format!("{what}: bad number")),
        _ => bail!("{what} is missing"),
    }
}

fn text<'a>(v: &'a Value, what: &str) -> Result<&'a str> {
    v.as_str().with_context(|| format!("{what} is missing"))
}

/// Parses the blob the page or app shows:
/// `{owner, amount, agentId, operator, auth:{validAfter, validBefore, salt, v, r, s}}`
/// or `{owner, amount, agentId, operator, permit2:{nonce, deadline, signature}}`.
pub fn parse_signed(s: &str) -> Result<SignedJoin> {
    let v: Value = serde_json::from_str(s.trim()).context("the signed blob is not JSON")?;
    let amount = num(&v["amount"], "amount")?;
    ensure!(amount <= U256::from(U96::MAX), "amount is too large");
    let kind = if let Some(a) = v.get("auth") {
        // A huge v must give an error, not a panic (`to::<u64>` panics).
        let vv = u8::try_from(num(&a["v"], "auth.v")?)
            .map_err(|_| anyhow::anyhow!("auth.v must be 27 or 28"))?;
        let v8 = match vv {
            0 | 1 => vv + 27,
            27 | 28 => vv,
            _ => bail!("auth.v must be 27 or 28"),
        };
        Signed::Auth {
            valid_after: num(&a["validAfter"], "auth.validAfter")?,
            valid_before: num(&a["validBefore"], "auth.validBefore")?,
            salt: text(&a["salt"], "auth.salt")?.parse()?,
            v: v8,
            r: text(&a["r"], "auth.r")?.parse()?,
            s: text(&a["s"], "auth.s")?.parse()?,
        }
    } else if let Some(p) = v.get("permit2") {
        Signed::Permit2 {
            nonce: num(&p["nonce"], "permit2.nonce")?,
            deadline: num(&p["deadline"], "permit2.deadline")?,
            sig: text(&p["signature"], "permit2.signature")?.parse()?,
        }
    } else {
        bail!("the signed blob has no auth or permit2 part")
    };
    Ok(SignedJoin {
        owner: text(&v["owner"], "owner")?.parse()?,
        amount: amount.to::<u128>(),
        agent_id: num(&v["agentId"], "agentId")?,
        operator: text(&v["operator"], "operator")?.parse()?,
        kind,
    })
}

impl SignedJoin {
    /// The blob as the page shows it.
    pub fn to_json(&self) -> Value {
        let base = json!({ "owner": self.owner.to_string(), "amount": self.amount.to_string(),
            "agentId": self.agent_id.to_string(), "operator": self.operator.to_string() });
        let mut b = base;
        match &self.kind {
            Signed::Auth {
                valid_after,
                valid_before,
                salt,
                v,
                r,
                s,
            } => {
                b["auth"] = json!({ "validAfter": valid_after.to_string(), "validBefore": valid_before.to_string(),
                    "salt": salt.to_string(), "v": v, "r": r.to_string(), "s": s.to_string() });
            }
            Signed::Permit2 {
                nonce,
                deadline,
                sig,
            } => {
                b["permit2"] = json!({ "nonce": nonce.to_string(), "deadline": deadline.to_string(),
                    "signature": sig.to_string() });
            }
        }
        b
    }

    /// Checks an EIP-3009 signature off chain: it must recover to the owner on the
    /// token domain. (The chain checks it again.)
    pub fn check_auth(
        &self,
        n: &Names,
        token_name: &str,
        token_version: &str,
        now: u64,
    ) -> Result<()> {
        let Signed::Auth {
            valid_after,
            valid_before,
            salt,
            v,
            r,
            s,
        } = &self.kind
        else {
            bail!("not an EIP-3009 blob");
        };
        ensure!(
            self.operator == n.operator,
            "the blob names operator {}, not this key {}",
            self.operator,
            n.operator
        );
        ensure!(
            *valid_before > U256::from(now),
            "the signature expired at {valid_before}"
        );
        let nonce = hashes::join_nonce(
            n.registry,
            n.chain_id,
            self.owner,
            self.operator,
            self.agent_id,
            self.amount,
            *salt,
        );
        let msg = types::ReceiveWithAuthorization {
            from: self.owner,
            to: n.registry,
            value: U256::from(self.amount),
            validAfter: *valid_after,
            validBefore: *valid_before,
            nonce,
        };
        let d = msg.eip712_signing_hash(&hashes::token_domain(
            token_name,
            token_version,
            n.chain_id,
            n.token,
        ));
        let sig = Signature::from_scalars_and_parity(*r, *s, *v == 28);
        let who = sig
            .recover_address_from_prehash(&d)
            .context("the signature does not recover")?;
        ensure!(
            who == self.owner,
            "the signature is from {who}, not the owner {}",
            self.owner
        );
        Ok(())
    }

    /// The relay call data (joinWithAuthorization or joinWithPermit2).
    pub fn relay_data(&self) -> Bytes {
        match &self.kind {
            Signed::Auth {
                valid_after,
                valid_before,
                salt,
                v,
                r,
                s,
            } => SeerAgentRegistry::joinWithAuthorizationCall {
                owner: self.owner,
                amount: U96::from(self.amount),
                agentId: self.agent_id,
                operator: self.operator,
                auth: SeerAgentRegistry::Auth {
                    validAfter: *valid_after,
                    validBefore: *valid_before,
                    salt: *salt,
                    v: *v,
                    r: *r,
                    s: *s,
                },
            }
            .abi_encode()
            .into(),
            Signed::Permit2 {
                nonce,
                deadline,
                sig,
            } => SeerAgentRegistry::joinWithPermit2Call {
                owner: self.owner,
                amount: U96::from(self.amount),
                agentId: self.agent_id,
                operator: self.operator,
                nonce: *nonce,
                deadline: *deadline,
                sig: sig.clone(),
            }
            .abi_encode()
            .into(),
        }
    }
}

// ------------------------------------------------------------------ local page

/// The page served on 127.0.0.1.
pub const PAGE_HTML: &str = include_str!("join_page.html");

/// Builds the owner's plan for a connected address (the page asks for it).
pub type PlanFn =
    Arc<dyn Fn(Address) -> Pin<Box<dyn Future<Output = Result<Value>> + Send>> + Send + Sync>;

/// What a request may do.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Route {
    Page,
    Info,
    Plan(Address),
    Result,
    NotFound,
    BadHost,
    BadOrigin,
    BadType,
}

/// Decides what a request may do. The Host header must be 127.0.0.1:<port> or
/// localhost:<port> (no DNS rebinding), the path must start with the random
/// token, and a POST must be JSON from the page's own origin.
pub fn route(
    method: &str,
    target: &str,
    headers: &[(String, String)],
    port: u16,
    token: &str,
) -> Route {
    let h = |k: &str| {
        headers
            .iter()
            .find(|(n, _)| n.eq_ignore_ascii_case(k))
            .map(|(_, v)| v.trim())
    };
    let host = h("host").unwrap_or_default();
    if host != format!("127.0.0.1:{port}") && host != format!("localhost:{port}") {
        return Route::BadHost;
    }
    let (path, query) = target.split_once('?').unwrap_or((target, ""));
    let Some(rest) = path
        .strip_prefix('/')
        .and_then(|p| p.split_once('/'))
        .filter(|(t, _)| ct_eq(t.as_bytes(), token.as_bytes()))
        .map(|(_, r)| r)
    else {
        return Route::NotFound;
    };
    match (method, rest) {
        ("GET", "") => Route::Page,
        ("GET", "info") => Route::Info,
        ("GET", "plan") => {
            let owner = query
                .split('&')
                .find_map(|kv| kv.strip_prefix("owner="))
                .and_then(|a| a.parse::<Address>().ok());
            owner.map(Route::Plan).unwrap_or(Route::NotFound)
        }
        ("POST", "result") => {
            if let Some(o) = h("origin")
                && o != format!("http://127.0.0.1:{port}")
                && o != format!("http://localhost:{port}")
            {
                return Route::BadOrigin;
            }
            if !h("content-type").is_some_and(|c| c.starts_with("application/json")) {
                return Route::BadType;
            }
            Route::Result
        }
        _ => Route::NotFound,
    }
}

fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |x, (p, q)| x | (p ^ q)) == 0
}

/// A running local page. It stops when dropped.
pub struct Served {
    pub url: String,
    pub port: u16,
    /// What the page posted (owner, transactions, or a signed blob). Only hints:
    /// the CLI checks the chain.
    pub results: mpsc::UnboundedReceiver<Value>,
    task: tokio::task::JoinHandle<()>,
}

impl Drop for Served {
    fn drop(&mut self) {
        self.task.abort();
    }
}

fn token() -> String {
    hex::encode(crate::owner::random_b256().as_slice())[..32].to_string()
}

/// Serves the hand-off page on 127.0.0.1 with a random port and token.
pub async fn serve(info: Value, plan: PlanFn) -> Result<Served> {
    let l = TcpListener::bind("127.0.0.1:0").await?;
    let port = l.local_addr()?.port();
    let tok = token();
    let (tx, rx) = mpsc::unbounded_channel();
    let t2 = tok.clone();
    let task = tokio::spawn(async move {
        loop {
            let Ok((sock, peer)) = l.accept().await else {
                continue;
            };
            if !peer.ip().is_loopback() {
                continue;
            }
            let (tok, info, plan, tx) = (t2.clone(), info.clone(), plan.clone(), tx.clone());
            tokio::spawn(async move {
                let _ = tokio::time::timeout(
                    Duration::from_secs(30),
                    handle(sock, port, &tok, &info, &plan, &tx),
                )
                .await;
            });
        }
    });
    Ok(Served {
        url: format!("http://127.0.0.1:{port}/{tok}/"),
        port,
        results: rx,
        task,
    })
}

async fn handle(
    mut sock: tokio::net::TcpStream,
    port: u16,
    tok: &str,
    info: &Value,
    plan: &PlanFn,
    tx: &mpsc::UnboundedSender<Value>,
) -> Result<()> {
    let mut buf = Vec::with_capacity(4096);
    let mut chunk = [0u8; 4096];
    let head_end = loop {
        let n = sock.read(&mut chunk).await?;
        if n == 0 {
            return Ok(());
        }
        buf.extend_from_slice(&chunk[..n]);
        if let Some(i) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break i + 4;
        }
        if buf.len() > 16 * 1024 {
            return reply(&mut sock, 431, "text/plain", b"headers too large").await;
        }
    };
    let head = String::from_utf8_lossy(&buf[..head_end]).to_string();
    let mut lines = head.split("\r\n");
    let first = lines.next().unwrap_or_default();
    let mut parts = first.split(' ');
    let (method, target) = (
        parts.next().unwrap_or_default(),
        parts.next().unwrap_or_default(),
    );
    let headers: Vec<(String, String)> = lines
        .filter_map(|l| l.split_once(':'))
        .map(|(k, v)| (k.trim().to_string(), v.trim().to_string()))
        .collect();
    match route(method, target, &headers, port, tok) {
        Route::BadHost => reply(&mut sock, 421, "text/plain", b"wrong host").await,
        Route::BadOrigin => reply(&mut sock, 403, "text/plain", b"wrong origin").await,
        Route::BadType => reply(&mut sock, 415, "text/plain", b"send JSON").await,
        Route::NotFound => reply(&mut sock, 404, "text/plain", b"not found").await,
        Route::Page => {
            reply(
                &mut sock,
                200,
                "text/html; charset=utf-8",
                PAGE_HTML.as_bytes(),
            )
            .await
        }
        Route::Info => {
            reply(
                &mut sock,
                200,
                "application/json",
                info.to_string().as_bytes(),
            )
            .await
        }
        Route::Plan(owner) => match plan(owner).await {
            Ok(v) => reply(&mut sock, 200, "application/json", v.to_string().as_bytes()).await,
            Err(e) => {
                let v = json!({ "error": format!("{e:#}") });
                reply(&mut sock, 400, "application/json", v.to_string().as_bytes()).await
            }
        },
        Route::Result => {
            let len: usize = headers
                .iter()
                .find(|(k, _)| k.eq_ignore_ascii_case("content-length"))
                .and_then(|(_, v)| v.parse().ok())
                .unwrap_or(0);
            if len > 16 * 1024 {
                return reply(&mut sock, 413, "text/plain", b"too large").await;
            }
            let mut body = buf[head_end..].to_vec();
            while body.len() < len {
                let n = sock.read(&mut chunk).await?;
                if n == 0 {
                    break;
                }
                body.extend_from_slice(&chunk[..n]);
            }
            body.truncate(len);
            match serde_json::from_slice::<Value>(&body) {
                Ok(v) => {
                    let _ = tx.send(v);
                    reply(&mut sock, 200, "application/json", b"{\"ok\":true}").await
                }
                Err(_) => reply(&mut sock, 400, "text/plain", b"bad JSON").await,
            }
        }
    }
}

async fn reply(
    sock: &mut tokio::net::TcpStream,
    code: u16,
    ctype: &str,
    body: &[u8],
) -> Result<()> {
    let reason = match code {
        200 => "OK",
        400 => "Bad Request",
        403 => "Forbidden",
        404 => "Not Found",
        413 => "Payload Too Large",
        415 => "Unsupported Media Type",
        421 => "Misdirected Request",
        _ => "Error",
    };
    let head = format!(
        "HTTP/1.1 {code} {reason}\r\nContent-Type: {ctype}\r\nContent-Length: {}\r\n\
         Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nX-Frame-Options: DENY\r\n\
         X-Content-Type-Options: nosniff\r\n\
         Content-Security-Policy: default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; connect-src 'self'; frame-ancestors 'none'\r\n\
         Connection: close\r\n\r\n",
        body.len()
    );
    sock.write_all(head.as_bytes()).await?;
    sock.write_all(body).await?;
    sock.flush().await?;
    Ok(())
}

/// The plan as the page reads it.
pub fn plan_json(p: &OwnerPlan, chain_id: u64) -> Value {
    json!({ "chainId": chain_id, "mode": p.mode, "owner": p.owner.to_string(), "calls": p.calls,
            "sign": p.sign, "then": p.then, "expires": p.expires, "salt": p.salt.to_string(),
            "nonce": p.nonce.to_string() })
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloy::signers::{SignerSync, local::PrivateKeySigner};

    #[test]
    fn parse_signed_huge_v_is_an_error_not_a_panic() {
        let base = |v: &str| {
            format!(
                r#"{{"owner":"{o}","amount":"150000000","agentId":"0","operator":"{o2}","auth":{{"validAfter":"0","validBefore":"1","salt":"{z}","v":{v},"r":"{z}","s":"{z}"}}}}"#,
                o = Address::repeat_byte(1),
                o2 = Address::repeat_byte(2),
                z = B256::ZERO,
            )
        };
        for v in [
            "\"18446744073709551616\"",
            "\"340282366920938463463374607431768211456\"",
            "\"256\"",
            "29",
        ] {
            let e = parse_signed(&base(v)).unwrap_err();
            assert!(
                format!("{e:#}").contains("auth.v must be 27 or 28"),
                "{v}: {e:#}"
            );
        }
        assert!(parse_signed(&base("1")).is_ok());
        assert!(parse_signed(&base("\"28\"")).is_ok());
    }

    fn names() -> Names {
        Names {
            chain_id: 46630,
            registry: Address::repeat_byte(0x11),
            token: Address::repeat_byte(0x22),
            permit2: hashes::PERMIT2,
            operator: Address::repeat_byte(0x33),
            identity: Some(Address::repeat_byte(0x44)),
            foreign: false,
        }
    }

    fn params(mode: Mode) -> JoinParams {
        JoinParams {
            owner: Address::repeat_byte(0x55),
            amount: 150_000_000,
            agent_id: U256::ZERO,
            mode,
            mint: 0,
            permit2_allowance: 0,
            operator_gas: U256::ZERO,
            joined: false,
            deadline: 1_900_000_000,
            salt: B256::repeat_byte(9),
            nonce: U256::from(77),
            token_name: "Mock USDG".into(),
            token_version: "1".into(),
        }
    }

    #[test]
    fn link_exact_format() {
        let l = JoinLink {
            chain_id: 46630,
            op: "0x52908400098527886E0F7030069857D2E4169EE7"
                .parse()
                .unwrap(),
            amount: 150_000_000,
            agent_id: U256::ZERO,
            mode: Mode::Auth,
            owner: None,
        };
        assert_eq!(
            l.url(APP_URL),
            "https://app.seer.zone/join?v=1&chain=46630&op=0x52908400098527886E0F7030069857D2E4169EE7&amount=150000000&agentId=0&mode=auth"
        );
        let mut l2 = l.clone();
        l2.mode = Mode::Permit2;
        l2.agent_id = U256::from(12);
        l2.owner = Some(
            "0x8617E340B3D01FA5F11F306F4090FD50E238070D"
                .parse()
                .unwrap(),
        );
        let u = l2.url("https://app.seer.zone/");
        assert_eq!(
            u,
            "https://app.seer.zone/join?v=1&chain=46630&op=0x52908400098527886E0F7030069857D2E4169EE7&amount=150000000&agentId=12&mode=permit2&owner=0x8617E340B3D01FA5F11F306F4090FD50E238070D"
        );
        assert_eq!(JoinLink::parse(&u).unwrap(), l2);
        assert_eq!(JoinLink::parse(&l.url(APP_URL)).unwrap(), l);
        assert!(JoinLink::parse("https://app.seer.zone/x?v=1").is_err());
        assert!(qr(&u).unwrap().lines().count() > 10);
    }

    #[test]
    fn foreign_manifest_words_never_say_seer_registry() {
        let mut n = names();
        n.foreign = true;
        let plan = join_plan(&n, &params(Mode::Approve)).unwrap();
        let words: Vec<&str> = plan.calls.iter().map(|c| c.words.as_str()).collect();
        assert!(!words.is_empty());
        for w in &words {
            assert!(!w.contains("Seer agent registry"), "{w}");
            assert!(!w.contains("the USDG token"), "{w}");
        }
        assert!(words.iter().any(|w| w.contains("NOT checked as Seer")));
        let a = join_plan(&n, &params(Mode::Auth)).unwrap();
        assert!(!a.sign.unwrap().words.contains("Seer agent registry"));
    }

    #[test]
    fn approve_plan_decodes() {
        let n = names();
        let mut p = params(Mode::Approve);
        p.mint = 150_000_000;
        p.operator_gas = U256::from(3_000_000_000_000_000u64);
        let plan = join_plan(&n, &p).unwrap();
        let f: Vec<&str> = plan.calls.iter().map(|c| c.function.as_str()).collect();
        assert_eq!(f, ["mint", "approve", "join", "setOperator", "send ETH"]);
        assert!(plan.calls[1].words.contains("exactly 150 USDG"));
        assert!(plan.calls[1].words.contains("Seer agent registry"));
        assert!(plan.calls[2].words.contains("Stake 150 USDG"));
        assert!(plan.calls[3].words.contains("cannot move"));
        assert_eq!(
            plan.calls[4].words.split(" to ").next(),
            Some("Send 0.003 ETH")
        );
        assert!(plan.sign.is_none());
        // Every call decodes again from its raw bytes to the same words.
        for c in &plan.calls {
            let v = U256::from_str_radix(c.value.trim_start_matches("0x"), 16).unwrap();
            assert_eq!(&decode(&n, c.to, v, &c.data).unwrap(), c);
        }
        let cmds = cast_commands("https://rpc", "owner1", &plan.calls);
        assert_eq!(
            cmds[1],
            format!(
                "cast send --rpc-url https://rpc --account 'owner1' {} 'approve(address,uint256)' '{}' '150000000'",
                n.token, n.registry
            )
        );
        assert_eq!(
            cmds[2],
            format!(
                "cast send --rpc-url https://rpc --account 'owner1' {} 'join(uint96,uint256,string)' '150000000' '0' ''",
                n.registry
            )
        );
        assert_eq!(
            cmds[4],
            format!(
                "cast send --rpc-url https://rpc --account 'owner1' --value 3000000000000000 {}",
                n.operator
            )
        );
    }

    #[test]
    fn unknown_and_unlimited_refused() {
        let n = names();
        let max = IERC20::approveCall {
            spender: n.registry,
            amount: U256::MAX,
        }
        .abi_encode();
        assert!(decode(&n, n.token, U256::ZERO, &max).is_err());
        let other = IERC20::approveCall {
            spender: Address::repeat_byte(0x99),
            amount: U256::from(1),
        }
        .abi_encode();
        assert!(decode(&n, n.token, U256::ZERO, &other).is_err());
        assert!(decode(&n, n.registry, U256::ZERO, &[1, 2, 3, 4]).is_err());
        // A registry call sent to the token is not decoded as one.
        let j = SeerAgentRegistry::removeOperatorCall {}.abi_encode();
        assert!(decode(&n, n.token, U256::ZERO, &j).is_err());
    }

    #[test]
    fn joined_owner_only_binds() {
        let n = names();
        let mut p = params(Mode::Auth);
        p.joined = true;
        let plan = join_plan(&n, &p).unwrap();
        assert_eq!(plan.mode, Mode::Approve);
        assert_eq!(plan.calls.len(), 1);
        assert_eq!(plan.calls[0].function, "setOperator");
    }

    #[test]
    fn permit2_plan_exact_approve() {
        let n = names();
        let plan = join_plan(&n, &params(Mode::Permit2)).unwrap();
        assert_eq!(plan.calls.len(), 1);
        assert_eq!(plan.calls[0].args[1], "150000000");
        assert!(plan.calls[0].words.contains("Permit2"));
        let s = plan.sign.unwrap();
        assert_eq!(s.typed_data["domain"]["name"], "Permit2");
        assert!(s.typed_data["domain"].get("version").is_none());
        assert_eq!(s.typed_data["message"]["witness"]["amount"], "150000000");
        let mut p = params(Mode::Permit2);
        p.permit2_allowance = 150_000_000;
        assert!(join_plan(&n, &p).unwrap().calls.is_empty());
    }

    #[test]
    fn auth_sign_check_and_relay() {
        let n = names();
        let key = PrivateKeySigner::random();
        let mut p = params(Mode::Auth);
        p.owner = key.address();
        let plan = join_plan(&n, &p).unwrap();
        assert!(plan.calls.is_empty());
        let s = plan.sign.unwrap();
        assert_eq!(s.typed_data["domain"]["name"], "Mock USDG");
        assert_eq!(s.typed_data["domain"]["chainId"], 46630);
        let sig = key.sign_hash_sync(&s.digest).unwrap();
        let blob = json!({ "owner": key.address().to_string(), "amount": "150000000", "agentId": 0,
            "operator": n.operator.to_string(),
            "auth": { "validAfter": "0", "validBefore": p.deadline, "salt": p.salt.to_string(),
                      "v": 27 + sig.v() as u8, "r": B256::from(sig.r()).to_string(),
                      "s": B256::from(sig.s()).to_string() } });
        let sj = parse_signed(&blob.to_string()).unwrap();
        sj.check_auth(&n, "Mock USDG", "1", 1_800_000_000).unwrap();
        assert_eq!(parse_signed(&sj.to_json().to_string()).unwrap(), sj);
        // The wrong domain name, a late time, or another operator fail.
        assert!(
            sj.check_auth(&n, "Global Dollar", "1", 1_800_000_000)
                .is_err()
        );
        assert!(sj.check_auth(&n, "Mock USDG", "1", 1_900_000_001).is_err());
        let mut n2 = n.clone();
        n2.operator = Address::repeat_byte(0x66);
        assert!(sj.check_auth(&n2, "Mock USDG", "1", 1_800_000_000).is_err());
        let d = sj.relay_data();
        let c = SeerAgentRegistry::joinWithAuthorizationCall::abi_decode(&d).unwrap();
        assert_eq!(c.owner, key.address());
        assert_eq!(c.operator, n.operator);
        assert_eq!(c.auth.salt, p.salt);
    }

    #[test]
    fn stop_message() {
        let n = names();
        let key = PrivateKeySigner::random();
        let plan = stop_plan(&n, key.address(), U256::from(3), 1_900_000_000).unwrap();
        let s = plan.sign.unwrap();
        assert_eq!(s.typed_data["primaryType"], "RemoveOperator");
        assert_eq!(s.typed_data["domain"]["name"], "SeerAgentRegistry");
        assert_eq!(s.typed_data["message"]["nonce"], "3");
        assert_eq!(plan.mode, Mode::Stop);
    }

    fn hdr(host: &str) -> Vec<(String, String)> {
        vec![("Host".into(), host.into())]
    }

    #[test]
    fn route_checks_host_token_origin() {
        let t = "abcd";
        let ok = hdr("127.0.0.1:5000");
        assert_eq!(route("GET", "/abcd/", &ok, 5000, t), Route::Page);
        assert_eq!(
            route("GET", "/abcd/", &hdr("localhost:5000"), 5000, t),
            Route::Page
        );
        assert_eq!(route("GET", "/abcd/info", &ok, 5000, t), Route::Info);
        assert_eq!(route("GET", "/abcx/", &ok, 5000, t), Route::NotFound);
        assert_eq!(route("GET", "/abc/", &ok, 5000, t), Route::NotFound);
        assert_eq!(route("GET", "/", &ok, 5000, t), Route::NotFound);
        assert_eq!(
            route("GET", "/abcd/", &hdr("evil.example:5000"), 5000, t),
            Route::BadHost
        );
        assert_eq!(
            route("GET", "/abcd/", &hdr("127.0.0.1:5001"), 5000, t),
            Route::BadHost
        );
        assert_eq!(route("GET", "/abcd/", &[], 5000, t), Route::BadHost);
        let o = Address::repeat_byte(1);
        assert_eq!(
            route("GET", &format!("/abcd/plan?owner={o}"), &ok, 5000, t),
            Route::Plan(o)
        );
        let mut post = ok.clone();
        post.push(("Content-Type".into(), "application/json".into()));
        assert_eq!(route("POST", "/abcd/result", &post, 5000, t), Route::Result);
        assert_eq!(route("POST", "/abcd/result", &ok, 5000, t), Route::BadType);
        let mut evil = post.clone();
        evil.push(("Origin".into(), "https://evil.example".into()));
        assert_eq!(
            route("POST", "/abcd/result", &evil, 5000, t),
            Route::BadOrigin
        );
        assert_eq!(route("GET", "/abcd/result", &ok, 5000, t), Route::NotFound);
    }

    async fn raw(port: u16, req: String) -> String {
        let mut s = tokio::net::TcpStream::connect(("127.0.0.1", port))
            .await
            .unwrap();
        s.write_all(req.as_bytes()).await.unwrap();
        let mut out = String::new();
        s.read_to_string(&mut out).await.unwrap();
        out
    }

    #[tokio::test]
    async fn local_page_server() {
        let plan: PlanFn =
            Arc::new(|o: Address| Box::pin(async move { Ok(json!({ "owner": o.to_string() })) }));
        let mut sv = serve(json!({ "mode": "auth" }), plan).await.unwrap();
        let port = sv.port;
        let path = sv
            .url
            .trim_start_matches(&format!("http://127.0.0.1:{port}"))
            .to_string();
        assert_eq!(path.len(), 34);
        let r = raw(
            port,
            format!("GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n"),
        )
        .await;
        assert!(r.starts_with("HTTP/1.1 200"), "{r}");
        assert!(r.contains("eip6963:requestProvider"));
        assert!(r.contains("Content-Security-Policy"));
        let r = raw(
            port,
            format!("GET {path} HTTP/1.1\r\nHost: attacker.test:{port}\r\n\r\n"),
        )
        .await;
        assert!(r.starts_with("HTTP/1.1 421"), "{r}");
        let r = raw(
            port,
            format!("GET /wrongtoken/ HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n"),
        )
        .await;
        assert!(r.starts_with("HTTP/1.1 404"), "{r}");
        let o = Address::repeat_byte(2);
        let r = raw(
            port,
            format!("GET {path}plan?owner={o} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n"),
        )
        .await;
        assert!(r.contains(&o.to_string()), "{r}");
        let body = r#"{"kind":"txs","txs":[]}"#;
        let r = raw(
            port,
            format!(
                "POST {path}result HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nOrigin: http://127.0.0.1:{port}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
                body.len()
            ),
        )
        .await;
        assert!(r.starts_with("HTTP/1.1 200"), "{r}");
        let got = sv.results.recv().await.unwrap();
        assert_eq!(got["kind"], "txs");
        let r = raw(
            port,
            format!(
                "POST {path}result HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\n{{}}"
            ),
        )
        .await;
        assert!(r.starts_with("HTTP/1.1 415"), "{r}");
    }
}
