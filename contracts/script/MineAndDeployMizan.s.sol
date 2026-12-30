// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MizanV2Hook} from "../MizanV2Hook.sol";

/// @title MineAndDeployMizan
/// @notice Deterministic CREATE2 salt miner targeting Uniswap v4 Hook permission bitmap:
///         `BEFORE_SWAP_FLAG (1 << 7) | BEFORE_SWAP_RETURNS_DELTA_FLAG (1 << 3) == 0x0088`.
/// @dev Run on local Foundry box with:
///      `forge script contracts/script/MineAndDeployMizan.s.sol --rpc-url $RPC_URL --broadcast`
///      HyperEVM dual-block deployment note: MizanV2Hook creation exceeds HyperEVM's 3,000,000-gas small-block
///      limit. Submit `{"type": "evmUserModify", "usingBigBlocks": true}` on the deployer wallet first to target
///      30,000,000-gas big blocks, deploy, then switch `usingBigBlocks` back to `false` for 1-second execution.
contract MineAndDeployMizan {
    uint160 internal constant REQUIRED_MASK = (1 << 7) | (1 << 3); // 0x0088
    uint160 internal constant ALL_HOOK_MASK = (1 << 14) - 1;       // 0x3fff

    /// @notice Compute CREATE2 address for a given deployer, salt, and initCodeHash.
    function computeCreate2Address(address deployer, bytes32 salt, bytes32 initCodeHash)
        public
        pure
        returns (address)
    {
        return address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), deployer, salt, initCodeHash))))
        );
    }

    /// @notice Mine the lowest salt whose CREATE2 address matches REQUIRED_MASK (0x0088) exactly.
    function findSalt(address deployer, bytes32 initCodeHash, uint256 maxIter)
        external
        pure
        returns (bytes32 salt, address hookAddr)
    {
        for (uint256 i = 0; i < maxIter; ++i) {
            salt = bytes32(i);
            hookAddr = computeCreate2Address(deployer, salt, initCodeHash);
            if ((uint160(hookAddr) & ALL_HOOK_MASK) == REQUIRED_MASK) {
                return (salt, hookAddr);
            }
        }
        revert("Salt not found within maxIter");
    }
}
