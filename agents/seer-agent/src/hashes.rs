//! Hash rules that must match the contracts byte for byte. Fixed vectors are in
//! tests/parity.rs and contracts/test/net/SeerAgentParity.t.sol.

use alloy::dyn_abi::TypedData;
use alloy::primitives::{Address, B256, U256, address, keccak256};
use alloy::sol_types::{Eip712Domain, SolStruct, SolValue, eip712_domain};
use serde::Serialize;

/// Uniswap Permit2 (same address on every chain).
pub const PERMIT2: Address = address!("0x000000000022D473030F116dDEE9F6B43aC78BA3");
/// Real USDG EIP-712 domain name and version. Hard-coded on purpose (do not read
/// eip712Domain() from the token).
pub const USDG_NAME: &str = "Global Dollar";
pub const USDG_VERSION: &str = "1";

/// Network outcomes (ISeerNet.Outcome).
pub const YES: u8 = 1;
pub const NO: u8 = 2;
pub const INVALID: u8 = 3;
pub const TOO_EARLY: u8 = 4;

/// Name of an outcome code.
pub fn outcome_name(o: u8) -> &'static str {
    match o {
        YES => "YES",
        NO => "NO",
        INVALID => "INVALID",
        TOO_EARLY => "TOO_EARLY",
        _ => "NONE",
    }
}

/// Code of an outcome name.
pub fn outcome_code(s: &str) -> Option<u8> {
    match s.trim().to_ascii_uppercase().as_str() {
        "YES" => Some(YES),
        "NO" => Some(NO),
        "INVALID" => Some(INVALID),
        "TOO_EARLY" | "TOO EARLY" => Some(TOO_EARLY),
        _ => None,
    }
}

/// SeerNetVotes commit hash:
/// keccak256(abi.encode(owner, votes, chainid, market, questionHash,
/// clarificationsRoot, outcome, evidenceHash, salt)).
#[allow(clippy::too_many_arguments)]
pub fn commit_hash(
    owner: Address,
    votes: Address,
    chain_id: u64,
    market: Address,
    question_hash: B256,
    clarifications_root: B256,
    outcome: u8,
    evidence_hash: B256,
    salt: B256,
) -> B256 {
    keccak256(
        (
            owner,
            votes,
            U256::from(chain_id),
            market,
            question_hash,
            clarifications_root,
            U256::from(outcome),
            evidence_hash,
            salt,
        )
            .abi_encode(),
    )
}

/// SeerAgentRegistry.joinNonce.
pub fn join_nonce(
    registry: Address,
    chain_id: u64,
    owner: Address,
    operator: Address,
    agent_id: U256,
    amount: u128,
    salt: B256,
) -> B256 {
    keccak256(
        (
            keccak256("SeerJoin"),
            registry,
            U256::from(chain_id),
            owner,
            operator,
            agent_id,
            U256::from(amount),
            salt,
        )
            .abi_encode(),
    )
}

/// SeerAgentRegistry.topUpNonce.
pub fn top_up_nonce(
    registry: Address,
    chain_id: u64,
    owner: Address,
    amount: u128,
    salt: B256,
) -> B256 {
    keccak256(
        (
            keccak256("SeerTopUp"),
            registry,
            U256::from(chain_id),
            owner,
            U256::from(amount),
            salt,
        )
            .abi_encode(),
    )
}

pub mod types {
    //! EIP-712 types the cold owner signs.
    use alloy::sol;
    use serde::{Deserialize, Serialize};

    sol! {
        #[derive(Debug, Serialize, Deserialize)]
        struct ReceiveWithAuthorization {
            address from;
            address to;
            uint256 value;
            uint256 validAfter;
            uint256 validBefore;
            bytes32 nonce;
        }

        #[derive(Debug, Serialize, Deserialize)]
        struct SetOperator {
            address owner;
            address operator;
            uint256 nonce;
            uint256 deadline;
        }

        #[derive(Debug, Serialize, Deserialize)]
        struct RemoveOperator {
            address owner;
            uint256 nonce;
            uint256 deadline;
        }
    }

    pub mod stake {
        //! Permit2 transfer with the SeerStake witness (join).
        use super::*;
        sol! {
            #[derive(Debug, Serialize, Deserialize)]
            struct TokenPermissions { address token; uint256 amount; }
            #[derive(Debug, Serialize, Deserialize)]
            struct SeerStake { address operator; uint256 agentId; uint256 amount; }
            #[derive(Debug, Serialize, Deserialize)]
            struct PermitWitnessTransferFrom {
                TokenPermissions permitted;
                address spender;
                uint256 nonce;
                uint256 deadline;
                SeerStake witness;
            }
        }
    }

    pub mod top_up {
        //! Permit2 transfer with the SeerTopUp witness.
        use super::*;
        sol! {
            #[derive(Debug, Serialize, Deserialize)]
            struct TokenPermissions { address token; uint256 amount; }
            #[derive(Debug, Serialize, Deserialize)]
            struct SeerTopUp { uint256 amount; }
            #[derive(Debug, Serialize, Deserialize)]
            struct PermitWitnessTransferFrom {
                TokenPermissions permitted;
                address spender;
                uint256 nonce;
                uint256 deadline;
                SeerTopUp witness;
            }
        }
    }
}

/// USDG domain (EIP-3009).
pub fn usdg_domain(chain_id: u64, token: Address) -> Eip712Domain {
    eip712_domain! {
        name: USDG_NAME,
        version: USDG_VERSION,
        chain_id: chain_id,
        verifying_contract: token,
    }
}

/// EIP-712 names of the stake tokens the setup wizard knows: real USDG and the
/// testnet Mock USDG. The wizard takes one only if the domain separator it gives
/// equals the token's own DOMAIN_SEPARATOR().
pub const TOKEN_NAMES: [&str; 2] = [USDG_NAME, "Mock USDG"];

/// A token domain with a given name and version (EIP-3009, EIP-2612).
pub fn token_domain(name: &str, version: &str, chain_id: u64, token: Address) -> Eip712Domain {
    Eip712Domain::new(
        Some(name.to_string().into()),
        Some(version.to_string().into()),
        Some(U256::from(chain_id)),
        Some(token),
        None,
    )
}

/// Permit2 domain (no version).
pub fn permit2_domain(chain_id: u64) -> Eip712Domain {
    eip712_domain! {
        name: "Permit2",
        chain_id: chain_id,
        verifying_contract: PERMIT2,
    }
}

/// SeerAgentRegistry domain (owner signatures).
pub fn registry_domain(chain_id: u64, registry: Address) -> Eip712Domain {
    eip712_domain! {
        name: "SeerAgentRegistry",
        version: "1",
        chain_id: chain_id,
        verifying_contract: registry,
    }
}

/// A message for the owner to sign: eth_signTypedData_v4 JSON and its digest.
#[derive(Debug, Serialize)]
pub struct ToSign {
    #[serde(rename = "typedData")]
    pub typed_data: serde_json::Value,
    pub digest: B256,
}

/// Builds the typed data JSON and the digest for any of the types above.
pub fn to_sign<S: SolStruct + Serialize>(msg: &S, domain: &Eip712Domain) -> ToSign {
    let digest = msg.eip712_signing_hash(domain);
    let td = TypedData::from_struct(msg, Some(domain.clone()));
    debug_assert_eq!(td.eip712_signing_hash().ok(), Some(digest));
    ToSign {
        typed_data: serde_json::to_value(&td).unwrap_or(serde_json::Value::Null),
        digest,
    }
}
