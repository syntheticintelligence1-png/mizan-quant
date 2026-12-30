// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MizanDynamicMath} from "../libs/MizanDynamicMath.sol";

interface VmPrep {
    function envAddress(string calldata name) external view returns (address);
    function envUint(string calldata name) external view returns (uint256);
    function startBroadcast() external;
    function stopBroadcast() external;
}

interface IERC20Prep {
    function balanceOf(address) external view returns (uint256);
}

interface IV3Slot0Prep {
    function slot0() external view returns (uint160 sqrtPriceX96, int24 tick, uint16, uint16, uint16, uint8, bool);
}

interface IUniversalRouterPrep {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

/// @title PrepEthToUsdcAndFundKeeper
/// @notice 1-Click Automated Funding Prep after a SINGLE ETH bridge lands at `POC_OWNER`:
///   1. Sends `0.025 ETH` (~$36) gas float to `HOT_KEEPER` (idempotent: skips if already >= 0.02 ETH).
///   2. If `POC_OWNER` has < $245 USDC, swaps ~$251 of ETH -> USDC via canonical Ethereum Mainnet
///      UniversalRouter (WRAP_ETH 0x0b + V3_SWAP_EXACT_IN 0x00 on deep 0.01% 1bp WETH/USDC pool!)
///      with a strict 0.5% slippage guard read live from v3 1bp `slot0()`!
contract PrepEthToUsdcAndFundKeeper {
    VmPrep internal constant vm = VmPrep(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant ETH_UNIVERSAL_ROUTER = 0x66a9893cC07D91D95644AEDD05D03f95e1dBA8Af;
    address internal constant ETH_WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant ETH_USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant V3_WETH_USDC_1BP = 0xE0554a476A092703abdB3Ef35c80e0D76d32939F;

    event PocFundingPrepared(address indexed owner, address indexed keeper, uint256 keeperEthSent, uint256 usdcAfter);

    function run() external {
        require(block.chainid == 1, "Ethereum Mainnet only");
        address owner = vm.envAddress("POC_OWNER_ADDRESS");
        address payable keeper = payable(vm.envAddress("HOT_KEEPER_ADDRESS"));
        require(owner != address(0) && keeper != address(0), "set POC_OWNER_ADDRESS and HOT_KEEPER_ADDRESS");

        uint256 keeperTopUp = keeper.balance < 0.02 ether ? (0.025 ether - keeper.balance) : 0;

        // Read live ETH/USD price from canonical Uniswap v3 WETH/USDC 1bp pool (currency0=USDC, currency1=WETH)
        (uint160 sqrtP, , , , , , ) = IV3Slot0Prep(V3_WETH_USDC_1BP).slot0();
        uint256 ethPx1e8 = MizanDynamicMath.sqrtPriceX96ToPrice1e8(sqrtP, true, 12);
        require(ethPx1e8 > 500e8 && ethPx1e8 < 50_000e8, "unexpected v3 eth price");

        uint256 targetUsdc1e6 = 250_000_000; // $250 USDC side
        try vm.envUint("CANARY_SIDE_USD") returns (uint256 sideUsd) {
            if (sideUsd >= 100 && sideUsd <= 10_000) targetUsdc1e6 = sideUsd * 1_000_000;
        } catch {}

        uint256 curUsdc = IERC20Prep(ETH_USDC).balanceOf(owner);
        uint256 ethToSwap = 0;
        uint256 minUsdcOut = 0;
        if (curUsdc + 5_000_000 < targetUsdc1e6) {
            uint256 deficitUsdc1e6 = (targetUsdc1e6 - curUsdc) + 1_000_000; // +$1 buffer so USDC >= exact side cap
            // ethToSwap (wei) = deficitUsdc1e6 * 1e20 / ethPx1e8
            ethToSwap = (deficitUsdc1e6 * 1e20) / ethPx1e8;
            minUsdcOut = (deficitUsdc1e6 * 995) / 1000; // strict 0.5% slippage guard!
        }

        vm.startBroadcast();
        if (keeperTopUp > 0) {
            (bool okK, ) = keeper.call{value: keeperTopUp}("");
            require(okK, "keeper gas top-up failed");
        }
        if (ethToSwap > 0) {
            // UniversalRouter commands: 0x0b = WRAP_ETH (into router address(2)), 0x00 = V3_SWAP_EXACT_IN (payerIsUser=false)
            bytes memory commands = hex"0b00";
            bytes[] memory inputs = new bytes[](2);
            inputs[0] = abi.encode(address(2), ethToSwap);
            // Uniswap v3 packed path: WETH (20B) + fee 100 (uint24, 3B = 0x000064) + USDC (20B)
            bytes memory path = abi.encodePacked(ETH_WETH, uint24(100), ETH_USDC);
            inputs[1] = abi.encode(owner, ethToSwap, minUsdcOut, path, false);
            IUniversalRouterPrep(ETH_UNIVERSAL_ROUTER).execute{value: ethToSwap}(commands, inputs, block.timestamp + 300);
        }
        vm.stopBroadcast();

        emit PocFundingPrepared(owner, keeper, keeperTopUp, IERC20Prep(ETH_USDC).balanceOf(owner));
    }
}
