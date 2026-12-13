//! Stake and operator steps for the cold owner. The agent never holds the owner
//! key. It prints the transaction (to, data) or the EIP-712 message for the owner
//! to sign in its own wallet. A signed message can then be relayed by the
//! operator key (`... relay`), which pays the gas.

use crate::abi::{IERC20, SeerAgentRegistry};
use crate::config::Config;
use crate::hashes::{self, ToSign, types};
use alloy::primitives::{Address, B256, Bytes, Signature, U256, aliases::U96};
use alloy::sol_types::SolCall;
use anyhow::{Context, Result, bail};
use serde_json::{Value, json};

/// How the owner pays the stake.
#[derive(Debug, Clone, Copy, PartialEq, Eq, clap::ValueEnum)]
pub enum Via {
    /// Owner transactions: approve, then join (and setOperator) or topUp. Works with any token.
    Approve,
    /// One EIP-3009 signature (real USDG only). A relayer sends it.
    #[value(name = "3009")]
    Eip3009,
    /// One Permit2 signature (any token; the owner approves Permit2 once).
    Permit2,
}

fn tx(to: Address, data: Vec<u8>, function: &str, note: &str) -> Value {
    json!({ "kind": "tx", "who": "owner", "to": to, "function": function,
            "data": Bytes::from(data), "value": "0", "note": note })
}

fn sign(what: &str, s: &ToSign, relay: String) -> Value {
    json!({ "kind": "sign", "who": "owner", "what": what, "digest": s.digest,
            "typedData": s.typed_data, "then": relay })
}

/// Random 32 bytes (salt or Permit2 nonce).
pub fn random_b256() -> B256 {
    use rand::RngCore;
    let mut b = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut b);
    B256::from(b)
}

/// Parameters of a stake step.
#[derive(Debug, Clone)]
pub struct Stake {
    pub owner: Address,
    pub operator: Address,
    pub amount: u128,
    pub agent_id: U256,
    /// 3009: validBefore. Permit2: deadline.
    pub deadline: u64,
    /// 3009 salt.
    pub salt: B256,
    /// Permit2 nonce.
    pub nonce: U256,
}

/// The owner's steps to join (and bind the operator in the same step for the
/// signed paths).
pub fn join_plan(cfg: &Config, s: &Stake, via: Via) -> Result<Value> {
    let amt = U96::from(s.amount);
    let steps = match via {
        Via::Approve => vec![
            tx(
                cfg.token,
                IERC20::approveCall {
                    spender: cfg.registry,
                    amount: U256::from(s.amount),
                }
                .abi_encode(),
                "approve",
                "token: let the registry take the stake",
            ),
            tx(
                cfg.registry,
                SeerAgentRegistry::joinCall {
                    amount: amt,
                    agentId: s.agent_id,
                    uri: String::new(),
                }
                .abi_encode(),
                "join",
                "registry: join with the stake",
            ),
            tx(
                cfg.registry,
                SeerAgentRegistry::setOperatorCall { newOp: s.operator }.abi_encode(),
                "setOperator",
                "registry: propose the operator; then run `seer-agent accept-operator`",
            ),
        ],
        Via::Eip3009 => {
            let nonce = hashes::join_nonce(
                cfg.registry,
                cfg.chain_id,
                s.owner,
                s.operator,
                s.agent_id,
                s.amount,
                s.salt,
            );
            let msg = types::ReceiveWithAuthorization {
                from: s.owner,
                to: cfg.registry,
                value: U256::from(s.amount),
                validAfter: U256::ZERO,
                validBefore: U256::from(s.deadline),
                nonce,
            };
            let ts = hashes::to_sign(&msg, &hashes::usdg_domain(cfg.chain_id, cfg.token));
            vec![sign(
                "USDG ReceiveWithAuthorization (join; the nonce binds operator, agentId, amount)",
                &ts,
                format!(
                    "seer-agent join-relay --via 3009 --owner {} --amount {} --agent-id {} --salt {} --deadline {} --sig <signature>",
                    s.owner,
                    crate::util::fmt_units6(s.amount),
                    s.agent_id,
                    s.salt,
                    s.deadline
                ),
            )]
        }
        Via::Permit2 => {
            let msg = types::stake::PermitWitnessTransferFrom {
                permitted: types::stake::TokenPermissions {
                    token: cfg.token,
                    amount: U256::from(s.amount),
                },
                spender: cfg.registry,
                nonce: s.nonce,
                deadline: U256::from(s.deadline),
                witness: types::stake::SeerStake {
                    operator: s.operator,
                    agentId: s.agent_id,
                    amount: U256::from(s.amount),
                },
            };
            let ts = hashes::to_sign(&msg, &hashes::permit2_domain(cfg.chain_id));
            vec![
                tx(
                    cfg.token,
                    IERC20::approveCall {
                        spender: hashes::PERMIT2,
                        amount: U256::from(s.amount),
                    }
                    .abi_encode(),
                    "approve",
                    "token: let Permit2 take exactly this amount (skip if its allowance is enough)",
                ),
                sign(
                    "Permit2 PermitWitnessTransferFrom with SeerStake witness",
                    &ts,
                    format!(
                        "seer-agent join-relay --via permit2 --owner {} --amount {} --agent-id {} --nonce {} --deadline {} --sig <signature>",
                        s.owner,
                        crate::util::fmt_units6(s.amount),
                        s.agent_id,
                        s.nonce,
                        s.deadline
                    ),
                ),
            ]
        }
    };
    Ok(
        json!({ "action": "join", "chainId": cfg.chain_id, "registry": cfg.registry, "owner": s.owner,
               "operator": s.operator, "amount": s.amount.to_string(), "steps": steps }),
    )
}

/// The owner's steps to add stake.
pub fn top_up_plan(cfg: &Config, s: &Stake, via: Via) -> Result<Value> {
    let amt = U96::from(s.amount);
    let steps = match via {
        Via::Approve => vec![
            tx(
                cfg.token,
                IERC20::approveCall {
                    spender: cfg.registry,
                    amount: U256::from(s.amount),
                }
                .abi_encode(),
                "approve",
                "token",
            ),
            tx(
                cfg.registry,
                SeerAgentRegistry::topUpCall { amount: amt }.abi_encode(),
                "topUp",
                "registry",
            ),
        ],
        Via::Eip3009 => {
            let nonce = hashes::top_up_nonce(cfg.registry, cfg.chain_id, s.owner, s.amount, s.salt);
            let msg = types::ReceiveWithAuthorization {
                from: s.owner,
                to: cfg.registry,
                value: U256::from(s.amount),
                validAfter: U256::ZERO,
                validBefore: U256::from(s.deadline),
                nonce,
            };
            let ts = hashes::to_sign(&msg, &hashes::usdg_domain(cfg.chain_id, cfg.token));
            vec![sign(
                "USDG ReceiveWithAuthorization (top-up)",
                &ts,
                format!(
                    "seer-agent top-up-relay --via 3009 --owner {} --amount {} --salt {} --deadline {} --sig <signature>",
                    s.owner,
                    crate::util::fmt_units6(s.amount),
                    s.salt,
                    s.deadline
                ),
            )]
        }
        Via::Permit2 => {
            let msg = types::top_up::PermitWitnessTransferFrom {
                permitted: types::top_up::TokenPermissions {
                    token: cfg.token,
                    amount: U256::from(s.amount),
                },
                spender: cfg.registry,
                nonce: s.nonce,
                deadline: U256::from(s.deadline),
                witness: types::top_up::SeerTopUp {
                    amount: U256::from(s.amount),
                },
            };
            let ts = hashes::to_sign(&msg, &hashes::permit2_domain(cfg.chain_id));
            vec![sign(
                "Permit2 PermitWitnessTransferFrom with SeerTopUp witness",
                &ts,
                format!(
                    "seer-agent top-up-relay --via permit2 --owner {} --amount {} --nonce {} --deadline {} --sig <signature>",
                    s.owner,
                    crate::util::fmt_units6(s.amount),
                    s.nonce,
                    s.deadline
                ),
            )]
        }
    };
    Ok(
        json!({ "action": "top-up", "chainId": cfg.chain_id, "owner": s.owner, "amount": s.amount.to_string(), "steps": steps }),
    )
}

/// requestExit, then (after UNBOND) withdraw.
pub fn exit_plan(cfg: &Config) -> Value {
    json!({ "action": "exit", "steps": [
        tx(cfg.registry, SeerAgentRegistry::requestExitCall {}.abi_encode(), "requestExit",
           "registry: stop taking votes; withdraw after the unbond time"),
    ]})
}

/// withdraw (after exit), or withdrawFree(amount) while active.
pub fn withdraw_plan(cfg: &Config, free: Option<u128>) -> Value {
    let step = match free {
        Some(a) => tx(
            cfg.registry,
            SeerAgentRegistry::withdrawFreeCall {
                amount: U96::from(a),
            }
            .abi_encode(),
            "withdrawFree",
            "registry: take out stake above MIN_STAKE + locks",
        ),
        None => tx(
            cfg.registry,
            SeerAgentRegistry::withdrawCall {}.abi_encode(),
            "withdraw",
            "registry: take out all stake after the unbond time",
        ),
    };
    json!({ "action": "withdraw", "steps": [step] })
}

/// SetOperator message for the owner (nonce from registry.nonces(owner)).
pub fn set_operator_plan(
    cfg: &Config,
    owner: Address,
    operator: Address,
    nonce: U256,
    deadline: u64,
) -> Value {
    let msg = types::SetOperator {
        owner,
        operator,
        nonce,
        deadline: U256::from(deadline),
    };
    let ts = hashes::to_sign(&msg, &hashes::registry_domain(cfg.chain_id, cfg.registry));
    json!({ "action": "set-operator", "steps": [
        sign("SeerAgentRegistry SetOperator", &ts,
             format!("seer-agent set-operator-relay --owner {owner} --deadline {deadline} --sig <signature>")),
        tx(cfg.registry, SeerAgentRegistry::setOperatorCall { newOp: operator }.abi_encode(), "setOperator",
           "or: send this from the owner, then run `seer-agent accept-operator`"),
    ]})
}

/// RemoveOperator message (for a lost or stolen operator key).
pub fn remove_operator_plan(cfg: &Config, owner: Address, nonce: U256, deadline: u64) -> Value {
    let msg = types::RemoveOperator {
        owner,
        nonce,
        deadline: U256::from(deadline),
    };
    let ts = hashes::to_sign(&msg, &hashes::registry_domain(cfg.chain_id, cfg.registry));
    json!({ "action": "remove-operator", "steps": [
        sign("SeerAgentRegistry RemoveOperator (anyone can send it: registry.removeOperatorBySig)", &ts, String::new()),
        tx(cfg.registry, SeerAgentRegistry::removeOperatorCall {}.abi_encode(), "removeOperator", "or: send this from the owner"),
    ]})
}

/// Parses a 65-byte signature into (v, r, s) with v = 27 or 28.
pub fn split_sig(hex_sig: &str) -> Result<(u8, B256, B256)> {
    let b = hex::decode(hex_sig.trim_start_matches("0x")).context("signature is not hex")?;
    if b.len() != 65 {
        bail!("an EIP-3009 signature must be 65 bytes (an EOA); use Permit2 for a contract wallet");
    }
    let sig = Signature::try_from(&b[..]).context("bad signature")?;
    Ok((27 + sig.v() as u8, sig.r().into(), sig.s().into()))
}

/// joinWithAuthorization call data (EIP-3009).
pub fn join_3009_call(
    s: &Stake,
    sig: &str,
) -> Result<SeerAgentRegistry::joinWithAuthorizationCall> {
    let (v, r, ss) = split_sig(sig)?;
    Ok(SeerAgentRegistry::joinWithAuthorizationCall {
        owner: s.owner,
        amount: U96::from(s.amount),
        agentId: s.agent_id,
        operator: s.operator,
        auth: SeerAgentRegistry::Auth {
            validAfter: U256::ZERO,
            validBefore: U256::from(s.deadline),
            salt: s.salt,
            v,
            r,
            s: ss,
        },
    })
}

pub fn join_permit2_call(s: &Stake, sig: &str) -> Result<SeerAgentRegistry::joinWithPermit2Call> {
    Ok(SeerAgentRegistry::joinWithPermit2Call {
        owner: s.owner,
        amount: U96::from(s.amount),
        agentId: s.agent_id,
        operator: s.operator,
        nonce: s.nonce,
        deadline: U256::from(s.deadline),
        sig: Bytes::from(
            hex::decode(sig.trim_start_matches("0x")).context("signature is not hex")?,
        ),
    })
}

pub fn top_up_3009_call(
    s: &Stake,
    sig: &str,
) -> Result<SeerAgentRegistry::topUpWithAuthorizationCall> {
    let (v, r, ss) = split_sig(sig)?;
    Ok(SeerAgentRegistry::topUpWithAuthorizationCall {
        owner: s.owner,
        amount: U96::from(s.amount),
        auth: SeerAgentRegistry::Auth {
            validAfter: U256::ZERO,
            validBefore: U256::from(s.deadline),
            salt: s.salt,
            v,
            r,
            s: ss,
        },
    })
}

pub fn top_up_permit2_call(
    s: &Stake,
    sig: &str,
) -> Result<SeerAgentRegistry::topUpWithPermit2Call> {
    Ok(SeerAgentRegistry::topUpWithPermit2Call {
        owner: s.owner,
        amount: U96::from(s.amount),
        nonce: s.nonce,
        deadline: U256::from(s.deadline),
        sig: Bytes::from(
            hex::decode(sig.trim_start_matches("0x")).context("signature is not hex")?,
        ),
    })
}
