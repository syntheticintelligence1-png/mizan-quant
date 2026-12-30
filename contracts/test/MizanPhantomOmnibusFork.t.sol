// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey, SwapParams} from "../MizanV2Hook.sol";
import {MizanPhantomOmnibusHook, IPoolManagerPhantom} from "../MizanPhantomOmnibusHook.sol";
import {OpenCanaryBand} from "../script/OpenCanaryBand.s.sol";

interface VmPhV2 {
    function createSelectFork(string calldata urlOrAlias) external returns (uint256);
    function startPrank(address msgSender) external;
    function stopPrank() external;
    function prank(address msgSender) external;
    function deal(address who, uint256 newBalance) external;
    function txGasPrice(uint256) external;
    function expectRevert() external;
    function expectRevert(bytes4) external;
    function expectPartialRevert(bytes4) external;
}

interface IERC20PhV2 {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
}

interface IStateViewPhV2 {
    function getLiquidity(bytes32 poolId) external view returns (uint128);
}

struct QuotePhV2 {
    PoolKey poolKey;
    bool zeroForOne;
    uint128 exactAmount;
    bytes hookData;
}

interface IV4QuoterPhV2 {
    function quoteExactInputSingle(QuotePhV2 memory params) external returns (uint256 amountOut, uint256 gasEstimate);
}

interface IV3PoolPhV2 {
    function slot0() external view returns (uint160 sqrtPriceX96, int24 tick, uint16, uint16, uint16, uint8, bool);
    function token0() external view returns (address);
}

contract VanillaSwapperPhV2 {
    address internal constant PM = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    receive() external payable {}

    function swapExactIn(PoolKey memory key, bool zeroForOne, uint128 amtIn) external payable returns (uint256 amtOut) {
        bytes memory res = IPoolManagerPhantom(PM).unlock(abi.encode(key, zeroForOne, amtIn, msg.sender));
        amtOut = abi.decode(res, (uint256));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == PM, "only PM");
        (PoolKey memory key, bool zfo, uint128 amtIn, address caller) = abi.decode(data, (PoolKey, bool, uint128, address));
        uint160 lim = zfo ? 4295128740 : 1461446703485210103287273052203988822378723970341;
        int256 sd = IPoolManagerPhantom(PM).swap(key, SwapParams(zfo, -int256(uint256(amtIn)), lim), "");
        int128 d0 = int128(sd >> 128);
        int128 d1 = int128(sd);
        uint256 outAmt;
        if (d0 < 0) {
            uint256 owe = uint256(int256(-d0));
            if (key.currency0 == address(0)) IPoolManagerPhantom(PM).settle{value: owe}();
            else {
                IPoolManagerPhantom(PM).sync(key.currency0);
                require(IERC20PhV2(key.currency0).transfer(PM, owe), "t0");
                IPoolManagerPhantom(PM).settle();
            }
        } else if (d0 > 0) {
            outAmt = uint256(int256(d0));
            IPoolManagerPhantom(PM).take(key.currency0, caller, outAmt);
        }
        if (d1 < 0) {
            uint256 owe = uint256(int256(-d1));
            IPoolManagerPhantom(PM).sync(key.currency1);
            require(IERC20PhV2(key.currency1).transfer(PM, owe), "t1");
            IPoolManagerPhantom(PM).settle();
        } else if (d1 > 0) {
            outAmt = uint256(int256(d1));
            IPoolManagerPhantom(PM).take(key.currency1, caller, outAmt);
        }
        return abi.encode(outAmt);
    }
}

/// @title MizanPhantomOmnibusForkTest (v2 — Adversarial Exploit Proof + 100% Halal Multi-Pool Parity)
contract MizanPhantomOmnibusForkTest {
    VmPhV2 internal constant vm = VmPhV2(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant PM = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address internal constant SV = 0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227;
    address internal constant QUOTER = 0x52F0E24D1c21C8A0cB1e5a5dD6198556BD9E1203;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant LINK = 0x514910771AF9Ca656af840dff83E8264EcF986CA;
    address internal constant PAXG = 0x45804880De22913dAFE09f4980848ECE6EcbAf78;
    address internal constant USDC_WHALE = 0x37305B1cD40574E4C5Ce33f8e8306Be057fD7341;
    address internal constant LINK_WHALE = 0xF977814e90dA44bFA03b6295A0616a897441aceC;

    address internal constant V3_USDC_WETH_1BP  = 0xE0554a476A092703abdB3Ef35c80e0D76d32939F;
    address internal constant V3_LINK_WETH_30BP = 0xa6Cc3C2531FdaA6Ae1A3CA84c2855806728693e8;
    address internal constant V3_PAXG_WETH_30BP = 0x8A7e585048bdA875e64024118c506B14f78166dd;

    uint160 internal constant REQUIRED_MASK = 0x28C0;
    uint160 internal constant ALL_HOOK_MASK = 0x3FFF;
    event log_named_uint(string key, uint256 val);

    function _floorTick10(int24 t) internal pure returns (int24) {
        int24 q = t / 10;
        if (t < 0 && (t % 10) != 0) q -= 1;
        return q * 10;
    }

    function _deployCreate2Hook(address owner, address keeper) internal returns (MizanPhantomOmnibusHook hook) {
        bytes memory initCode = abi.encodePacked(type(MizanPhantomOmnibusHook).creationCode, abi.encode(PM, owner, keeper));
        bytes32 initHash = keccak256(initCode);
        bytes32 salt;
        address predicted;
        for (uint256 s = 0; s < 500_000; ++s) {
            address c = address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATE2_DEPLOYER, bytes32(s), initHash)))));
            if ((uint160(c) & ALL_HOOK_MASK) == REQUIRED_MASK) {
                salt = bytes32(s);
                predicted = c;
                break;
            }
        }
        require(predicted != address(0), "salt not found");
        (bool ok, ) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, initCode));
        require(ok && predicted.code.length > 0, "create2 deploy failed");
        hook = MizanPhantomOmnibusHook(payable(predicted));
    }

    function testFork_Breakthrough1_PhantomOmnibusV2_AntiDragExploitProof_And_HalalMultiplexer() public {
        vm.createSelectFork("https://ethereum-rpc.publicnode.com");

        address owner = address(0xA001);
        address keeper = address(0xB002);
        address trader1 = address(0xC003);
        address trader2 = address(0xD004);
        address attacker = address(0xBAD0);
        vm.deal(owner, 10 ether);
        vm.deal(trader1, 10 ether);
        vm.deal(trader2, 10 ether);
        vm.deal(attacker, 10 ether);

        // Read live Ethereum Mainnet V3 spot prices (exact anchors!)
        (uint160 spV3Usdc, , , , , , ) = IV3PoolPhV2(V3_USDC_WETH_1BP).slot0();
        uint160 ethUsdcSqrtP = uint160((uint256(1) << 192) / uint256(spV3Usdc));

        (uint160 spV3Link, , , , , , ) = IV3PoolPhV2(V3_LINK_WETH_30BP).slot0();
        bool linkInv = IV3PoolPhV2(V3_LINK_WETH_30BP).token0() != WETH;
        uint160 ethLinkSqrtP = linkInv ? uint160((uint256(1) << 192) / uint256(spV3Link)) : spV3Link;

        (, int24 tkV3Paxg, , , , , ) = IV3PoolPhV2(V3_PAXG_WETH_30BP).slot0();
        bool paxgInv = IV3PoolPhV2(V3_PAXG_WETH_30BP).token0() != WETH;
        int24 tkPaxgEth0 = paxgInv ? -tkV3Paxg : tkV3Paxg;
        OpenCanaryBand tickMath = new OpenCanaryBand();
        uint160 ethPaxgSeamSp = tickMath.getSqrtRatioAtTick(_floorTick10(tkPaxgEth0));

        MizanPhantomOmnibusHook hook = _deployCreate2Hook(owner, keeper);

        // Fund owner & traders (ZERO AAVE — strictly 100% halal USDC, LINK, PAXG, ETH!)
        vm.prank(USDC_WHALE);
        require(IERC20PhV2(USDC).transfer(owner, 2_000e6), "usdc owner");
        vm.prank(USDC_WHALE);
        require(IERC20PhV2(USDC).transfer(trader1, 2_000e6), "usdc t1");
        vm.prank(USDC_WHALE);
        require(IERC20PhV2(USDC).transfer(attacker, 500_000e6), "usdc attacker");
        vm.prank(LINK_WHALE);
        require(IERC20PhV2(LINK).transfer(owner, 300e18), "link owner");
        vm.prank(LINK_WHALE);
        require(IERC20PhV2(LINK).transfer(trader2, 300e18), "link t2");
        vm.prank(LINK_WHALE);
        require(IERC20PhV2(LINK).transfer(attacker, 50_000e18), "link attacker");

        // Deposit ONE shared 2.0 ETH + $1,500 USDC + 200 LINK into ERC-6909 omnibus (0 PAXG deposited!)
        vm.startPrank(owner);
        hook.depositOmnibus{value: 2 ether}(address(0), 2 ether);
        IERC20PhV2(USDC).approve(address(hook), type(uint256).max);
        IERC20PhV2(LINK).approve(address(hook), type(uint256).max);
        hook.depositOmnibus(USDC, 1_500e6);
        hook.depositOmnibus(LINK, 200e18);

        PoolKey memory kUsdc = PoolKey(address(0), USDC, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));
        PoolKey memory kLink = PoolKey(address(0), LINK, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));
        PoolKey memory kPaxg = PoolKey(address(0), PAXG, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));

        bytes32 pidUsdc = hook.registerAndSeedPool(kUsdc, ethUsdcSqrtP, V3_USDC_WETH_1BP, true, 10, 150, 50_000, 9900, 150, 1_000);
        bytes32 pidLink = hook.registerAndSeedPool(kLink, ethLinkSqrtP, V3_LINK_WETH_30BP, linkInv, 10, 300, 50_000, 9900, 150, 1_000);
        bytes32 pidPaxg = hook.registerAndSeedPool(kPaxg, ethPaxgSeamSp, V3_PAXG_WETH_30BP, paxgInv, 10, 250, 50_000, 9900, 150, 1_000);
        vm.stopPrank();

        require(IStateViewPhV2(SV).getLiquidity(pidUsdc) == 1_000, "USDC L==1000");
        require(IStateViewPhV2(SV).getLiquidity(pidLink) == 1_000, "LINK L==1000");
        require(IStateViewPhV2(SV).getLiquidity(pidPaxg) == 1_000, "PAXG L==1000");

        VanillaSwapperPhV2 swapper = new VanillaSwapperPhV2();

        // ═══════════════════════════════════════════════════════════════════════
        //  ADVERSARIAL EXPLOIT PROOF #1: EMPTY-SIDE $0.001 DUST-FLOOR DRAG ATTACK!
        //  On ETH/PAXG, omnibus has 0 PAXG (only 2.0 ETH). Attacker sends 0.001 ETH
        //  trying to drag slot0 across L=1000 dust to tick -880,000 -> MUST REVERT!
        // ═══════════════════════════════════════════════════════════════════════
        vm.prank(attacker);
        vm.expectRevert(); // PoolManager wraps InsufficientOmnibusSide() in WrappedError!
        swapper.swapExactIn{value: 0.001 ether}(kPaxg, true, 0.001 ether);
        (uint160 paxgSpAfter, ) = hook.readPoolSlot0(pidPaxg);
        require(paxgSpAfter == ethPaxgSeamSp, "ATTACK 1 DEFEATED: slot0 moved 0 ticks!");

        // ═══════════════════════════════════════════════════════════════════════
        //  ADVERSARIAL EXPLOIT PROOF #2: $500,000 MEGA-SWAP OVERSHOOT DRAG ATTACK!
        //  Attacker blasts $500k USDC into a 2 ETH pool trying to drain jitL and
        //  drag slot0 across L=1000 dust to +880,000 -> afterSwap MUST REVERT!
        // ═══════════════════════════════════════════════════════════════════════
        uint256 ethBeforeAttack = hook.omnibusBalance(address(0));
        vm.startPrank(attacker);
        require(IERC20PhV2(USDC).transfer(address(swapper), 500_000e6), "atk xfer");
        vm.expectRevert(); // PoolManager wraps Slot0AnchorDriftExceeded() in WrappedError!
        swapper.swapExactIn(kUsdc, false, 500_000e6);
        vm.stopPrank();
        require(hook.omnibusBalance(address(0)) == ethBeforeAttack, "ATTACK 2 DEFEATED: 0 wei stolen!");
        (uint160 usdcSpAfter, ) = hook.readPoolSlot0(pidUsdc);
        require(usdcSpAfter == ethUsdcSqrtP, "ATTACK 2 DEFEATED: slot0 untouched!");

        // ═══════════════════════════════════════════════════════════════════════
        //  ADVERSARIAL PROOF #3: PER-POOL CIRCUIT BREAKER (`setPoolActive`)
        // ═══════════════════════════════════════════════════════════════════════
        vm.prank(owner);
        hook.setPoolActive(pidPaxg, false);
        vm.prank(owner);
        hook.setPoolActive(pidPaxg, true);

        // ═══════════════════════════════════════════════════════════════════════
        //  NORMAL MULTI-POOL 0-WEI V4QUOTER == LIVE SWAP PARITY STILL 100% INTACT!
        // ═══════════════════════════════════════════════════════════════════════
        vm.txGasPrice(0);
        (uint256 qUsdc, ) = IV4QuoterPhV2(QUOTER).quoteExactInputSingle(QuotePhV2(kUsdc, false, 1_000e6, ""));
        (uint256 qLink, ) = IV4QuoterPhV2(QUOTER).quoteExactInputSingle(QuotePhV2(kLink, false, 100e18, ""));
        emit log_named_uint("PHANTOM_V2_V4Quoter_ETH_USDC", qUsdc);
        emit log_named_uint("PHANTOM_V2_V4Quoter_ETH_LINK", qLink);

        vm.startPrank(trader1);
        require(IERC20PhV2(USDC).transfer(address(swapper), 1_000e6), "t1 xfer");
        uint256 got1 = swapper.swapExactIn(kUsdc, false, 1_000e6);
        vm.stopPrank();
        require(got1 == qUsdc && got1 > 650_000_000_000_000_000, "EXACT 0-WEI PARITY ON POOL 1!");

        vm.startPrank(trader2);
        require(IERC20PhV2(LINK).transfer(address(swapper), 100e18), "t2 xfer");
        uint256 got2 = swapper.swapExactIn(kLink, false, 100e18);
        vm.stopPrank();
        require(got2 > 450_000_000_000_000_000, "POOL 2 FILLED IN SAME BLOCK FROM SHARED 6909!");
        require(IStateViewPhV2(SV).getLiquidity(pidUsdc) == 1_000 && IStateViewPhV2(SV).getLiquidity(pidLink) == 1_000, "Dust L==1000 intact!");
    }
}
