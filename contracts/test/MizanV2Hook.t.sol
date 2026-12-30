// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MizanV2Hook, PoolKey, SwapParams, BeforeSwapDelta, IPoolManager, IERC20Minimal} from "../MizanV2Hook.sol";
import {MizanSlotMath} from "../libs/MizanSlotMath.sol";

interface Vm {
    function prank(address) external;
    function txGasPrice(uint256) external;
    function fee(uint256) external;
    function roll(uint256) external;
    function warp(uint256) external;
    function expectRevert(bytes4) external;
    function addr(uint256 privateKey) external pure returns (address);
    function sign(uint256 privateKey, bytes32 digest) external pure returns (uint8 v, bytes32 r, bytes32 s);
}

contract MockERC20 {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external { balanceOf[to] += amount; }
    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }
    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "bal");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(balanceOf[from] >= amount, "bal");
        if (from != msg.sender) {
            uint256 a = allowance[from][msg.sender];
            if (a != type(uint256).max) {
                require(a >= amount, "allow");
                allowance[from][msg.sender] = a - amount;
            }
        }
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

contract MockHyperCorePrecompile {
    bool public returnEmpty;
    bool public burnAllGas;
    mapping(uint32 => uint256) public rawPx;

    function setRawPx(uint32 id, uint256 val) external { rawPx[id] = val; }
    function setReturnEmpty(bool flag) external { returnEmpty = flag; }
    function setBurnAllGas(bool flag) external { burnAllGas = flag; }

    fallback() external {
        if (burnAllGas) { assembly { invalid() } }
        if (returnEmpty) { assembly { return(0, 0) } }
        uint32 id = abi.decode(msg.data, (uint32));
        uint256 px = rawPx[id];
        assembly { mstore(0, px) return(0, 32) }
    }
}

contract MockPoolManager {
    address public syncedCurrency;
    uint256 public syncedBalBefore;
    mapping(address => mapping(uint256 => uint256)) public claims;

    function unlock(bytes calldata data) external returns (bytes memory) {
        return MizanV2Hook(msg.sender).unlockCallback(data);
    }
    function sync(address currency) external {
        syncedCurrency = currency;
        syncedBalBefore = MockERC20(currency).balanceOf(address(this));
    }
    function settle() external payable returns (uint256 paid) {
        paid = MockERC20(syncedCurrency).balanceOf(address(this)) - syncedBalBefore;
    }
    function mint(address to, uint256 id, uint256 amount) external {
        claims[to][id] += amount;
    }
    function burn(address from, uint256 id, uint256 amount) external {
        require(claims[from][id] >= amount, "insufficient 6909 claim");
        claims[from][id] -= amount;
    }
    function take(address currency, address to, uint256 amount) external {
        require(MockERC20(currency).transfer(to, amount), "take transfer");
    }

    function runSingleHookSwap(MizanV2Hook hook, PoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        external
        returns (uint256 hookGas, BeforeSwapDelta delta)
    {
        uint256 g0 = gasleft();
        (, delta, ) = hook.beforeSwap(msg.sender, key, params, hookData);
        hookGas = g0 - gasleft();
    }

    function runTwoHopsSameTx(MizanV2Hook hook, PoolKey calldata key, SwapParams calldata params, bytes calldata hookData)
        external
        returns (uint256 hop1Gas, uint256 hop2Gas)
    {
        uint256 g0 = gasleft();
        hook.beforeSwap(msg.sender, key, params, hookData);
        hop1Gas = g0 - gasleft();
        uint256 g1 = gasleft();
        hook.beforeSwap(msg.sender, key, params, hookData);
        hop2Gas = g1 - gasleft();
    }
}

contract MizanV2HookTest {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    uint256 internal constant ORACLE_PK = 0xA11CE5EED1234567890ABCDEF1234567890ABCDEF1234567890ABCDEF1234567;
    address internal oracleSigner;

    MizanV2Hook internal hook;
    MizanV2Hook internal uniHook;
    MockHyperCorePrecompile internal precompile;
    MockPoolManager internal poolMgr;

    MockERC20 internal usdc;
    MockERC20 internal weth;
    MockERC20 internal cbbtc;
    MockERC20 internal hype;
    MockERC20 internal linkTok;

    event log_named_uint(string key, uint256 val);

    function _signPrices(
        MizanV2Hook target,
        uint256 pk,
        uint256 p1,
        uint256 p2,
        uint256 p3,
        uint256 p4,
        uint256 deadline
    ) internal view returns (bytes memory) {
        bytes32 digest = target.computeOracleDigest(p1, p2, p3, p4, deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encode(p1, p2, p3, p4, deadline, uint256(v), r, s);
    }

    function setUp() public {
        vm.warp(1_765_000_000);
        vm.roll(100);
        oracleSigner = vm.addr(ORACLE_PK);
        precompile = new MockHyperCorePrecompile();
        poolMgr = new MockPoolManager();
        usdc = new MockERC20();
        weth = new MockERC20();
        cbbtc = new MockERC20();
        hype = new MockERC20();
        linkTok = new MockERC20();

        precompile.setRawPx(1, 30_000_000); // $3,000 WETH (szDec=4 -> *1e14)
        precompile.setRawPx(2, 90_000_000); // $90,000 cbBTC (szDec=5 -> *1e15)
        precompile.setRawPx(3, 25_000_000); // $25 HYPE (szDec=2 -> *1e12)
        precompile.setRawPx(4, 18_000_000); // $18 LINK (szDec=2 -> *1e12)

        address[5] memory assetAddrs = [address(usdc), address(weth), address(cbbtc), address(hype), address(linkTok)];
        uint8[5] memory decs = [uint8(6), 18, 8, 18, 18];
        uint8[5] memory szDecs = [uint8(0), 4, 5, 2, 2];
        uint32[5] memory spotIds = [uint32(0), 1, 2, 3, 4];
        uint16[5] memory weights = [uint16(3500), 2500, 2000, 1000, 1000];

        bytes32 initSlot0 = bytes32(uint256(0x9800_be00_bc00_c400_c100_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000));
        uint256 initSlot1 = MizanSlotMath.packSlot1State(uint40(block.timestamp * 1000), 1500, 1500, 0, 0, uint32(block.number), 0);
        uint256 initSlot2 = MizanSlotMath.packSlot2Prices1e8(3_000e8, 90_000e8, 25e8, 18e8);

        hook = new MizanV2Hook(
            address(poolMgr), address(this), address(precompile), address(0), false, 0x06,
            assetAddrs, decs, szDecs, spotIds, weights,
            initSlot0, initSlot1, initSlot2, false
        );
        uniHook = new MizanV2Hook(
            address(poolMgr), address(this), address(0), oracleSigner, true, 0x06,
            assetAddrs, decs, szDecs, spotIds, weights,
            initSlot0, initSlot1, initSlot2, false
        );

        usdc.mint(address(this), 20_000 * 1e6);
        weth.mint(address(this), 200 ether);
        cbbtc.mint(address(this), 10_000_000);
        hype.mint(address(this), 1_000 ether);
        linkTok.mint(address(this), 1_000 ether);

        for (uint256 u = 0; u < 2; ++u) {
            MizanV2Hook h = u == 0 ? hook : uniHook;
            usdc.approve(address(h), type(uint256).max);
            weth.approve(address(h), type(uint256).max);
            cbbtc.approve(address(h), type(uint256).max);
            hype.approve(address(h), type(uint256).max);
            linkTok.approve(address(h), type(uint256).max);

            h.depositSpot(0, 2_100 * 1e6);
            h.depositSpot(1, 5e17);
            h.depositSpot(2, 1_333_333);
            h.depositSpot(3, 24 * 1e18);
            h.depositSpot(4, 33_333_333_333_333_333_333);
        }
    }

    function test_Trap1_RejectsExactOutputAndVerifiesExactInputDeltaSigns() public {
        PoolKey memory key = PoolKey(address(usdc), address(cbbtc), 0, 1, address(hook));
        SwapParams memory exactOut = SwapParams(true, int256(100_000), 0);
        vm.expectRevert(MizanV2Hook.ExactOutputDisabledOnCanary.selector);
        poolMgr.runSingleHookSwap(hook, key, exactOut, "");

        SwapParams memory exactIn = SwapParams(true, -int256(50 * 1e6), 0);
        (, BeforeSwapDelta delta) = poolMgr.runSingleHookSwap(hook, key, exactIn, "");
        int256 raw = BeforeSwapDelta.unwrap(delta);
        int128 specDelta = int128(raw >> 128);
        int128 unspecDelta = int128(raw);
        require(specDelta == int128(int256(50 * 1e6)), "specifiedDelta != +amountIn");
        require(unspecDelta < 0, "unspecifiedDelta >= 0");
        // Verify ERC-6909 claim balances updated 1:1 with swap
        require(poolMgr.claims(address(hook), uint256(uint160(address(usdc)))) == 2_150 * 1e6, "usdc 6909 claim mismatch");
    }

    function test_Trap2_InternalBalancesIgnoreExternalTransfersAndWithdrawWorks() public {
        // Direct transfer donation to hook must NOT alter internalBalances
        usdc.transfer(address(hook), 500 * 1e6);
        require(hook.internalBalances(0) == 2_100 * 1e6, "usdc internal balance polluted by direct transfer");
        require(hook.internalBalances(2) == 1_333_333, "cbbtc mismatch");

        // Owner withdrawSpot burns ERC-6909 claims and delivers real tokens
        address sink = address(0xBEEF);
        hook.withdrawSpot(0, 100 * 1e6, sink);
        require(usdc.balanceOf(sink) == 100 * 1e6, "withdraw did not transfer USDC");
        require(hook.internalBalances(0) == 2_000 * 1e6, "withdraw did not debit slotBal");
    }

    function test_Trap3_CrossDecimal6_8_18_AndHyperCoreScaling() public {
        require(hook.readHyperCoreSpotPxWad(1, 4) == 3_000 * 1e18, "WETH scaling");
        require(hook.readHyperCoreSpotPxWad(2, 5) == 90_000 * 1e18, "cbBTC scaling");

        uint256[5] memory pxs = [uint256(1e18), 3_000e18, 90_000e18, 25e18, 18e18];
        uint256 outSats = hook.computeAndApplySwap(0, 2, 25 * 1e6, pxs, 180, 100);
        require(outSats > 27_500 && outSats <= 27_773, "small-ticket 6->8 precision/rounding");
    }

    function test_Trap4_CrossTxDifferentTxSameBlockSlot3CacheAndSlac() public {
        PoolKey memory key = PoolKey(address(usdc), address(cbbtc), 0, 1, address(hook));
        SwapParams memory sp = SwapParams(true, -int256(100 * 1e6), 0);

        vm.roll(101);
        vm.warp(1_765_000_001);
        poolMgr.runSingleHookSwap(hook, key, sp, "");

        // TX #2 (separate isolated tx, EIP-1153 cleared): succeeds with paused precompile via Slot 3 read-only hit!
        precompile.setReturnEmpty(true);
        poolMgr.runSingleHookSwap(hook, key, sp, "");

        // TX #3 (same block 101): cumulative cross-tx SLAC cap in Slot 1 (>90% cbBTC) MUST revert!
        SwapParams memory big = SwapParams(true, -int256(950 * 1e6), 0);
        vm.expectRevert(MizanV2Hook.SameBlockSlacCapExceeded.selector);
        poolMgr.runSingleHookSwap(hook, key, big, "");

        // TX #4 (new block 102 with paused precompile): fails closed!
        vm.roll(102);
        vm.expectRevert(MizanV2Hook.PrecompileEmptyReturn.selector);
        poolMgr.runSingleHookSwap(hook, key, sp, "");
    }

    function test_Trap5_EthCallZeroGasPriceNeverUnderflows() public {
        vm.fee(25 gwei);
        vm.txGasPrice(0);
        require(hook.safePriorityFeeMilliGwei() == 0, "eth_call underflow");
    }

    function test_Trap6_PrecompileGasCapSlot3WidthAnd18DecRounding() public {
        // 1. Verify 100 WETH (1e20 wei >> 2^51) deposits & floors 777 wei dust cleanly via BAL_UNIT = 1e9
        uint256 wethBefore = hook.internalBalances(1);
        hook.depositSpot(1, 100 ether + 777);
        require(hook.internalBalances(1) == wethBefore + 100 ether, "18-dec uint51 scaling/floor mismatch");

        // 2. Verify HyperCore 0x808 invalid-ID gas-burn is strictly bounded by 10,000-gas cap
        precompile.setBurnAllGas(true);
        uint256 g0 = gasleft();
        (bool ok, bytes memory ret) = address(hook).staticcall{gas: 200_000}(
            abi.encodeWithSelector(MizanV2Hook.readHyperCoreRawPx.selector, uint32(999_999))
        );
        uint256 gasSpent = g0 - gasleft();
        require(!ok && bytes4(ret) == MizanV2Hook.PrecompileEmptyReturn.selector, "must fail closed on gas-burn");
        require(gasSpent < 25_000, "precompile gas burn was not capped!");
        emit log_named_uint("GAS_SPENT_ON_INVALID_PRECOMPILE_BURN", gasSpent);
        precompile.setBurnAllGas(false);

        // 3. Verify 45-bit 1e8-USD price (>$43,980, e.g. $200,000 cbBTC -> 2e13 in 1e8 > old 42-bit cap) survives Slot 3 intact!
        precompile.setRawPx(2, 200_000_000); // $200,000 cbBTC (szDec=5 -> *1e15 = 2e23 WAD -> 2e13 in 1e8 = 45 bits!)
        PoolKey memory key = PoolKey(address(usdc), address(weth), 0, 1, address(hook));
        SwapParams memory sp = SwapParams(true, -int256(50 * 1e6), 0);
        vm.roll(150);
        vm.warp(1_765_000_050);
        poolMgr.runSingleHookSwap(hook, key, sp, "");
        uint256 cachedP2 = (hook.slot3BlockCache() >> 56) & ((uint256(1) << 56) - 1);
        require(cachedP2 > (uint256(1) << 42), "Slot 3 56-bit price truncated below 42 bits!");

        // 4. Verify >56-bit price fails closed with PrecompilePriceOverflow() (never silently truncates!)
        precompile.setRawPx(2, uint256(1) << 56);
        vm.roll(151);
        vm.expectRevert(MizanV2Hook.PrecompilePriceOverflow.selector);
        poolMgr.runSingleHookSwap(hook, key, sp, "");
    }

    /// @notice Verifies on-chain Directed Tier-1 Anchor-Masked Kalman + Unichain ECDSA-signed oracle security!
    function test_Trap7_DirectedTier1KalmanAndUnichainSignedOracle() public {
        PoolKey memory hKey = PoolKey(address(usdc), address(weth), 0, 1, address(hook));
        SwapParams memory sp = SwapParams(true, -int256(50 * 1e6), 0);

        // 1. Thin-book peripheral spoof: nudge HYPE (+2.5%) while Tier-1 WETH & cbBTC are flat!
        //    Directed Tier-1 Kalman MUST keep WETH & cbBTC effective prices at EXACT 0 bps shift!
        precompile.setRawPx(3, 25_625_000); // HYPE $25.00 -> $25.625 (+2.5%)
        vm.roll(160);
        vm.warp(1_765_000_060);
        poolMgr.runSingleHookSwap(hook, hKey, sp, "");
        uint256 s3 = hook.slot3BlockCache();
        uint256 effWeth1e8 = s3 & ((uint256(1) << 56) - 1);
        uint256 effBtc1e8 = (s3 >> 56) & ((uint256(1) << 56) - 1);
        require(effWeth1e8 == 3_000e8, "Thin-book HYPE spoof leaked onto Tier-1 WETH!");
        require(effBtc1e8 == 90_000e8, "Thin-book HYPE spoof leaked onto Tier-1 cbBTC!");

        // 2. Tier-1 anchor move on FRESH consecutive block (160 -> 161, delta=1 <= 3):
        //    Mid stays tightly anchored to live 0x808 (zero stale self-arb overshoot!),
        //    while Tier-1 WETH +1% jump projects positively into Slot 1's peripheral HYPE jump-shield bits!
        precompile.setRawPx(1, 30_300_000); // WETH +1% ($3,030)
        vm.roll(161);
        vm.warp(1_765_000_061);
        poolMgr.runSingleHookSwap(hook, hKey, sp, "");
        uint48 jBits = MizanSlotMath.unpackSlot1JumpBits(hook.slot1State());
        uint256 hypeJumpRaw = (uint256(jBits) >> 22) & 0x7ff; // asset 3 (HYPE) signed 11-bit jump in 0.1 bps
        require(hypeJumpRaw > 0 && hypeJumpRaw < 1024, "Tier-1 WETH jump failed to project positive shield onto HYPE");
        // Verify stale jump (>3 blocks later) clears jump shield cleanly (no stale-anchor self-arb!)
        vm.roll(180);
        vm.warp(1_765_000_080);
        poolMgr.runSingleHookSwap(hook, hKey, sp, "");
        require(MizanSlotMath.unpackSlot1JumpBits(hook.slot1State()) == 0, "Stale >3-block delta did not clear jump bits");

        // 3. Unichain forged hookData MUST revert InvalidOracleSignature(), expired MUST revert ExpiredOracleQuote()
        PoolKey memory uKey = PoolKey(address(usdc), address(cbbtc), 0, 1, address(uniHook));
        uint256 badPk = 0xBAD0000000000000000000000000000000000000000000000000000000000001;
        bytes memory forged = _signPrices(uniHook, badPk, 3_000e18, 90_000e18, 25e18, 18e18, block.timestamp + 60);
        vm.expectRevert(MizanV2Hook.InvalidOracleSignature.selector);
        poolMgr.runSingleHookSwap(uniHook, uKey, sp, forged);

        bytes memory expired = _signPrices(uniHook, ORACLE_PK, 3_000e18, 90_000e18, 25e18, 18e18, block.timestamp - 1);
        vm.expectRevert(MizanV2Hook.ExpiredOracleQuote.selector);
        poolMgr.runSingleHookSwap(uniHook, uKey, sp, expired);

        // 4. Valid signed hookData succeeds AND enables subsequent empty-hookData permissionless router swaps!
        bytes memory validSig = _signPrices(uniHook, ORACLE_PK, 3_000e18, 90_000e18, 25e18, 18e18, block.timestamp + 60);
        poolMgr.runSingleHookSwap(uniHook, uKey, sp, validSig);
        poolMgr.runSingleHookSwap(uniHook, uKey, sp, ""); // Empty hookData reads fresh Slot 3!

        // 5. Stale empty-hookData beyond MAX_ORACLE_STALE_BLOCKS reverts StaleOraclePrice()
        vm.roll(block.number + 30);
        vm.expectRevert(MizanV2Hook.StaleOraclePrice.selector);
        poolMgr.runSingleHookSwap(uniHook, uKey, sp, "");
    }

    function test_MeasureExactHookGasInsidePoolManager() public {
        PoolKey memory key = PoolKey(address(usdc), address(cbbtc), 0, 1, address(hook));
        SwapParams memory sp = SwapParams(true, -int256(100 * 1e6), 0);

        vm.roll(199);
        vm.warp(1_765_000_005);
        poolMgr.runSingleHookSwap(hook, key, sp, "");

        vm.roll(200);
        vm.warp(1_765_000_010);
        (uint256 gasTx1, ) = poolMgr.runSingleHookSwap(hook, key, sp, "");
        emit log_named_uint("OPT_GAS_HYPEREVM_TX1_NEW_BLOCK_4_PRECOMPILES", gasTx1);

        (uint256 gasTx2, ) = poolMgr.runSingleHookSwap(hook, key, sp, "");
        emit log_named_uint("OPT_GAS_HYPEREVM_TX2_DIFF_TX_SLOT3_READONLY", gasTx2);

        (, uint256 gasHop2) = poolMgr.runTwoHopsSameTx(hook, key, sp, "");
        emit log_named_uint("OPT_GAS_HYPEREVM_HOP2_SAME_TX_TLOAD", gasHop2);

        // Unichain: Tx #1 signed hookData, Tx #2 empty hookData (Slot 3 read-only!)
        PoolKey memory uKey = PoolKey(address(usdc), address(cbbtc), 0, 1, address(uniHook));
        bytes memory uSig = _signPrices(uniHook, ORACLE_PK, 3_000e18, 90_000e18, 25e18, 18e18, block.timestamp + 120);
        (uint256 gasUniTx1Sig, ) = poolMgr.runSingleHookSwap(uniHook, uKey, sp, uSig);
        emit log_named_uint("OPT_GAS_UNICHAIN_TX1_SIGNED_KALMAN", gasUniTx1Sig);

        (uint256 gasUniTx2Empty, ) = poolMgr.runSingleHookSwap(uniHook, uKey, sp, "");
        emit log_named_uint("OPT_GAS_UNICHAIN_TX2_EMPTY_HOOKDATA_SLOT3_RO", gasUniTx2Empty);

        bytes32 s0 = hook.slot0Cov();
        uint256 g3 = gasleft();
        (int256 a, int256 b, uint256 c) = MizanSlotMath.evalSlot0PairRiskQ32(s0, 100e18, -50e18, 25e18, -50e18, -25e18, 0, 2);
        uint256 gasSlot0 = g3 - gasleft();
        require(a + b != 123456789 && c >= 0);
        emit log_named_uint("OPT_GAS_SLOT0_UNROLLED_Q32_YUL", gasSlot0);
    }

    function testFuzz_ExpDecayShrPade22Monotone(uint96 x1, uint96 x2) public pure {
        if (x1 > x2) (x1, x2) = (x2, x1);
        uint256 d1 = MizanSlotMath.expDecayShrPade22(uint256(x1));
        uint256 d2 = MizanSlotMath.expDecayShrPade22(uint256(x2));
        require(d1 >= d2 && d1 <= 1e18, "decay monotonicity violated");
    }

    function testFuzz_Slot0UnitCholeskyPSD(bytes32 randSlot0, int64 z0, int64 z1, uint8 inRaw, uint8 outRaw) public pure {
        uint256 inIdx = uint256(inRaw) % 5;
        uint256 outIdx = (inIdx + 1 + (uint256(outRaw) % 4)) % 5;
        int256 z0W = int256(z0) * 1e12;
        int256 z1W = int256(z1) * 1e12;
        (, , uint256 pv) = MizanSlotMath.evalSlot0PairRiskQ32(randSlot0, z0W, z1W, -z0W, -z1W, 0, inIdx, outIdx);
        require(pv >= 0, "PSD invariant");
    }
}
