// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vm} from "forge-std/Vm.sol";
import {NodeAFork} from "test/seer/NodeAFork.sol";
import {IMarketFactory} from "test/node/IMarketFactory.sol";
import {IMDAttestation} from "src/adjudicators/IMDAttestation.sol";
import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {SeerAgentRegistry} from "src/net/SeerAgentRegistry.sol";
import {ISeerNet} from "src/net/ISeerNet.sol";
import {SeerNetAdjudicator} from "src/net/SeerNetAdjudicator.sol";
import {SeerNetVotes} from "src/net/SeerNetVotes.sol";
import {SeerNetLens} from "src/net/SeerNetLens.sol";
import {SeerNetPanel} from "src/net/SeerNetPanel.sol";
import {SeerNetPayouts} from "src/net/SeerNetPayouts.sol";
import {ISeerNetPanel} from "src/net/ISeerNetPanel.sol";
import {ISeerNetPayouts} from "src/net/ISeerNetPayouts.sol";
import {DrandTestKey} from "test/net/DrandTestKey.sol";
import {SeerNetReputation} from "src/net/SeerNetReputation.sol";
import {IReputationRegistry} from "src/net/IReputationRegistry.sol";

interface IIdentityRegister {
    function register(string calldata tokenURI) external returns (uint256 agentId);
}

/// @notice The network path on node A's real core (a 46630 fork): the real
///         MarketFactory admits SeerNetAdjudicator by its profileHash, a market opens
///         with Mock USDG, the real SeerNetPanel draws seats with a beacon of the
///         local test key (checked on the fork's EIP-2537 precompiles), agents vote,
///         and the network answer settles the real market. A second test: an IMD
///         answer replaces the network answer on the real core (a veto, then resolve
///         again).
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
    SeerNetLens internal lens;
    SeerNetPanel internal panel;
    SeerNetPayouts internal payouts;
    uint64 internal DEADLINE;
    address[3] internal agents;

    function setUp() public override {
        super.setUp();
        reg = new SeerAgentRegistry(IERC20(address(stable)), address(0), 100e6, 20e6, 1 days, 2 days, 3, 30 days, 7 days, 0);
        panel = new SeerNetPanel(
            address(reg),
            DrandTestKey.PK,
            uint64(block.timestamp) - 1 days,
            3,
            DrandTestKey.NOBLE_ROUND,
            DrandTestKey.NOBLE_SIG
        );
        payouts = new SeerNetPayouts(reg);
        adj = new SeerNetAdjudicator(
            address(mf),
            3600,
            GUARD,
            FEES,
            vm.addr(PK),
            86400,
            24 hours,
            reg,
            ISeerNetPanel(address(panel)),
            ISeerNetPayouts(address(payouts))
        );
        votes = adj.votes();
        payouts.bindVotes(address(votes));
        address[] memory v = new address[](1);
        v[0] = address(votes);
        panel.bindVotes(v);
        lens = new SeerNetLens(votes);
        address[] memory s = new address[](1);
        s[0] = address(payouts);
        reg.bindSlashers(s, address(panel));
        _admit(address(adj), CREATOR);
        for (uint256 i; i < 3; ++i) {
            agents[i] = makeAddr(string.concat("forkAgent", vm.toString(i)));
            stable.mint(agents[i], 400e6);
            vm.startPrank(agents[i]);
            stable.approve(address(reg), type(uint256).max);
            reg.join(400e6, 0, "");
            vm.stopPrank();
        }
        // Agents enter the stake tree once SENIORITY old (sync).
        vm.warp(block.timestamp + 1 days);
        for (uint256 i; i < 3; ++i) reg.sync(agents[i]);
        DEADLINE = uint64(block.timestamp) + 3 days;
        stable.mint(CREATOR, 10_000e6);
        vm.startPrank(CREATOR);
        stable.approve(address(mf), type(uint256).max);
        stable.approve(address(payouts), type(uint256).max);
        vm.stopPrank();
    }

    /// Draws the current round of `market` with the test key's beacon.
    function _draw(address market) internal {
        uint64 slot = votes.netMarket(market).drawAt;
        uint64 br = panel.beaconRoundOf(slot);
        uint256 t = panel.beaconTime(br);
        if (block.timestamp < t) vm.warp(t);
        votes.draw(market, DrandTestKey.sign(br));
    }

    /// Seated agents commit `o`, reveal it, and the round is finalized.
    function _commitReveal(address market, uint8 o, uint256 salt) internal {
        _draw(market);
        uint64 start = votes.netMarket(market).roundStart;
        for (uint256 i; i < 3; ++i) {
            if (votes.voteOf(market, agents[i]).seated & (uint32(1) << votes.netMarket(market).round) == 0) continue;
            bytes32 h = votes.commitHashOf(agents[i], market, o, EV, bytes32(i + salt));
            vm.prank(agents[i]);
            votes.commitVote(market, h);
        }
        vm.warp(start + 12 hours);
        for (uint256 i; i < 3; ++i) {
            if (votes.voteOf(market, agents[i]).seated & (uint32(1) << votes.netMarket(market).round) == 0) continue;
            vm.prank(agents[i]);
            votes.revealVote(market, o, EV, bytes32(i + salt), "ipfs://ev");
        }
        vm.warp(start + 18 hours);
        votes.finalize(market);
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
        _commitReveal(market, o, 1);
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
        assertEq(lens.resultFor(market), bytes32(uint256(1)));
        uint256 paid;
        for (uint256 i; i < 3; ++i) {
            uint8 seats = panel.seatsOf(address(votes), market, 0, agents[i]);
            if (seats == 0) continue;
            payouts.claim(market, agents[i]);
            assertEq(stable.balanceOf(agents[i]), uint256(30e6) * seats / 7);
            assertEq(reg.freeStake(agents[i]), 400e6);
            paid += stable.balanceOf(agents[i]);
        }
        assertEq(votes.netMarket(market).filled, 7);
        assertApproxEqAbs(paid, 30e6, 3);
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

    /// A challenge and a re-vote reverse the network answer on the real core: the
    /// adjudicator vetoes and resolves the market again (YES -> NO).
    function test_fork_challengeRevoteReverses() public {
        address market = _create();
        _vote(market, 1); // network says YES
        address chal = address(0xC4A1);
        stable.mint(chal, 20e6); // the bond floor: one LOCK
        vm.startPrank(chal);
        stable.approve(address(payouts), type(uint256).max);
        votes.challenge(market, EV, "");
        vm.stopPrank();
        assertEq(votes.netMarket(market).k, 15);
        _commitReveal(market, 2, 11);
        assertGe(votes.netMarket(market).revealed, 11);
        assertTrue(ITruthMarket(market).isAttested());
        vm.warp(adj.getMarketState(market).vetoEndsAt);
        adj.settle(market);
        assertEq(ITruthMarket(market).winningOutcome(), 0);
        for (uint256 i; i < 3; ++i) {
            if (votes.voteOf(market, agents[i]).seated != 0) payouts.claim(market, agents[i]);
        }
        // They were the attested YES majority: switching in the re-vote does not
        // undo it. Their round-0 seats are slashed (half to the challenger).
        (,, ISeerNetPanel.DrawRec memory d0) = panel.panelOf(address(votes), market, 0);
        uint256 half = uint256(votes.LOCK()) / 2;
        payouts.claimReward(market, bytes32(0)); // no IMD answer: the challenger
        payouts.claimBond(market); // right: bond back
        assertEq(stable.balanceOf(chal), 20e6 + d0.filled * half);
    }

    /// publishReputation writes to the real ERC-8004 ReputationRegistry (v2.0.0)
    /// on the fork, with agent ids from the real IdentityRegistry.
    function test_fork_reputationRealRegistry() public {
        IReputationRegistry rr = IReputationRegistry(0x8004B663056A597Dffe9eCcC1965A193B7388713);
        SeerNetReputation rep = new SeerNetReputation(votes, rr);
        for (uint256 i; i < 3; ++i) {
            vm.startPrank(agents[i]);
            uint256 id = IIdentityRegister(0x8004A818BFB912233c491871b3d84c89A494BD9e).register("ipfs://seer-test");
            reg.setAgentId(id);
            vm.stopPrank();
        }
        address market = _create();
        _vote(market, 1);
        vm.warp(adj.getMarketState(market).vetoEndsAt);
        adj.settle(market);
        vm.recordLogs();
        assertEq(rep.publishReputation(market, 0, 3), 3);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 published;
        uint256 skipped;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(rep)) continue;
            if (logs[i].topics[0] == ISeerNet.ReputationPublished.selector) ++published;
            if (logs[i].topics[0] == ISeerNet.ReputationSkipped.selector) ++skipped;
        }
        assertEq(published, 3);
        assertEq(skipped, 0);
        assertTrue(rep.published(market, 2));
    }

    function _proof(address m, bytes32 id, uint256 answer, uint64 issuedAt) internal view returns (bytes memory) {
        IMDAttestation.Certificate memory c;
        (bytes32 qh,,,, uint16 imdPanel, uint16 quorum) = adj.semanticBindings(m);
        c.requestId = id;
        c.chainId = 1;
        c.questionHash = qh;
        c.answerType = 3;
        c.answer = abi.encode(answer);
        c.fromBlock = FROM;
        c.toBlock = FROM;
        c.blockHash = bytes32(uint256(1));
        c.panelJobId = id;
        c.panelSize = imdPanel;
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
