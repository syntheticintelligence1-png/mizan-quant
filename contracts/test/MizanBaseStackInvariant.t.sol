// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {
    MizanOmnibusV3Hook,
    IPoolManagerV3H,
    PoolKey,
    SwapParams
} from "../MizanOmnibusV3Hook.sol";
import {MizanCloneFactory} from "../MizanCloneFactory.sol";
import {MizanAlphaVaultV2} from "../MizanAlphaVaultV2.sol";

struct FuzzSelectorInv {
    address addr;
    bytes4[] selectors;
}

interface VmInv {
    function createSelectFork(string calldata urlOrAlias) external returns (uint256);
    function startPrank(address msgSender) external;
    function stopPrank() external;
    function prank(address msgSender) external;
    function deal(address who, uint256 newBalance) external;
    function snapshotState() external returns (uint256);
    function revertToState(uint256) external returns (bool);
}

interface IERC20Inv {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
}

interface IWETHInv is IERC20Inv {
    function deposit() external payable;
}

interface IStateViewInv {
    function getSlot0(bytes32 poolId)
        external
        view
        returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee);
    function getLiquidity(bytes32 poolId) external view returns (uint128);
}

contract InvariantSwapper {
    address internal constant PM = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    uint160 internal constant MIN_SQRT_PLUS_1 = 4295128740;
    uint160 internal constant MAX_SQRT_MINUS_1 = 1461446703485210103287273052203988822378723970341;

    receive() external payable {}

    function swapExactIn(PoolKey memory key, bool zeroForOne, uint128 amtIn) external returns (uint256 amtOut) {
        bytes memory res = IPoolManagerV3H(PM).unlock(abi.encode(key, zeroForOne, amtIn, msg.sender));
        amtOut = abi.decode(res, (uint256));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == PM, "only PM");
        (PoolKey memory key, bool zfo, uint128 amtIn, address caller) =
            abi.decode(data, (PoolKey, bool, uint128, address));
        uint160 lim = zfo ? MIN_SQRT_PLUS_1 : MAX_SQRT_MINUS_1;
        int256 sd = IPoolManagerV3H(PM).swap(key, SwapParams(zfo, -int256(uint256(amtIn)), lim), "");
        int128 d0 = int128(sd >> 128);
        int128 d1 = int128(sd);
        uint256 outAmt;
        if (d0 < 0) {
            uint256 owe = uint256(int256(-d0));
            IPoolManagerV3H(PM).sync(key.currency0);
            require(IERC20Inv(key.currency0).transfer(PM, owe), "t0");
            IPoolManagerV3H(PM).settle();
        } else if (d0 > 0) {
            outAmt = uint256(int256(d0));
            IPoolManagerV3H(PM).take(key.currency0, caller, outAmt);
        }
        if (d1 < 0) {
            uint256 owe = uint256(int256(-d1));
            IPoolManagerV3H(PM).sync(key.currency1);
            require(IERC20Inv(key.currency1).transfer(PM, owe), "t1");
            IPoolManagerV3H(PM).settle();
        } else if (d1 > 0) {
            outAmt = uint256(int256(d1));
            IPoolManagerV3H(PM).take(key.currency1, caller, outAmt);
        }
        return abi.encode(outAmt);
    }
}

contract MizanBaseStackHandler {
    VmInv internal constant vm = VmInv(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant PM          = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    address internal constant BASE_WETH   = 0x4200000000000000000000000000000000000006;
    address internal constant BASE_USDC   = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant BASE_TAO    = 0xf3081494B87e8D5fb7960f066E931D1D0e6E3d67;
    address internal constant BASE_AERO   = 0x940181a94A35A4569E4529A3CDfB74e38FD98631;
    address internal constant BASE_UNI    = 0xc3De830EA07524a0761646a6a4e4be0e114a3C83;

    address internal constant BASE_AAVE   = 0x63706e401c06ac8513145b7687A14804d17f814b;
    address internal constant BASE_MORPHO = 0xBAa5CC21fd487B8Fcc2F632f3F4E8D37262a0842;
    address internal constant BASE_CBETH  = 0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22;
    address internal constant BASE_WSTETH = 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452;
    address internal constant BASE_VVV    = 0xacfE6019Ed1A7Dc6f7B508C02d1b04ec88cC21bf;

    address internal constant V3_WETH_USDC_5BP  = 0xd0b53D9277642d899DF5C87A3966A349A798F224;
    address internal constant V3_AERO_WETH_30BP = 0x3d5D143381916280ff91407FeBEB52f2b60f33Cf;
    address internal constant V3_TAO_WETH_30BP  = 0x82dD34C6631C286cDD1dB16f2c232f60E402Dd5A;
    address internal constant V3_UNI_WETH_30BP  = 0xBa4325479cC8BE38255a0F5212dB672C134b1D78;

    MizanOmnibusV3Hook public immutable hook;
    MizanCloneFactory public immutable factory;
    InvariantSwapper public immutable swapper;
    address public immutable owner;

    address[] public tenants;
    address[] public vaults;
    PoolKey[] public poolKeys;
    bytes32[] public poolIds;

    mapping(address => uint256) public ghostLastHwm;
    uint256 public ghostNonZeroBeforeSwapDelta;
    bool public ghostForbiddenAccepted;
    bool public ghostClone3Launched;

    address[3] internal lps = [address(0xAAA1), address(0xAAA2), address(0xAAA3)];

    constructor(
        MizanOmnibusV3Hook _hook,
        MizanCloneFactory _factory,
        InvariantSwapper _swapper,
        address _owner,
        address _v1,
        address _v2,
        PoolKey memory _kOwner,
        PoolKey memory _kV1,
        PoolKey memory _kV2
    ) {
        hook = _hook;
        factory = _factory;
        swapper = _swapper;
        owner = _owner;

        tenants.push(_owner);
        tenants.push(_v1);
        tenants.push(_v2);

        vaults.push(_v1);
        vaults.push(_v2);

        poolKeys.push(_kOwner);
        poolKeys.push(_kV1);
        poolKeys.push(_kV2);

        poolIds.push(_hook.computePoolId(_kOwner));
        poolIds.push(_hook.computePoolId(_kV1));
        poolIds.push(_hook.computePoolId(_kV2));
    }

    function tenantCount() external view returns (uint256) {
        return tenants.length;
    }

    function vaultCount() external view returns (uint256) {
        return vaults.length;
    }

    function poolCount() external view returns (uint256) {
        return poolIds.length;
    }

    function actDepositVault(uint8 vIdxRaw, uint8 lpIdxRaw, uint64 amtRaw) external {
        address vAddr = vaults[uint256(vIdxRaw) % vaults.length];
        MizanAlphaVaultV2 v = MizanAlphaVaultV2(payable(vAddr));
        address lp = lps[uint256(lpIdxRaw) % lps.length];
        address ast = v.asset();

        uint256 amt = ast == BASE_USDC
            ? (100e6 + (uint256(amtRaw) % 5_000e6))
            : (0.05 ether + (uint256(amtRaw) % 2 ether));

        if (ast == BASE_USDC) {
            vm.prank(V3_WETH_USDC_5BP);
            IERC20Inv(BASE_USDC).transfer(lp, amt);
        } else {
            vm.deal(lp, amt);
            vm.prank(lp);
            IWETHInv(BASE_WETH).deposit{value: amt}();
        }

        vm.startPrank(lp);
        IERC20Inv(ast).approve(vAddr, amt);
        try v.deposit(amt, lp) {} catch {}
        vm.stopPrank();

        _recordHwm(vAddr);
    }

    function actDeployIdle(uint8 vIdxRaw) external {
        address vAddr = vaults[uint256(vIdxRaw) % vaults.length];
        try MizanAlphaVaultV2(payable(vAddr)).deployIdleToOmnibus() {} catch {}
    }

    function actWithdrawVault(uint8 vIdxRaw, uint8 lpIdxRaw, uint16 bpsRaw) external {
        address vAddr = vaults[uint256(vIdxRaw) % vaults.length];
        MizanAlphaVaultV2 v = MizanAlphaVaultV2(payable(vAddr));
        address lp = lps[uint256(lpIdxRaw) % lps.length];
        uint256 maxW = v.maxWithdraw(lp);
        if (maxW < 10) return;

        uint256 bps = 100 + (uint256(bpsRaw) % 5_000);
        uint256 amt = (maxW * bps) / 10_000;
        if (amt == 0) return;

        vm.prank(lp);
        try v.withdraw(amt, lp, lp) {} catch {}
    }

    function actRedeemProRata(uint8 vIdxRaw, uint8 lpIdxRaw, bool fullExit, uint16 bpsRaw) external {
        address vAddr = vaults[uint256(vIdxRaw) % vaults.length];
        MizanAlphaVaultV2 v = MizanAlphaVaultV2(payable(vAddr));
        address lp = lps[uint256(lpIdxRaw) % lps.length];
        uint256 bal = v.balanceOf(lp);
        if (bal == 0) return;

        uint256 shares = fullExit ? bal : ((bal * (100 + (uint256(bpsRaw) % 9_000))) / 10_000);
        if (shares == 0) return;

        vm.prank(lp);
        try v.redeemProRataBasket(shares, payable(lp), lp) {} catch {}
    }

    function actOwnerDeposit(bool isWeth, uint64 amtRaw) external {
        address cur = isWeth ? BASE_WETH : BASE_USDC;
        uint256 amt = isWeth ? (0.05 ether + (uint256(amtRaw) % 1 ether)) : (100e6 + (uint256(amtRaw) % 2_000e6));
        if (isWeth) {
            vm.deal(owner, amt);
            vm.prank(owner);
            IWETHInv(BASE_WETH).deposit{value: amt}();
        } else {
            vm.prank(V3_WETH_USDC_5BP);
            IERC20Inv(BASE_USDC).transfer(owner, amt);
        }
        vm.startPrank(owner);
        IERC20Inv(cur).approve(address(hook), amt);
        hook.depositOmnibus(cur, amt);
        vm.stopPrank();
    }

    function actLaunchThirdClone() external {
        if (ghostClone3Launched) return;
        ghostClone3Launched = true;

        PoolKey memory k3 = PoolKey(BASE_WETH, BASE_UNI, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));
        MizanOmnibusV3Hook.OmnibusV3Config memory cfg3 = MizanOmnibusV3Hook.OmnibusV3Config({
            active: true,
            v3Invert: false,
            spokeIsCurrency0: false,
            weekendOnly: false,
            comexAirGapEnabled: false,
            v3Anchor: V3_UNI_WETH_30BP,
            lpVault: address(0),
            twapWindowSec: 36,
            halfWidthTicks: 20,
            acqFeePips: 1800,
            recycleFeePips: 700,
            sizeConvexKPips: 1200,
            overshootFeePips: 4200,
            maxFeePips: 50_000,
            haircutBps: 9900,
            maxAnchorDivBps: 250,
            maxPostDriftBps: 200,
            restingLiq: 0,
            restingLo: 0,
            restingHi: 0,
            restingHubSeedRaw: 0.20 ether,
            maxSpokeAcquireRaw: 100 ether
        });

        (address c3,, bytes32 pid3) = factory.launchVaultClone(
            MizanCloneFactory.CloneLaunchParams({
                vaultName: "Clone 3 UNI/WETH",
                vaultSymbol: "mzC3",
                asset: BASE_WETH,
                baseToken: BASE_UNI,
                daoTreasury: address(0xD003),
                feeRecipient: address(0),
                perfFeeBps: 1500,
                ujrahShareBps: 1000,
                initPx1e8: 30_000_000_000,
                poolKey: k3,
                poolCfg: cfg3
            })
        );
        tenants.push(c3);
        vaults.push(c3);
        poolKeys.push(k3);
        poolIds.push(pid3);
    }

    function actSwap(uint8 pIdxRaw, bool zeroForOne, uint64 amtRaw) external {
        uint256 idx = uint256(pIdxRaw) % poolKeys.length;
        PoolKey memory key = poolKeys[idx];
        address inTok = zeroForOne ? key.currency0 : key.currency1;

        uint128 amtIn;
        if (inTok == BASE_USDC) amtIn = uint128(50e6 + (uint256(amtRaw) % 500e6));
        else if (inTok == BASE_WETH) amtIn = uint128(0.02 ether + (uint256(amtRaw) % 0.25 ether));
        else if (inTok == BASE_TAO) amtIn = uint128(0.05 ether + (uint256(amtRaw) % 1 ether));
        else if (inTok == BASE_AERO) amtIn = uint128(5 ether + (uint256(amtRaw) % 50 ether));
        else amtIn = uint128(0.5 ether + (uint256(amtRaw) % 5 ether));

        // Direct beforeSwap delta check inside snapshot to verify BeforeSwapDelta == 0 on every exercised path
        uint256 snap = vm.snapshotState();
        vm.prank(PM);
        try hook.beforeSwap(
            address(swapper),
            key,
            SwapParams(zeroForOne, -int256(uint256(amtIn)), zeroForOne ? 4295128740 : 1461446703485210103287273052203988822378723970341),
            ""
        ) returns (bytes4, int256 bsDelta, uint24) {
            if (bsDelta != 0) ghostNonZeroBeforeSwapDelta++;
        } catch {}
        vm.revertToState(snap);

        // Fund swapper and execute live PoolManager swap
        if (inTok == BASE_WETH) {
            vm.deal(address(swapper), uint256(amtIn));
            vm.prank(address(swapper));
            IWETHInv(BASE_WETH).deposit{value: uint256(amtIn)}();
        } else if (inTok == BASE_USDC) {
            vm.prank(V3_WETH_USDC_5BP);
            IERC20Inv(BASE_USDC).transfer(address(swapper), uint256(amtIn));
        } else if (inTok == BASE_TAO) {
            vm.prank(V3_TAO_WETH_30BP);
            IERC20Inv(BASE_TAO).transfer(address(swapper), uint256(amtIn));
        } else if (inTok == BASE_AERO) {
            vm.prank(V3_AERO_WETH_30BP);
            IERC20Inv(BASE_AERO).transfer(address(swapper), uint256(amtIn));
        } else {
            vm.prank(V3_UNI_WETH_30BP);
            IERC20Inv(BASE_UNI).transfer(address(swapper), uint256(amtIn));
        }

        try swapper.swapExactIn(key, zeroForOne, amtIn) {} catch {}
    }

    function actAttemptForbiddenToken(uint8 tokIdxRaw) external {
        address[5] memory bads = [BASE_AAVE, BASE_MORPHO, BASE_CBETH, BASE_WSTETH, BASE_VVV];
        address bad = bads[uint256(tokIdxRaw) % bads.length];
        vm.prank(owner);
        try hook.setHalalToken(bad, true) {
            ghostForbiddenAccepted = true;
        } catch {}
    }

    function _recordHwm(address vAddr) internal {
        uint256 hwm = MizanAlphaVaultV2(payable(vAddr)).hwmAlphaE18();
        uint256 prev = ghostLastHwm[vAddr];
        if (prev > 0 && hwm < prev) {
            // Leave prev higher so invariant catches decrease
            return;
        }
        if (hwm > prev) ghostLastHwm[vAddr] = hwm;
    }
}

/// @title MizanBaseStackInvariantTest
/// @notice Stateful Foundry invariant suite across MizanOmnibusV3Hook, MizanCloneFactory, and MizanAlphaVaultV2.
contract MizanBaseStackInvariantTest {
    VmInv internal constant vm = VmInv(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant CREATE2_DEPLOYER  = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant PM                = 0x498581fF718922c3f8e6A244956aF099B2652b2b;
    address internal constant SV                = 0xA3c0c9b65baD0b08107Aa264b0f3dB444b867A71;
    address internal constant BASE_WETH         = 0x4200000000000000000000000000000000000006;
    address internal constant BASE_USDC         = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant BASE_TAO          = 0xf3081494B87e8D5fb7960f066E931D1D0e6E3d67;
    address internal constant BASE_AERO         = 0x940181a94A35A4569E4529A3CDfB74e38FD98631;
    address internal constant BASE_UNI          = 0xc3De830EA07524a0761646a6a4e4be0e114a3C83;
    address internal constant V3_WETH_USDC_5BP  = 0xd0b53D9277642d899DF5C87A3966A349A798F224;
    address internal constant V3_AERO_WETH_30BP = 0x3d5D143381916280ff91407FeBEB52f2b60f33Cf;
    address internal constant V3_TAO_WETH_30BP  = 0x82dD34C6631C286cDD1dB16f2c232f60E402Dd5A;

    MizanOmnibusV3Hook internal hook;
    MizanCloneFactory internal factory;
    InvariantSwapper internal swapper;
    MizanBaseStackHandler internal handler;
    address internal owner = address(0x1111);
    address[] internal _targetedContracts;
    FuzzSelectorInv[] internal _targetedSelectors;

    function targetContracts() external view returns (address[] memory) {
        return _targetedContracts;
    }

    function targetSelectors() external view returns (FuzzSelectorInv[] memory) {
        return _targetedSelectors;
    }

    function setUp() public {
        if (block.chainid != 8453) {
            vm.createSelectFork("https://base-rpc.publicnode.com");
        }
        require(block.chainid == 8453, "Must execute on Base Mainnet fork (chainId=8453)");

        // Deploy hook via CREATE2
        bytes memory initCode =
            abi.encodePacked(type(MizanOmnibusV3Hook).creationCode, abi.encode(PM, owner, address(0x2222)));
        bytes32 initHash = keccak256(initCode);
        bytes32 salt;
        address predicted;
        for (uint256 i = 0; i < 400_000; i++) {
            salt = bytes32(i);
            predicted =
                address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATE2_DEPLOYER, salt, initHash)))));
            if ((uint160(predicted) & 0x3FFF) == 0x28C0) break;
        }
        (bool ok,) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, initCode));
        require(ok, "CREATE2 failed");
        hook = MizanOmnibusV3Hook(payable(predicted));

        swapper = new InvariantSwapper();
        MizanAlphaVaultV2 impl = new MizanAlphaVaultV2(
            address(0), address(0), address(0), bytes32(0), address(0), false, address(0), 0, 0, "", ""
        );
        factory = new MizanCloneFactory(PM, hook, address(impl), address(0x9991), 1000);
        vm.prank(owner);
        hook.setCloneFactory(address(factory));

        // Seed solo OWNER TAO/WETH pool
        vm.deal(owner, 10 ether);
        vm.startPrank(owner);
        IWETHInv(BASE_WETH).deposit{value: 5 ether}();
        IWETHInv(BASE_WETH).approve(address(hook), 5 ether);
        hook.depositOmnibus(BASE_WETH, 5 ether);
        PoolKey memory kOwner = PoolKey(BASE_WETH, BASE_TAO, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));
        MizanOmnibusV3Hook.OmnibusV3Config memory cfgOwner = MizanOmnibusV3Hook.OmnibusV3Config({
            active: true,
            v3Invert: false,
            spokeIsCurrency0: false,
            weekendOnly: false,
            comexAirGapEnabled: false,
            v3Anchor: V3_TAO_WETH_30BP,
            lpVault: address(0),
            twapWindowSec: 36,
            halfWidthTicks: 20,
            acqFeePips: 1800,
            recycleFeePips: 600,
            sizeConvexKPips: 1200,
            overshootFeePips: 4200,
            maxFeePips: 50_000,
            haircutBps: 9900,
            maxAnchorDivBps: 250,
            maxPostDriftBps: 200,
            restingLiq: 0,
            restingLo: 0,
            restingHi: 0,
            restingHubSeedRaw: 0.25 ether,
            maxSpokeAcquireRaw: 25 ether
        });
        hook.registerPool(kOwner, cfgOwner);
        vm.stopPrank();

        // Launch Clone 1 (WETH/USDC) & Clone 2 (AERO/WETH)
        MizanOmnibusV3Hook.OmnibusV3Config memory cfgV1 = cfgOwner;
        cfgV1.spokeIsCurrency0 = true;
        cfgV1.v3Anchor = V3_WETH_USDC_5BP;
        cfgV1.acqFeePips = 500;
        cfgV1.recycleFeePips = 400;
        cfgV1.sizeConvexKPips = 500;
        cfgV1.overshootFeePips = 2000;
        cfgV1.restingHubSeedRaw = 500e6;
        cfgV1.maxSpokeAcquireRaw = 10_000e6;
        PoolKey memory kV1 = PoolKey(BASE_WETH, BASE_USDC, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));
        (address v1,,) = factory.launchVaultClone(
            MizanCloneFactory.CloneLaunchParams({
                vaultName: "Inv V1",
                vaultSymbol: "mzV1",
                asset: BASE_USDC,
                baseToken: BASE_WETH,
                daoTreasury: address(0xD1),
                feeRecipient: address(0),
                perfFeeBps: 2000,
                ujrahShareBps: 1000,
                initPx1e8: 250_000_000_000,
                poolKey: kV1,
                poolCfg: cfgV1
            })
        );

        MizanOmnibusV3Hook.OmnibusV3Config memory cfgV2 = cfgOwner;
        cfgV2.v3Anchor = V3_AERO_WETH_30BP;
        cfgV2.restingHubSeedRaw = 0.20 ether;
        cfgV2.maxSpokeAcquireRaw = 1_000 ether;
        PoolKey memory kV2 = PoolKey(BASE_WETH, BASE_AERO, hook.DYNAMIC_FEE_FLAG(), 10, address(hook));
        (address v2,,) = factory.launchVaultClone(
            MizanCloneFactory.CloneLaunchParams({
                vaultName: "Inv V2",
                vaultSymbol: "mzV2",
                asset: BASE_WETH,
                baseToken: BASE_AERO,
                daoTreasury: address(0xD2),
                feeRecipient: address(0),
                perfFeeBps: 1500,
                ujrahShareBps: 1000,
                initPx1e8: 20_000_000,
                poolKey: kV2,
                poolCfg: cfgV2
            })
        );

        handler = new MizanBaseStackHandler(hook, factory, swapper, owner, v1, v2, kOwner, kV1, kV2);

        // Warm up initial deposits & slots
        handler.actDepositVault(0, 0, 1_000e6);
        handler.actDeployIdle(0);
        handler.actDepositVault(1, 1, 1 ether);
        handler.actDeployIdle(1);

        bytes4[] memory sels = new bytes4[](8);
        sels[0] = handler.actDepositVault.selector;
        sels[1] = handler.actDeployIdle.selector;
        sels[2] = handler.actWithdrawVault.selector;
        sels[3] = handler.actRedeemProRata.selector;
        sels[4] = handler.actOwnerDeposit.selector;
        sels[5] = handler.actLaunchThirdClone.selector;
        sels[6] = handler.actSwap.selector;
        sels[7] = handler.actAttemptForbiddenToken.selector;

        _targetedContracts.push(address(handler));
        _targetedSelectors.push(FuzzSelectorInv({addr: address(handler), selectors: sels}));
    }

    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 32
    function invariant_TenantBalancesSumToOmnibus() public view {
        address[5] memory currencies = [BASE_WETH, BASE_USDC, BASE_TAO, BASE_AERO, BASE_UNI];
        uint256 nTenants = handler.tenantCount();
        for (uint256 c = 0; c < currencies.length; c++) {
            address cur = currencies[c];
            uint256 sumBal = 0;
            for (uint256 t = 0; t < nTenants; t++) {
                sumBal += hook.vaultBalance(handler.tenants(t), cur);
            }
            require(sumBal == hook.omnibusBalance(cur), "sum_lp(vaultBalance) != omnibusBalance");
        }
    }

    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 32
    function invariant_ZeroProtocolFeeAndBeforeSwapDelta() public view {
        require(handler.ghostNonZeroBeforeSwapDelta() == 0, "Non-zero BeforeSwapDelta observed");
        uint256 nPools = handler.poolCount();
        for (uint256 i = 0; i < nPools; i++) {
            (,, uint24 protocolFee,) = IStateViewInv(SV).getSlot0(handler.poolIds(i));
            require(protocolFee == 0, "Protocol fee != 0");
        }
    }

    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 32
    function invariant_VaultHwmMonotoneNonDecreasing() public view {
        uint256 nVaults = handler.vaultCount();
        for (uint256 i = 0; i < nVaults; i++) {
            address vAddr = handler.vaults(i);
            uint256 curHwm = MizanAlphaVaultV2(payable(vAddr)).hwmAlphaE18();
            uint256 prevHwm = handler.ghostLastHwm(vAddr);
            if (prevHwm > 0) {
                require(curHwm >= prevHwm, "Vault HWM decreased");
            }
        }
    }

    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 32
    function invariant_HalalOnlyAndZeroDustOnFullExit() public view {
        require(!handler.ghostForbiddenAccepted(), "Forbidden token accepted");
        address[5] memory bads = [
            0x63706e401c06ac8513145b7687A14804d17f814b, // BASE_AAVE
            0xBAa5CC21fd487B8Fcc2F632f3F4E8D37262a0842, // BASE_MORPHO
            0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22, // BASE_CBETH
            0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452, // BASE_WSTETH
            0xacfE6019Ed1A7Dc6f7B508C02d1b04ec88cC21bf  // BASE_VVV
        ];
        for (uint256 i = 0; i < bads.length; i++) {
            require(!hook.halalTokenAllowed(bads[i]), "Forbidden token in halalTokenAllowed");
            require(hook.hardForbiddenToken(bads[i]), "Forbidden token missing from hardForbiddenToken");
        }

        uint256 nVaults = handler.vaultCount();
        for (uint256 i = 0; i < nVaults; i++) {
            address vAddr = handler.vaults(i);
            MizanAlphaVaultV2 v = MizanAlphaVaultV2(payable(vAddr));
            if (v.totalSupply() == 0 && v.hwmAlphaE18() > 0) {
                require(v.totalAssets() == 0, "Full exit left residual totalAssets");
                require(hook.vaultBalance(vAddr, v.asset()) == 0, "Full exit left hook asset balance");
                require(hook.vaultBalance(vAddr, v.baseToken()) == 0, "Full exit left hook base balance");
                (,,,,,,,,,,,,,,,,, uint128 rLiq,,,,) = hook.poolConfigs(v.poolId());
                require(rLiq == 0, "Full exit left restingLiq != 0");
            }
        }
    }
}
