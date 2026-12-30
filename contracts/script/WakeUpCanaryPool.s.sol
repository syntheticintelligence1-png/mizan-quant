// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "../MizanV2Hook.sol";

interface VmWake {
    function envAddress(string calldata name) external view returns (address);
    function envUint(string calldata name) external view returns (uint256);
    function startBroadcast() external;
    function stopBroadcast() external;
}

interface IUniversalRouterWake {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

struct ExactInputSingleWake {
    PoolKey poolKey;
    bool zeroForOne;
    uint128 amountIn;
    uint128 amountOutMinimum;
    bytes hookData;
}

/// @title WakeUpCanaryPool
/// @notice Pre-Flight Check #5: Executes ONE tiny ~$10 native ETH -> USDC swap through canonical
///         Ethereum Mainnet UniversalRouter (`0x10` V4_SWAP, empty `hookData=""`) right after
///         opening your initial +/-80-tick canary band.
/// @dev Emitting the first on-chain Uniswap v4 `Swap` log immediately wakes up Uniswap subgraphs,
///      Tycho, CoW solvers, and independent aggregator indexers on Day 1!
///
/// Usage:
///   HOOK_ADDRESS=0x<DEPLOYED_28C0> WAKE_ETH_WEI=7000000000000000 \
///   forge script contracts/script/WakeUpCanaryPool.s.sol --rpc-url "$ETH_READ_RPC" --broadcast -vvv
contract WakeUpCanaryPool {
    VmWake internal constant vm = VmWake(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant ETH_UNIVERSAL_ROUTER = 0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af;
    address internal constant ETH_USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant SEPOLIA_UNIVERSAL_ROUTER = 0x3A9D48AB9751398BbFa63ad67599Bb04e4BdF98b;
    uint24 internal constant DYNAMIC_FEE_FLAG = 0x800000;

    function run() external {
        address hookAddr = vm.envAddress("HOOK_ADDRESS");
        require(hookAddr != address(0), "set HOOK_ADDRESS");

        address routerAddr = block.chainid == 11155111 ? SEPOLIA_UNIVERSAL_ROUTER : ETH_UNIVERSAL_ROUTER;
        address token1 = ETH_USDC;
        if (block.chainid == 11155111) {
            token1 = vm.envAddress("CURRENCY1_ADDRESS");
            require(token1 != address(0), "on Sepolia set CURRENCY1_ADDRESS to deployed SepoliaFakeUSDC");
        }

        // Default ~$10 swap = 0.007 ETH (override via WAKE_ETH_WEI if desired)
        uint128 ethIn = 7_000_000_000_000_000;
        try vm.envUint("WAKE_ETH_WEI") returns (uint256 v) {
            if (v >= 1_000_000_000_000_000 && v <= 50_000_000_000_000_000) ethIn = uint128(v);
        } catch {}

        PoolKey memory key = PoolKey({
            currency0: address(0),
            currency1: token1,
            fee: DYNAMIC_FEE_FLAG,
            tickSpacing: 10,
            hooks: hookAddr
        });

        // Canonical UniversalRouter `0x10` (V4_SWAP): SWAP_EXACT_IN_SINGLE (0x06) + SETTLE_ALL (0x0c) + TAKE_ALL (0x0f)
        bytes memory commands = hex"10";
        bytes[] memory inputs = new bytes[](1);
        bytes memory actions = hex"060c0f";
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(ExactInputSingleWake(key, true, ethIn, 0, ""));
        params[1] = abi.encode(address(0), uint256(ethIn));
        params[2] = abi.encode(token1, uint256(0));
        inputs[0] = abi.encode(actions, params);

        vm.startBroadcast();
        IUniversalRouterWake(routerAddr).execute{value: ethIn}(commands, inputs, block.timestamp + 300);
        vm.stopBroadcast();
    }
}
