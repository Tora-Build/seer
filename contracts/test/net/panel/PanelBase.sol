// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SeerAgentRegistry} from "src/net/SeerAgentRegistry.sol";
import {SeerNetPanel} from "src/net/SeerNetPanel.sol";
import {MockUSDG} from "test/net/Mocks.sol";
import {DrandTestKey} from "test/net/DrandTestKey.sol";

/// @notice A votes contract stand-in for the panel tests: it schedules and draws,
///         and the test sets who may sit.
contract VotesStub {
    SeerNetPanel public immutable panel;
    mapping(address => mapping(address => bool)) public barred;

    constructor(SeerNetPanel p) {
        panel = p;
    }

    function setBarred(address market, address owner, bool b) external {
        barred[market][owner] = b;
    }

    function canSit(address market, address owner) external view returns (bool) {
        return !barred[market][owner];
    }

    function schedule(uint64 slot) external {
        panel.schedule(slot);
    }

    function draw(
        address market,
        uint8 round,
        uint8 k,
        uint8 minSeats,
        uint64 deadline,
        uint64 slot,
        bytes calldata sig
    ) external returns (address[] memory, uint8[] memory) {
        return panel.draw(market, round, k, minSeats, deadline, slot, sig);
    }
}

/// @notice A real registry and a real SeerNetPanel with the local drand test key.
///         Time starts at a whole hour; the test key's chain began one day before.
abstract contract PanelBase is Test {
    uint64 internal constant T0 = 1_800_000_000; // a whole hour
    uint96 internal MIN = 100e6;
    uint96 internal LOCK = 20e6;
    /// The registry's MAX_WEIGHT (0 = no cap).
    uint96 internal MAX_W = 0;
    uint64 internal constant SENIORITY = 1 days;

    MockUSDG internal usdg;
    SeerAgentRegistry internal reg;
    SeerNetPanel internal panel;
    VotesStub internal stub;
    address internal constant SLASHER = address(0x51A5);
    address[] internal agents;

    function setUp() public virtual {
        vm.warp(T0);
        usdg = new MockUSDG();
        reg = new SeerAgentRegistry(
            IERC20(address(usdg)),
            address(0),
            MIN,
            LOCK,
            SENIORITY,
            2 days,
            3,
            30 days,
            7 days,
            MAX_W
        );
        panel = new SeerNetPanel(
            address(reg),
            DrandTestKey.PK,
            T0 - 1 days,
            3,
            DrandTestKey.NOBLE_ROUND,
            DrandTestKey.NOBLE_SIG
        );
        stub = new VotesStub(panel);
        address[] memory v = new address[](1);
        v[0] = address(stub);
        panel.bindVotes(v);
        address[] memory s = new address[](1);
        s[0] = SLASHER;
        reg.bindSlashers(s, address(panel));
    }

    function _agent(uint256 i) internal pure returns (address) {
        return address(uint160(0xA6E000 + i));
    }

    function _join(address a, uint96 amount) internal {
        usdg.mint(a, amount);
        vm.startPrank(a);
        usdg.approve(address(reg), type(uint256).max);
        reg.join(amount, 0, "");
        vm.stopPrank();
    }

    function _joinMany(uint256 n, uint96 amount) internal {
        for (uint256 i; i < n; ++i) {
            address a = _agent(i);
            agents.push(a);
            _join(a, amount);
        }
    }

    /// Sends each listed agent's weight to the tree (once it is SENIORITY old).
    function _syncAll() internal {
        for (uint256 i; i < agents.length; ++i) {
            reg.sync(agents[i]);
        }
    }

    /// The test key's beacon for `slot`, after warping to its time.
    function _beacon(uint64 slot) internal returns (bytes memory) {
        uint64 br = panel.beaconRoundOf(slot);
        uint256 t = panel.beaconTime(br);
        if (block.timestamp < t) vm.warp(t);
        return DrandTestKey.sign(br);
    }

    function _draw(address market, uint8 round, uint8 k, uint64 deadline, uint64 slot)
        internal
        returns (address[] memory members, uint8[] memory seats)
    {
        bytes memory sig = _beacon(slot);
        return stub.draw(market, round, k, 1, deadline, slot, sig);
    }
}
