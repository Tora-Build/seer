// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Test} from "forge-std/Test.sol";
import {IMarketFactory} from "test/node/IMarketFactory.sol";
import {IAmmFeeVault} from "test/node/IAmmFeeVault.sol";
import {IBookFeeVault} from "test/node/IBookFeeVault.sol";

/// The node admin's part of node A's MarketFactory, as deployed (sooth-factory).
interface INodeAFactory {
    function createMarket(IMarketFactory.MarketParams calldata params)
        external
        returns (address market, uint256 lpTokenId);
    function setAdjudicatorAllowed(address adjudicator, bool allowed) external;
    function setCreatorAllowed(address creator, bool allowed) external;
    function admittedProfileHash(address adjudicator) external view returns (bytes32);
    function invalidationBuffer() external view returns (uint64);
    function nodeRoles() external view returns (address);
}

interface INodeRoles {
    function nodeAdmin() external view returns (address);
}

/// Mock USDG on Robinhood testnet: free to mint.
interface ITestUSDG {
    function mint(address to, uint256 amount) external;
    function approve(address spender, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

/**
 * @notice The tests run on a fork of Robinhood testnet (46630) against node A, the
 *         sooth-factory node Seer uses: its real MarketFactory, AMM, fee vaults and
 *         Mock USDG. The node admin's steps (admission, creator allow-list) are done
 *         by impersonation.
 *
 *         `forge test` forks the RPC in foundry.toml (`eth_rpc_url`), at the latest
 *         block: the public RPC keeps no old state. Times are relative to that block.
 */
abstract contract NodeAFork is Test {
    INodeAFactory internal constant mf = INodeAFactory(0x7c807cE75011de0f66Cce10C61bD1FBCF5B72C09);
    address internal constant AMM = 0x30d596Cb8a9e15274FD1eFe9d360565014fB4100;
    address internal constant AMM_VAULT = 0x39D9Dd5E9F821c173e0A1dcDD40Ce20eaBa4B638;
    address internal constant BOOK_VAULT = 0xa50dAA951dDE80eC3dFD246843A2054120f76797;
    ITestUSDG internal constant stable = ITestUSDG(0x30C8DC950284903Bc2d2468Ad520d7283cEEFb83);

    address internal admin;
    /// Node A's timeout after the deadline (7 days today).
    uint64 internal BUF;

    function setUp() public virtual {
        require(block.chainid == 46630 && address(mf).code.length != 0, "run on a Robinhood testnet fork");
        admin = INodeRoles(mf.nodeRoles()).nodeAdmin();
        BUF = mf.invalidationBuffer();
    }

    /// The node admin's step: admit the adjudicator and allow the creator.
    function _admit(address adjudicator, address creator) internal {
        vm.startPrank(admin);
        mf.setAdjudicatorAllowed(adjudicator, true);
        mf.setCreatorAllowed(creator, true);
        vm.stopPrank();
    }

    /// The node's current fee configuration and buffer, as the pages read them.
    function _nodeTerms(IMarketFactory.MarketParams memory p) internal view {
        p.expectedAmmVersion = IAmmFeeVault(AMM_VAULT).activeConfigVersion();
        p.expectedBookVersion = IBookFeeVault(BOOK_VAULT).activeConfigVersion();
        p.expectedAmmHash = IAmmFeeVault(AMM_VAULT).configHash(p.expectedAmmVersion);
        p.expectedBookHash = IBookFeeVault(BOOK_VAULT).configHash(p.expectedBookVersion);
        p.expectedInvalidationBuffer = BUF;
    }
}
