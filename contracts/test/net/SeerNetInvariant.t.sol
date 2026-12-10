// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Test, console} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {NetBase, NetMockMarket} from "test/net/NetBase.sol";
import {IMDAttestation} from "src/adjudicators/IMDAttestation.sol";
import {ITruthMarket} from "src/interfaces/ITruthMarket.sol";
import {ISeerNet} from "src/net/ISeerNet.sol";
import {SeerAgentRegistry} from "src/net/SeerAgentRegistry.sol";
import {SeerNetAdjudicator} from "src/net/SeerNetAdjudicator.sol";
import {SeerNetVotes} from "src/net/SeerNetVotes.sol";
import {MockUSDG} from "test/net/Mocks.sol";

/// @notice Drives two network markets with random calls from agents, strangers and
///         the guardian. A call that reverts is skipped (try/catch).
contract NetHandler is Test {
    SeerNetAdjudicator public adj;
    SeerNetVotes public votes;
    address[] public markets;
    address[] public agents;
    address public guard;
    uint256 internal pk;
    uint256 internal nextId;
    mapping(address => mapping(address => uint8)) public outcomeOf;
    mapping(bytes32 => uint256) public ok;

    constructor(
        SeerNetAdjudicator adj_,
        address[] memory markets_,
        address[] memory agents_,
        address guard_,
        uint256 pk_
    ) {
        adj = adj_;
        votes = adj_.votes();
        markets = markets_;
        agents = agents_;
        guard = guard_;
        pk = pk_;
    }

    function _m(uint256 s) internal view returns (address) {
        return markets[s % markets.length];
    }

    function _a(uint256 s) internal view returns (address) {
        return agents[s % agents.length];
    }

    function _salt(address mk, address a) internal pure returns (bytes32) {
        return keccak256(abi.encode(mk, a));
    }

    function warp(uint256 dt) external {
        vm.warp(block.timestamp + bound(dt, 0, 8 hours));
    }

    function commit(uint256 a, uint256 mk, uint8 o) external {
        address who = _a(a);
        address m = _m(mk);
        o = uint8(bound(o, 1, 4));
        uint64 start = votes.netMarket(m).roundStart;
        if (block.timestamp < start) vm.warp(start);
        bytes32 h = votes.commitHashOf(who, m, o, bytes32(0), _salt(m, who));
        vm.prank(who);
        try votes.commitVote(m, h) {
            outcomeOf[m][who] = o;
            ok["commit"]++;
        } catch {}
    }

    /// A whole round in one call: up to 5 agents commit outcomes from `seed` (only
    /// allowed ones), all of them reveal except agent `skip`, then time moves to
    /// the round end. This reaches the deep states often.
    function round(uint256 mk, uint256 seed, uint256 skip) external {
        address m = _m(mk);
        ISeerNet.NetMarket memory n = votes.netMarket(m);
        if (block.timestamp < n.roundStart) vm.warp(n.roundStart);
        if (block.timestamp >= uint256(n.roundStart) + 12 hours) return;
        uint256 count = bound(seed, 3, 5);
        for (uint256 i; i < count; ++i) {
            uint8 o = uint8(1 + (uint256(keccak256(abi.encode(seed, i))) % 3)); // 1..3
            if (o == 3 && n.roundStart < n.resolveAfter) o = 4; // TOO_EARLY instead of INVALID
            address who = agents[i];
            bytes32 h = votes.commitHashOf(who, m, o, bytes32(0), _salt(m, who));
            vm.prank(who);
            try votes.commitVote(m, h) {
                outcomeOf[m][who] = o;
                ok["commit"]++;
            } catch {}
        }
        vm.warp(uint256(n.roundStart) + 12 hours);
        for (uint256 i; i < count; ++i) {
            if (i == skip % 8) continue;
            address who = agents[i];
            vm.prank(who);
            try votes.revealVote(m, outcomeOf[m][who], bytes32(0), _salt(m, who), "") {
                ok["reveal"]++;
            } catch {}
        }
        vm.warp(uint256(n.roundStart) + 18 hours);
    }

    function reveal(uint256 a, uint256 mk) external {
        address who = _a(a);
        address m = _m(mk);
        uint256 rs = uint256(votes.netMarket(m).roundStart) + 12 hours;
        if (block.timestamp < rs) vm.warp(rs);
        vm.prank(who);
        try votes.revealVote(m, outcomeOf[m][who], bytes32(0), _salt(m, who), "") {
            ok["reveal"]++;
        } catch {}
    }

    function leak(uint256 a, uint256 mk) external {
        address who = _a(a);
        address m = _m(mk);
        try votes.reportLeak(m, who, outcomeOf[m][who], bytes32(0), _salt(m, who)) {
            ok["leak"]++;
        } catch {}
    }

    function finalize(uint256 mk) external {
        try votes.finalize(_m(mk)) {
            ok["finalize"]++;
        } catch {}
    }

    function imd(uint256 mk, uint256 answer) external {
        address m = _m(mk);
        bytes32 id = bytes32(++nextId);
        vm.prank(address(0xBEEF));
        try adj.commitRequest(m, id) {} catch {
            return;
        }
        uint64 at = uint64(block.timestamp) + 1;
        vm.warp(block.timestamp + 2);
        try adj.relayCommitted(m, _proof(m, id, bound(answer, 0, 2), at)) {
            ok["imd"]++;
        } catch {}
    }

    function settle(uint256 mk) external {
        uint256 end = adj.getMarketState(_m(mk)).vetoEndsAt;
        if (block.timestamp < end) vm.warp(end);
        try adj.settle(_m(mk)) {
            ok["settle"]++;
        } catch {}
    }

    function veto(uint256 mk) external {
        vm.prank(guard);
        try adj.dispute(_m(mk)) {
            ok["veto"]++;
        } catch {}
    }

    function invalidate(uint256 mk) external {
        try NetMockMarket(_m(mk)).invalidate() {
            ok["invalidate"]++;
        } catch {}
    }

    function claim(uint256 a, uint256 mk) external {
        try votes.claim(_m(mk), _a(a)) {
            ok["claim"]++;
        } catch {}
    }

    /// A bonded challenge from one funded challenger (once per market).
    function challenge(uint256 mk) external {
        address c = address(0xC4A1);
        MockUSDG(address(votes.token())).mint(c, 100e6);
        vm.startPrank(c);
        votes.token().approve(address(votes), type(uint256).max);
        try votes.challenge(_m(mk), bytes32(0), "") {
            ok["challenge"]++;
        } catch {}
        vm.stopPrank();
    }

    /// A whole challenge path in one call: a round, finalize, a challenge, a
    /// re-vote round, finalize. This reaches the challenge states often.
    function challengeFlow(uint256 mk, uint256 seed) external {
        address m = _m(mk);
        this.round(mk, seed, 7);
        try votes.finalize(m) {
            ok["finalize"]++;
        } catch {}
        this.challenge(mk);
        this.round(mk, uint256(keccak256(abi.encode(seed))), seed % 8);
        try votes.finalize(m) {
            ok["finalize"]++;
        } catch {}
    }

    function reward(uint256 mk, uint256 id) external {
        try votes.claimReward(_m(mk), bytes32(bound(id, 1, nextId + 1))) {
            ok["reward"]++;
        } catch {}
    }

    function bond(uint256 mk) external {
        try votes.claimBond(_m(mk)) {
            ok["bond"]++;
        } catch {}
    }

    function reclaim(uint256 mk) external {
        try votes.reclaimBounty(_m(mk)) {
            ok["reclaim"]++;
        } catch {}
    }

    function _proof(address m, bytes32 id, uint256 answer, uint64 issuedAt)
        internal
        view
        returns (bytes memory)
    {
        IMDAttestation.Certificate memory c;
        (bytes32 qh,,,, uint16 panel, uint16 quorum) = adj.semanticBindings(m);
        c.requestId = id;
        c.chainId = 1;
        c.questionHash = qh;
        c.answerType = 3;
        c.answer = abi.encode(answer);
        c.fromBlock = 23_000_000;
        c.toBlock = 23_000_000;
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
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encode(c, abi.encodePacked(r, s, v));
    }

    function marketCount() external view returns (uint256) {
        return markets.length;
    }

    function agentCount() external view returns (uint256) {
        return agents.length;
    }
}

/// @notice ERC-1154 rules as invariants (no claim of compliance): resultFor reverts
///         until final and never changes after. Money: each market is solvent alone,
///         and the vote book holds every market's unpaid money. Locks: the registry
///         lock of the vote book equals LOCK per open vote.
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 80
contract SeerNetInvariantTest is NetBase {
    NetHandler internal handler;
    address[] internal mks;
    mapping(address => bytes32) internal seen;
    mapping(address => bool) internal seenSet;

    function setUp() public override {
        super.setUp();
        mks.push(m);
        mks.push(_market());
        for (uint256 i; i < mks.length; ++i) {
            vm.prank(CREATOR);
            votes.openNet(mks[i], _cfg(i == 0 ? 0 : DEADLINE + 1 days, BOUNTY), 0, "");
        }
        vm.warp(DEADLINE);
        handler = new NetHandler(adj, mks, agents, GUARD, PK);
        targetContract(address(handler));
        // One fixed sender: a new random sender per call makes the fork fetch it.
        targetSender(address(0x5E4D));
    }

    function _result(address mk) internal view returns (bool ok, bytes32 r) {
        try lens.resultFor(mk) returns (bytes32 x) {
            return (true, x);
        } catch {
            return (false, bytes32(0));
        }
    }

    /// resultFor reverts until final; once final it never changes. (A view cannot
    /// store what it saw, so the per-call check is in afterInvariant style below:
    /// the first result seen is kept by checkResultStable.)
    function invariant_resultRevertsUntilFinal() public view {
        for (uint256 i; i < mks.length; ++i) {
            (bool ok,) = _result(mks[i]);
            assertEq(ok, ITruthMarket(mks[i]).isSettled());
        }
    }

    /// Keeps the first final result and checks every later one against it.
    function invariant_resultNeverChanges() public {
        for (uint256 i; i < mks.length; ++i) {
            (bool ok, bytes32 r) = _result(mks[i]);
            if (!ok) {
                assertFalse(seenSet[mks[i]]);
                continue;
            }
            if (!seenSet[mks[i]]) {
                seenSet[mks[i]] = true;
                seen[mks[i]] = r;
            }
            assertEq(r, seen[mks[i]]);
            assertEq(r, adj.resultFor(mks[i]));
        }
    }

    function invariant_marketSolvent() public view {
        uint256 owed;
        for (uint256 i; i < mks.length; ++i) {
            ISeerNet.NetMarket memory n = votes.netMarket(mks[i]);
            assertLe(n.paid, n.collected);
            assertLe(n.rewardPaid, n.reward);
            // `bond` holds the bond until it moves into `collected` or back to the
            // challenger (claimBond); then it is 0.
            owed += n.collected - n.paid + n.reward - n.rewardPaid + n.bond;
        }
        // Exact: no money is lost or made (leak rewards leave at once).
        assertEq(usdg.balanceOf(address(votes)), owed);
    }

    function invariant_locksMatchVotes() public view {
        for (uint256 a; a < agents.length; ++a) {
            uint256 open;
            for (uint256 i; i < mks.length; ++i) {
                if (votes.voteOf(mks[i], agents[a]).flags & votes.F_LOCKED() != 0) ++open;
            }
            assertEq(reg.lockedBy(address(votes), agents[a]), open * LOCK);
        }
    }

    /// A network answer is never attested once an IMD answer took the market
    /// first: netAnswerOf is set only from ACTIVE.
    function invariant_netAnswerConsistent() public view {
        for (uint256 i; i < mks.length; ++i) {
            (uint8 s,,) = adj.netAnswerOf(mks[i]);
            uint8 vs = votes.netMarket(mks[i]).state;
            if (s != 0) assertEq(vs, uint8(ISeerNet.NetState.ATTESTED));
            if (vs == uint8(ISeerNet.NetState.ATTESTED)) assertTrue(s != 0);
        }
    }

    /// The handler's challenge path works from a fresh market (unanimous YES, then a
    /// re-vote).
    function test_handlerReachesChallenge() public {
        uint256 snap = vm.snapshotState();
        for (uint256 seed = 3; seed < 40; ++seed) {
            handler.challengeFlow(0, seed);
            if (handler.ok("challenge") == 1) break;
            vm.revertToState(snap);
        }
        assertEq(handler.ok("challenge"), 1);
        assertEq(votes.netMarket(m).revote, 2);
        invariant_marketSolvent();
        invariant_locksMatchVotes();
    }

    /// Shows that runs do real work: calls the contracts accepted (see -vv).
    function afterInvariant() public view {
        console.log(
            string.concat(
                "ok commit ", vm.toString(handler.ok("commit")),
                " reveal ", vm.toString(handler.ok("reveal")),
                " finalize ", vm.toString(handler.ok("finalize")),
                " imd ", vm.toString(handler.ok("imd")),
                " settle ", vm.toString(handler.ok("settle")),
                " claim ", vm.toString(handler.ok("claim")),
                " leak ", vm.toString(handler.ok("leak")),
                " reclaim ", vm.toString(handler.ok("reclaim")),
                " challenge ", vm.toString(handler.ok("challenge")),
                " reward ", vm.toString(handler.ok("reward")),
                " bond ", vm.toString(handler.ok("bond"))
            )
        );
    }
}
