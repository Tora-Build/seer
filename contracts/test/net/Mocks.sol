// SPDX-License-Identifier: MIT
pragma solidity ^0.8.33;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IIdentityRegistry} from "src/net/IIdentityRegistry.sol";

/// @notice Plain 6-decimal token with a public mint, like the testnet USDG.
contract MockUSDG is ERC20 {
    constructor() ERC20("Mock USDG", "USDG") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice ERC-8004 IdentityRegistry stand-in: ownerOf reverts for an unknown id.
contract MockIdentity is IIdentityRegistry {
    mapping(uint256 => address) internal _owner;

    error NoToken();

    function set(uint256 id, address who) external {
        _owner[id] = who;
    }

    function ownerOf(uint256 id) external view returns (address o) {
        o = _owner[id];
        if (o == address(0)) revert NoToken();
    }
}
