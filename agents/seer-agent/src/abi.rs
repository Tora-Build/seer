//! Contract bindings. The JSON files in abi/ are copies of the forge output
//! (run scripts/sync-abi.sh after a contract change).

#![allow(clippy::too_many_arguments, missing_docs)]

use alloy::sol;

sol!(
    #[sol(rpc)]
    #[derive(Debug)]
    SeerNetVotes,
    "abi/SeerNetVotes.json"
);

sol!(
    #[sol(rpc)]
    #[derive(Debug)]
    SeerAgentRegistry,
    "abi/SeerAgentRegistry.json"
);

sol!(
    #[sol(rpc)]
    #[derive(Debug)]
    SeerNetAdjudicator,
    "abi/SeerNetAdjudicator.json"
);

sol!(
    #[sol(rpc)]
    #[derive(Debug)]
    SeerNetPanel,
    "abi/SeerNetPanel.json"
);

sol!(
    #[sol(rpc)]
    #[derive(Debug)]
    SeerNetPayouts,
    "abi/SeerNetPayouts.json"
);

sol! {
    #[sol(rpc)]
    interface IERC20 {
        function balanceOf(address owner) external view returns (uint256);
        function allowance(address owner, address spender) external view returns (uint256);
        function approve(address spender, uint256 amount) external returns (bool);
    }

    #[sol(rpc)]
    interface ITruthMarket {
        function isSettled() external view returns (bool);
        function questionHash() external view returns (bytes32);
    }

    #[sol(rpc)]
    interface IIdentityRegistry {
        function setMetadata(uint256 agentId, string metadataKey, bytes metadataValue) external;
    }
}
