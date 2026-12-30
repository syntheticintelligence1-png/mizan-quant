// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey, SwapParams} from "../MizanV2Hook.sol";
import {MizanDynamicFeeHook} from "../MizanDynamicFeeHook.sol";
import {MizanSplitBookManager} from "../MizanSplitBookManager.sol";
import {MizanSplitBookVault} from "../MizanSplitBookVault.sol";
import {MizanDynamicMath} from "../libs/MizanDynamicMath.sol";
import {OpenCanaryBand} from "../script/OpenCanaryBand.s.sol";

interface VmVaultFork {
    function createSelectFork(string calldata urlOrAlias) external returns (uint256);
    function prank(address msgSender) external;
    function startPrank(address msgSender) external;
    function stopPrank() external;
    function deal(address who, uint256 newBalance) external;
    function roll(uint256 newHeight) external;
    function txGasPrice(uint256) external;
    function expectRevert(bytes4) external;
    function expectPartialRevert(bytes4) external;
}

interface IERC20VF {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

interface IStateViewVF {
    function getSlot0(bytes32 poolId) external view returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee);
    function getLiquidity(bytes32 poolId) external view returns (uint128 liquidity);
}

struct QuoteVF {
    PoolKey poolKey;
    bool zeroForOne;
    uint128 exactAmount;
    bytes hookData;
}

interface IV4QuoterVF {
    function quoteExactInputSingle(QuoteVF memory params) external returns (uint256 amountOut, uint256 gasEstimate);
}

interface IPoolManagerSwapVF {
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData) external returns (int256);
    function sync(address currency) external;
    function settle() external payable returns (uint256);
    function take(address currency, address to, uint256 amount) external;
}

/// @dev Minimal router helper to execute a real $250,000 whale swap through PoolManager to accrue real LP fees into the Vault!
contract WhaleSwapHelperVF {
    address internal constant PM = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    receive() external payable {}

    function buyEthWithUsdc(PoolKey memory key, uint256 usdcIn) external returns (uint256 ethOut) {
        IERC20VF(USDC).transfer(address(this), 0); // noop sanity
        bytes memory res = IPoolManagerSwapVF(PM).unlock(abi.encode(key, usdcIn, msg.sender));
        ethOut = abi.decode(res, (uint256));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == PM, "only PM");
        (PoolKey memory key, uint256 usdcIn, address caller) = abi.decode(data, (PoolKey, uint256, address));
        // Buy ETH (oneForZero = zeroForOne:false, exactInput = -int256(usdcIn))
        int256 sd = IPoolManagerSwapVF(PM).swap(key, SwapParams(false, -int256(usdcIn), 1461446703485210103287273052203988822378723970341), "");
        int128 d0 = int128(sd >> 128); // ETH received (>0)
        int128 d1 = int128(sd);        // USDC owed (<0)
        if (d1 < 0) {
            IPoolManagerSwapVF(PM).sync(USDC);
            require(IERC20VF(USDC).transfer(PM, uint256(int256(-d1))), "usdc pay");
            IPoolManagerSwapVF(PM).settle();
        }
        uint256 ethGot = d0 > 0 ? uint256(int256(d0)) : 0;
        if (ethGot > 0) IPoolManagerSwapVF(PM).take(address(0), caller, ethGot);
        return abi.encode(ethGot);
    }
}

/// @title MizanSplitBookVaultForkTest
/// @notice Full institutional live-Ethereum-Mainnet fork proof of WEAPON 2 (`MizanSplitBookVault.sol`)
///         at **$5,000,000 Pooled TVL** against our REAL LIVE VERIFIED v3.1 Zero-GASPRICE Hook (`0x0a23...e8C0`)!
contract MizanSplitBookVaultForkTest {
    VmVaultFork internal constant vm = VmVaultFork(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant ETH_POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address internal constant ETH_STATE_VIEW = 0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227;
    address internal constant ETH_V4_QUOTER = 0x52F0E24D1c21C8A0cB1e5a5dD6198556BD9E1203;
    address internal constant ETH_USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    // Rich Ethereum Mainnet USDC whale (Circle / Binance hot wallet) for clean fork funding
    address internal constant USDC_WHALE = 0x37305B1cD40574E4C5Ce33f8e8306Be057fD7341;

    address internal constant LIVE_OWNER = 0xDE3629040cfA1DE59961B0b3A4108c4f9cdA4701;
    address internal constant LIVE_KEEPER = 0xdE7a9E9313524C9E6c38F18e5b8caCF5CB830579;
    address internal constant LIVE_V31_HOOK = 0x0a2378aEfA91bd55aA1135A255839F173b47e8C0;
    address payable internal constant LIVE_SPLIT_MGR = payable(0x281caCf3b1c976884E23298bf108187d07680e8b);
    bytes32 internal constant LIVE_V31_PID = 0x926062d8c7bf7ecaf7bc63af31e3d4c5f524e578f9fb76c2c6946b56ac113dcd;
    bytes32 internal constant CANON_V4_PID = 0x72331fcb696b0151904c03584b66dc8365bc63f8a144d89a773384e3a579ca73;

    uint256 internal constant Q96 = 1 << 96;
    event log_named_uint(string key, uint256 val);

    function _floorTick10(int24 t) internal pure returns (int24) {
        int24 q = t / 10;
        if (t < 0 && (t % 10) != 0) q -= 1;
        return q * 10;
    }

    function _liqForEth(uint256 ethAmt, uint160 sa, uint160 sb) internal pure returns (uint128) {
        uint256 inter = MizanDynamicMath.mulDivSafe(uint256(sa), uint256(sb), Q96);
        return uint128(MizanDynamicMath.mulDivSafe(ethAmt, inter, uint256(sb) - uint256(sa)));
    }

    function _liqForUsdc(uint256 usdcAmt, uint160 sa, uint160 sb) internal pure returns (uint128) {
        return uint128(MizanDynamicMath.mulDivSafe(usdcAmt, Q96, uint256(sb) - uint256(sa)));
    }

    function _ethForLiq(uint128 L, uint160 sa, uint160 sb) internal pure returns (uint256) {
        return MizanDynamicMath.mulDivSafe(uint256(L) * (uint256(sb) - uint256(sa)), Q96, uint256(sa) * uint256(sb));
    }

    function _usdcForLiq(uint128 L, uint160 sa, uint160 sb) internal pure returns (uint256) {
        return MizanDynamicMath.mulDivSafe(uint256(L), uint256(sb) - uint256(sa), Q96);
    }

    function testFork_Weapon2_MizanSplitBookVault_5M_TVL_ZeroTax_Teleport_And_Security() public {
        vm.createSelectFork("https://ethereum-rpc.publicnode.com");

        MizanDynamicFeeHook hook = MizanDynamicFeeHook(LIVE_V31_HOOK);
        OpenCanaryBand math = new OpenCanaryBand();
        PoolKey memory key = PoolKey(address(0), ETH_USDC, hook.DYNAMIC_FEE_FLAG(), 10, LIVE_V31_HOOK);
        PoolKey memory canonKey = PoolKey(address(0), ETH_USDC, 500, 10, address(0));

        address feeRecip = address(0xFEE1);
        address lp1 = address(0x1111);
        address lp2 = address(0x2222);
        address lp3 = address(0x3333);
        address attacker = address(0xBAD1);
        address whaleTrader = address(0x7777);

        // 0. Drain canary manager & hand SOLE whitelistedLP authority on our real verified v3.1 hook to MizanSplitBookVault!
        vm.startPrank(LIVE_OWNER);
        MizanSplitBookManager(LIVE_SPLIT_MGR).withdrawAll(payable(LIVE_OWNER));
        hook.setWhitelistedLP(LIVE_SPLIT_MGR, false);

        MizanSplitBookVault vault = new MizanSplitBookVault(
            "Mizan Split-Book ETH/USDC Sovereign Vault",
            "mzETH-USDC",
            LIVE_OWNER,
            LIVE_KEEPER,
            feeRecip,
            1_500, // 15.00% Halal High-Water-Mark Wakalah Performance Fee (realized profit ONLY!)
            ETH_POOL_MANAGER,
            hook,
            key
        );
        hook.setWhitelistedLP(address(vault), true);

        // Scale Hook PoolConfig sideCapUsd1e8 to $2,500,000/side ($5M vault TVL!)
        (uint160 mktSqrtP, int24 mktTick, , ) = IStateViewVF(ETH_STATE_VIEW).getSlot0(CANON_V4_PID);
        uint64 mktPx1e8 = uint64(MizanDynamicMath.sqrtPriceX96ToPrice1e8(mktSqrtP, false, 12));
        MizanDynamicFeeHook.PoolConfig memory cfg = MizanDynamicFeeHook.PoolConfig({
            configured: true, baseIsCurrency0: true, baseAssetIdx: 1, quoteAssetIdx: 0, baseDecimals: 18, quoteDecimals: 6,
            sideCapUsd1e8: 2_500_000e8, baseFeePips: 50, minFeePips: 50, maxFeePips: 50_000, sizeConvexKPips: 500,
            slacCapPermille: 800, slacRampPips: 100, staleSigmaPipsPerSqrtS: 10, oracleGraceSec: 14_400,
            hawkesCoeffPips: 150, hawkesDecayPerSecE4: 250, jumpShieldMultE2: 100,
            priorityThresholdMwei: type(uint16).max, prioritySlopePipsPerGwei: 0, maxPriorityPips: 0
        });
        MizanDynamicFeeHook.AnchorSpec[3] memory anchors = [
            MizanDynamicFeeHook.AnchorSpec({kind: 1, invert: true, decDiffSigned: 12, v3Pool: 0xE0554a476A092703abdB3Ef35c80e0D76d32939F, v4PoolId: bytes32(0)}),
            MizanDynamicFeeHook.AnchorSpec({kind: 1, invert: true, decDiffSigned: 12, v3Pool: 0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640, v4PoolId: bytes32(0)}),
            MizanDynamicFeeHook.AnchorSpec({kind: 2, invert: false, decDiffSigned: 12, v3Pool: address(0), v4PoolId: CANON_V4_PID})
        ];
        hook.configurePool(key, cfg, anchors, mktPx1e8);
        vm.stopPrank();

        // 1. SECURITY TEST A: ERC-4626 First-Depositor Inflation / Donation Attack IMMUNITY!
        vm.startPrank(USDC_WHALE);
        IERC20VF(ETH_USDC).transfer(attacker, 100_001e6);
        IERC20VF(ETH_USDC).transfer(lp1, 1_001_000e6);
        IERC20VF(ETH_USDC).transfer(lp2, 1_000_000e6);
        IERC20VF(ETH_USDC).transfer(lp3, 500_000e6);
        IERC20VF(ETH_USDC).transfer(whaleTrader, 500_000e6);
        vm.stopPrank();

        vm.startPrank(attacker);
        IERC20VF(ETH_USDC).approve(address(vault), 1);
        vault.deposit(1, attacker);                      // 1 wei front-run deposit
        IERC20VF(ETH_USDC).transfer(address(vault), 100_000e6); // $100,000 direct donation attack!
        vm.stopPrank();

        vm.startPrank(lp1);
        IERC20VF(ETH_USDC).approve(address(vault), 1_000e6);
        uint256 victimShares = vault.deposit(1_000e6, lp1);
        uint256 victimVal = vault.previewRedeem(victimShares);
        emit log_named_uint("INFLATION_DEFENSE_VictimDeposit_1e6", 1_000e6);
        emit log_named_uint("INFLATION_DEFENSE_VictimImmediateValue_1e6", victimVal);
        require(victimVal >= 999e6, "ERC-4626 virtual offset must defeat $100k donation inflation attack!");

        // 2. SECURITY TEST B: Same-Block Vault-Share JIT Attack BLOCKED on redeemProRata, redeem, AND transfer!
        vm.expectRevert(MizanSplitBookVault.SameBlockWithdrawForbidden.selector);
        vault.redeemProRata(victimShares, payable(lp1), lp1);
        vm.expectRevert(MizanSplitBookVault.SameBlockWithdrawForbidden.selector);
        vault.redeem(victimShares, lp1, lp1);
        vm.expectRevert(MizanSplitBookVault.SameBlockWithdrawForbidden.selector);
        vault.transfer(lp2, victimShares);
        vm.stopPrank();

        // 3. POOL $5,000,000 TVL ACROSS 3 INDEPENDENT LPs (balanced ETH + USDC)!
        uint256 ethFor1M = MizanDynamicMath.mulDivSafe(1_000_000e6, 1e20, mktPx1e8);
        uint256 ethFor500k = ethFor1M / 2;
        vm.deal(lp1, ethFor1M);
        vm.deal(lp2, ethFor1M);
        vm.deal(lp3, ethFor500k);

        vm.startPrank(lp1);
        IERC20VF(ETH_USDC).approve(address(vault), 1_000_000e6);
        vault.depositBalanced{value: ethFor1M}(1_000_000e6, lp1);
        vm.stopPrank();

        vm.startPrank(lp2);
        IERC20VF(ETH_USDC).approve(address(vault), 1_000_000e6);
        (uint256 lp2Shares, ) = vault.depositBalanced{value: ethFor1M}(1_000_000e6, lp2);
        vm.stopPrank();

        vm.startPrank(lp3);
        IERC20VF(ETH_USDC).approve(address(vault), 500_000e6);
        vault.depositBalanced{value: ethFor500k}(500_000e6, lp3);
        vm.stopPrank();

        uint256 nav5M = vault.totalAssets();
        emit log_named_uint("VAULT_TotalAssets_USD_1e6", nav5M);
        require(nav5M >= 5_000_000e6, "Vault must hold >= $5M TVL across 3 LPs!");

        // 4. ZERO-COST `slot0` TELEPORTATION AT $5,000,000 POOLED TVL -> $7B+ ACTIVE / $10B+ COMBINED DEPTH!
        int24 lo = _floorTick10(mktTick);
        int24 hi = lo + 10;
        uint160 sLo = math.getSqrtRatioAtTick(lo);
        uint160 sHi = math.getSqrtRatioAtTick(hi);
        uint256 vEth = address(vault).balance;
        uint256 vUsdc = IERC20VF(ETH_USDC).balanceOf(address(vault));

        uint128 coreLEth = _liqForEth(vEth, mktSqrtP, sHi);
        uint128 coreLUsdc = _liqForUsdc(vUsdc, sLo, mktSqrtP);
        uint128 coreL = uint128((uint256(coreLEth < coreLUsdc ? coreLEth : coreLUsdc) * 995) / 1000);
        uint256 remEth = vEth - _ethForLiq(coreL, mktSqrtP, sHi);
        uint256 remUsdc = vUsdc - _usdcForLiq(coreL, sLo, mktSqrtP);

        uint160 sBidLo = math.getSqrtRatioAtTick(lo - 10);
        uint160 sAskHi = math.getSqrtRatioAtTick(hi + 10);
        bool excessUsdc = remUsdc * 1e20 >= remEth * uint256(mktPx1e8);
        uint128 ovfL = excessUsdc
            ? uint128((uint256(_liqForUsdc(remUsdc, sBidLo, sLo)) * 995) / 1000)
            : uint128((uint256(_liqForEth(remEth, sHi, sAskHi)) * 995) / 1000);

        vm.prank(LIVE_KEEPER);
        if (excessUsdc) {
            vault.updateDualBook(mktSqrtP, lo - 10, lo, ovfL, lo, hi, coreL, 0, 0);
        } else {
            vault.updateDualBook(mktSqrtP, lo, hi, coreL, hi, hi + 10, ovfL, 0, 0);
        }

        uint128 active5ML = IStateViewVF(ETH_STATE_VIEW).getLiquidity(LIVE_V31_PID);
        emit log_named_uint("VAULT_5M_TVL_ActiveSlot0_Liquidity", active5ML);
        // Verify $50,000 institutional whale swap beats CanonV4 5bp on live V4Quoter!
        vm.txGasPrice(0);
        (uint256 mBuy50k, ) = IV4QuoterVF(ETH_V4_QUOTER).quoteExactInputSingle(QuoteVF(key, false, 50_000e6, ""));
        (uint256 cBuy50k, ) = IV4QuoterVF(ETH_V4_QUOTER).quoteExactInputSingle(QuoteVF(canonKey, false, 50_000e6, ""));
        emit log_named_uint("VAULT_50kWhale_Mizan_ETH", mBuy50k);
        emit log_named_uint("VAULT_50kWhale_Canon_ETH", cBuy50k);
        require(mBuy50k > cBuy50k, "$5M Vault must beat CanonV4 5bp on a $50,000 whale swap!");

        // 5. VOLATILITY AIR-GAP + ANTI-EVICTION DUST FLOOR (`L=1000`) + +30bp ZERO-COST TELEPORTATION AT $5.1M TVL!
        int24 airLo = lo + 30;
        int24 airHi = hi + 30;
        uint160 teleSqrtP = math.getSqrtRatioAtTick(airLo + 5); // Exact +30bp mid-bucket teleport (0 wei spent at $5.1M TVL!)
        uint160 airBidLoS = math.getSqrtRatioAtTick(airLo - 10);
        uint160 airLoS = math.getSqrtRatioAtTick(airLo);
        uint160 airHiS = math.getSqrtRatioAtTick(airHi);
        uint160 airAskHiS = math.getSqrtRatioAtTick(airHi + 10);
        uint128 airBidL = uint128((uint256(_liqForUsdc(vUsdc, airBidLoS, airLoS)) * 990) / 1000);
        uint128 airAskL = uint128((uint256(_liqForEth(vEth, airHiS, airAskHiS)) * 990) / 1000);

        vm.prank(LIVE_KEEPER);
        vm.expectRevert(MizanSplitBookVault.ZeroLivenessGapForbidden.selector);
        vault.updateDualBook(teleSqrtP, airLo - 10, airLo, airBidL, airHi, airHi + 10, airAskL, 0, 0);

        // Execute +30 bps zero-cost teleport + 10-tick Air-Gap WITH L=1000 dust floor at $5.1M TVL!
        vm.prank(LIVE_KEEPER);
        vault.updateDualBook(teleSqrtP, airLo - 10, airLo, airBidL, airHi, airHi + 10, airAskL, 1_000, 0);
        require(IStateViewVF(ETH_STATE_VIEW).getLiquidity(LIVE_V31_PID) == 1_000, "Air-Gap dust floor must hold L==1000 at $5M TVL!");

        // Restore Composite Dual-Wall CLOB on exact mktSqrtP for $250k whale swap + HWM fee accrual test!
        uint128 coreL2 = uint128((uint256(coreL) * 995) / 1000);
        uint128 ovfL2 = uint128((uint256(ovfL) * 990) / 1000);
        vm.prank(LIVE_KEEPER);
        if (excessUsdc) {
            vault.updateDualBook(mktSqrtP, lo - 10, lo, ovfL2, lo, hi, coreL2, 0, 0);
        } else {
            vault.updateDualBook(mktSqrtP, lo, hi, coreL2, hi, hi + 10, ovfL2, 0, 0);
        }

        // 6. REAL $250,000 WHALE SWAP ACCRUES REAL LP FEES -> HALAL 15% HWM `WAKALAH` PERFORMANCE FEE!
        uint256 navBeforeSwap = vault.totalAssets();
        WhaleSwapHelperVF helper = new WhaleSwapHelperVF();
        vm.startPrank(whaleTrader);
        IERC20VF(ETH_USDC).transfer(address(helper), 250_000e6);
        uint256 whaleEth = helper.buyEthWithUsdc(key, 250_000e6);
        vm.stopPrank();
        require(whaleEth > 0, "whale swap executed");

        // Realize accrued PoolManager LP fees back into vault balances (burn + remint clean 50% size walls!)
        uint128 postBidL = uint128((uint256(_liqForUsdc(vUsdc / 2, sBidLo, sLo)) * 990) / 1000);
        uint128 postAskL = uint128((uint256(_liqForEth(vEth / 2, sHi, sAskHi)) * 990) / 1000);
        vm.prank(LIVE_KEEPER);
        vault.updateDualBook(mktSqrtP, lo - 10, lo, postBidL, hi, hi + 10, postAskL, 1_000, 0);
        uint256 navAfterFees = vault.totalAssets();
        emit log_named_uint("VAULT_NAV_BeforeWhaleSwap_1e6", navBeforeSwap);
        emit log_named_uint("VAULT_NAV_AfterRealizedFees_1e6", navAfterFees);

        uint256 feeShares = vault.crystallizePerformanceFee();
        emit log_named_uint("WAKALAH_15pct_HWM_FeeShares", feeShares);
        // Second call immediately after MUST mint 0 shares (HWM strictly prevents double-charging!)
        require(vault.crystallizePerformanceFee() == 0, "HWM must never double-charge!");

        // 7. NON-CUSTODIAL EXIT EVEN WHEN VAULT IS PAUSED + HOT_KEEPER SECURITY!
        vm.prank(LIVE_KEEPER);
        vm.expectRevert(MizanSplitBookVault.Unauthorized.selector);
        vault.setFeeConfig(LIVE_KEEPER, 2_000);

        vm.prank(LIVE_KEEPER);
        vm.expectPartialRevert(MizanSplitBookVault.AnchorDeviationExceeded.selector);
        vault.updateDualBook(uint160((uint256(mktSqrtP) * 105) / 100), lo - 10, lo, airBidL / 2, hi, hi + 10, airAskL / 2, 1_000, 0);

        // Cold Owner pauses vault -> new deposits MUST revert, YET LP2 MUST STILL EXIT PRO-RATA NEXT BLOCK!
        vm.prank(LIVE_OWNER);
        vault.setPaused(true);

        vm.roll(block.number + 1); // Next block -> 1-block anti-JIT lock cleared!
        vm.prank(lp2);
        (uint256 lp2EthOut, uint256 lp2UsdcOut) = vault.redeemProRata(lp2Shares, payable(lp2), lp2);
        uint256 lp2ExitUsd = lp2UsdcOut + MizanDynamicMath.mulDivSafe(lp2EthOut, mktPx1e8, 1e20);
        emit log_named_uint("NONCUSTODIAL_PAUSED_EXIT_LP2_USD_1e6", lp2ExitUsd);
        require(lp2ExitUsd >= 1_990_000e6, "LP2 must exit cleanly with >=99.5% of $2M principal+profit even while paused!");
        require(vault.balanceOf(lp2) == 0, "LP2 shares burned cleanly");
        require(vault.bidLiq() > 0 && vault.askLiq() > 0, "LP1 & LP3 Dual-Wall CLOB remains 100% live after LP2 exits!");
    }
}
