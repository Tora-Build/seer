// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {NodeAFork} from "test/seer/NodeAFork.sol";
import {IMarketFactory} from "test/node/IMarketFactory.sol";
import {IMDAttestation} from "src/adjudicators/IMDAttestation.sol";
import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {SeerAgentRegistry} from "src/net/SeerAgentRegistry.sol";
import {ISeerNet} from "src/net/ISeerNet.sol";
import {SeerNetAdjudicator} from "src/net/SeerNetAdjudicator.sol";
import {SeerNetVotes} from "src/net/SeerNetVotes.sol";

/// @notice The network path on node A's real core (a 46630 fork): the real
///         MarketFactory admits SeerNetAdjudicator by its profileHash, a market opens
///         with Mock USDG, agents vote, and the network answer settles the real
///         market. A second test: an IMD answer replaces the network answer on the
///         real core (a veto, then resolve again).
contract SeerNetForkTest is NodeAFork {
    string internal constant SQF =
        unicode"§question Will X happen?\n§rule YES if X; NO otherwise; INVALID only if X is cancelled.\n§deadline 2026-10-20T21:30:00Z";
    uint64 internal constant FROM = 23_000_000;
    address internal constant CREATOR = address(0xE80B);
    address internal constant GUARD = address(0x6A4D);
    address internal constant FEES = address(0xFEE5);
    address internal constant STRANGER = address(0x5757);
    uint256 internal constant PK = 0xA77E57;
    bytes32 internal constant EV = keccak256("evidence");

    SeerAgentRegistry internal reg;
    SeerNetAdjudicator internal adj;
    SeerNetVotes internal votes;
    uint64 internal DEADLINE;
    address[3] internal agents;

    function setUp() public override {
        super.setUp();
        reg = new SeerAgentRegistry(IERC20(address(stable)), address(0), 100e6, 20e6, 1 days, 2 days, 3, 30 days, 7 days);
        adj = new SeerNetAdjudicator(address(mf), 3600, GUARD, FEES, vm.addr(PK), 86400, reg);
        votes = adj.votes();
        address[] memory s = new address[](1);
        s[0] = address(votes);
        reg.bindSlashers(s);
        _admit(address(adj), CREATOR);
        for (uint256 i; i < 3; ++i) {
            agents[i] = makeAddr(string.concat("forkAgent", vm.toString(i)));
            stable.mint(agents[i], 100e6);
            vm.startPrank(agents[i]);
            stable.approve(address(reg), type(uint256).max);
            reg.join(100e6, 0, "");
            vm.stopPrank();
        }
        DEADLINE = uint64(block.timestamp) + 3 days;
        stable.mint(CREATOR, 10_000e6);
        vm.startPrank(CREATOR);
        stable.approve(address(mf), type(uint256).max);
        stable.approve(address(votes), type(uint256).max);
        vm.stopPrank();
    }

    function _create() internal returns (address market) {
        IMarketFactory.MarketParams memory p;
        p.question = SQF;
        p.startTime = uint64(block.timestamp);
        p.deadline = DEADLINE;
        p.adjudicator = address(adj);
        p.tokenA = address(stable);
        p.bBase = 100e18;
        p.initialProbabilityWad = 0.5e18;
        p.adjudicatorConfig =
            abi.encode(CREATOR, DEADLINE, abi.encode(SQF, uint64(1), FROM, FROM, uint16(5), uint16(3)));
        p.maxInputNative = 100e6;
        p.quoteDeadline = uint64(block.timestamp + 5 minutes);
        _nodeTerms(p);
        p.resolutionTermsHash = keccak256(bytes(SQF));
        p.expectedProfileHash = adj.profileHash();
        vm.prank(CREATOR);
        (market,) = mf.createMarket(p);
    }

    function _vote(address market, uint8 o) internal {
        ISeerNet.NetConfig memory c;
        c.question = bytes(SQF);
        c.resolutionSpecHash = keccak256("spec");
        c.bounty = 30e6;
        vm.prank(CREATOR);
        votes.openNet(market, c, 0, "");
        vm.warp(DEADLINE);
        for (uint256 i; i < 3; ++i) {
            bytes32 h = votes.commitHashOf(agents[i], market, o, EV, bytes32(i + 1));
            vm.prank(agents[i]);
            votes.commitVote(market, h);
        }
        vm.warp(DEADLINE + 12 hours);
        for (uint256 i; i < 3; ++i) {
            vm.prank(agents[i]);
            votes.revealVote(market, o, EV, bytes32(i + 1), "ipfs://ev");
        }
        vm.warp(DEADLINE + 18 hours);
        votes.finalize(market);
    }

    function test_fork_networkAnswerSettles() public {
        address market = _create();
        assertEq(mf.admittedProfileHash(address(adj)), adj.profileHash());
        _vote(market, 1); // YES
        assertTrue(ITruthMarket(market).isAttested());
        vm.warp(adj.getMarketState(market).vetoEndsAt);
        adj.settle(market);
        assertTrue(ITruthMarket(market).isSettled());
        assertEq(ITruthMarket(market).winningOutcome(), 1);
        assertEq(votes.resultFor(market), bytes32(uint256(1)));
        for (uint256 i; i < 3; ++i) votes.claim(market, agents[i]);
        assertEq(stable.balanceOf(agents[0]), 10e6);
        assertEq(reg.freeStake(agents[0]), 100e6);
    }

    function test_fork_imdReplacesNetworkAnswer() public {
        address market = _create();
        _vote(market, 1); // network says YES
        vm.prank(STRANGER);
        adj.commitRequest(market, "c-1");
        vm.warp(block.timestamp + 300);
        adj.relayCommitted(market, _proof(market, "c-1", 0, uint64(block.timestamp) - 60));
        (uint8 s,, bool over) = adj.netAnswerOf(market);
        assertEq(s, 2);
        assertTrue(over);
        vm.warp(adj.getMarketState(market).vetoEndsAt);
        adj.settle(market);
        assertEq(ITruthMarket(market).winningOutcome(), 0);
    }

    function _proof(address m, bytes32 id, uint256 answer, uint64 issuedAt) internal view returns (bytes memory) {
        IMDAttestation.Certificate memory c;
        (bytes32 qh,,,, uint16 panel, uint16 quorum) = adj.semanticBindings(m);
        c.requestId = id;
        c.chainId = 1;
        c.questionHash = qh;
        c.answerType = 3;
        c.answer = abi.encode(answer);
        c.fromBlock = FROM;
        c.toBlock = FROM;
        c.blockHash = bytes32(uint256(1));
        c.panelJobId = id;
        c.panelSize = panel;
        c.quorum = quorum;
        c.agreed = quorum;
        c.issuedAt = issuedAt;
        c.expiresAt = issuedAt + 86000;
        bytes32 domain = keccak256(abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256("IdentityMD Oracle"), keccak256("2"), block.chainid, address(adj)));
        bytes32 digest = keccak256(abi.encodePacked(hex"1901", domain, IMDAttestation.structHash(c)));
        (uint8 v, bytes32 r, bytes32 sg) = vm.sign(PK, digest);
        return abi.encode(c, abi.encodePacked(r, sg, v));
    }
}
