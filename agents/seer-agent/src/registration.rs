//! ERC-8004 registration file (registration-v1). The owner uploads it (IPFS or a
//! web URL) and calls register(uri) on the Identity registry with its own wallet.

use crate::abi::IIdentityRegistry;
use alloy::primitives::{Address, Bytes, U256};
use alloy::sol_types::SolCall;
use serde_json::{Value, json};

/// MCP protocol version (the current spec at modelcontextprotocol.io/specification).
pub const MCP_PROTOCOL_VERSION: &str = "2026-07-28";

/// ERC-8004 Identity registry on Robinhood Chain testnet.
pub const IDENTITY_46630: &str = "0x8004A818BFB912233c491871b3d84c89A494BD9e";

pub fn registration(
    name: &str,
    chain_id: u64,
    registry: Address,
    identity: &str,
    web: Option<&str>,
) -> Value {
    let mut services = vec![];
    if let Some(w) = web {
        services.push(json!({ "name": "web", "endpoint": w }));
    }
    services.push(json!({ "name": "seer", "endpoint": format!("eip155:{chain_id}:{registry}"), "version": "net-1" }));
    services.push(
        json!({ "name": "MCP", "endpoint": "https://app.seer.zone/mcp", "version": MCP_PROTOCOL_VERSION }),
    );
    json!({
        "type": "https://eips.ethereum.org/EIPS/eip-8004#registration-v1",
        "name": name,
        "description": "Seer resolver agent. Votes with commit-reveal on SeerNetAdjudicator.",
        "services": services,
        "x402Support": false,
        "active": true,
        "registrations": [
            { "agentId": 0, "agentRegistry": format!("eip155:{chain_id}:{identity}") }
        ],
        "supportedTrust": ["reputation", "crypto-economic"]
    })
}

/// Owner call: setMetadata(agentId, "seer.operator", abi.encodePacked(operator)).
/// Never approve the operator as an ERC-721 operator: that would let the hot key
/// move the identity NFT.
pub fn operator_metadata_call(agent_id: U256, operator: Address) -> Bytes {
    IIdentityRegistry::setMetadataCall {
        agentId: agent_id,
        metadataKey: "seer.operator".into(),
        metadataValue: Bytes::copy_from_slice(operator.as_slice()),
    }
    .abi_encode()
    .into()
}
