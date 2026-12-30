// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "../MizanV2Hook.sol";
import {MizanPhantomOmnibusHook} from "../MizanPhantomOmnibusHook.sol";
import {OpenCanaryBand} from "./OpenCanaryBand.s.sol";

interface VmPhDeployV2 {
    function envUint(string calldata) external view returns (uint256);
    function envAddress(string calldata) external view returns (address);
    function startBroadcast(uint256 privateKey) external;
    function stopBroadcast() external;
}

interface IV3Slot0PhV2 {
    function slot0() external view returns (uint160 sqrtPriceX96, int24 tick, uint16, uint16, uint16, uint8, bool);
    function token0() external view returns (address);
}

interface IERC20PhDeployV2 {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
}

interface IStateViewPhDeployV2 {
    function getLiquidity(bytes32 poolId) external view returns (uint128);
}

/// @title DeployPhantomV2Mainnet
/// @notice Deploys hardened, V3-anchored, anti-drag, 100% HALAL `MizanPhantomOmnibusHook` v2 (`0x...28C0`):
///   - ZERO AAVE (strict zero-riba halal screen!)
///   - 5 strictly pure-spot pools anchored to live Mainnet Uniswap V3 pools with `maxDriftBps = 150`:
///       1. `ETH/PAXG` (30bp gold meadow -> `2.50 bp` base fee)
///       2. `ETH/LINK` (30bp infra meadow -> `3.00 bp` base fee)
///       3. `ETH/UNI`  (30bp DEX meadow -> `3.00 bp` base fee)
///       4. `ETH/WBTC` (5bp BTC spot -> `1.50 bp` base fee)
///       5. `ETH/USDC` (USD spot -> `1.50 bp` base fee)
contract DeployPhantomV2Mainnet {
    VmPhDeployV2 internal constant vm = VmPhDeployV2(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant PM = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    address internal constant SV = 0x7fFE42C4a5DEeA5b0feC41C94C136Cf115597227;
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

    // 100% Halal Pure-Spot Assets (ZERO riba/lending tokens!)
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant PAXG = 0x45804880De22913dAFE09f4980848ECE6EcbAf78;
    address internal constant LINK = 0x514910771AF9Ca656af840dff83E8264EcF986CA;
    address internal constant UNI  = 0x1f9840a85d5aF5bf1D1762F925BDADdC4201F984;
    address internal constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;

    // Canonical Ethereum Mainnet Uniswap V3 On-Chain Anchors
    address internal constant V3_USDC_WETH_1BP  = 0xE0554a476A092703abdB3Ef35c80e0D76d32939F;
    address internal constant V3_PAXG_WETH_30BP = 0x8A7e585048bdA875e64024118c506B14f78166dd;
    address internal constant V3_LINK_WETH_30BP = 0xa6Cc3C2531FdaA6Ae1A3CA84c2855806728693e8;
    address internal constant V3_UNI_WETH_30BP  = 0x1d42064Fc4Beb5F8aAF85F4617AE8b3b5B8Bd801;
    address internal constant V3_WBTC_WETH_5BP  = 0x4585FE77225b41b697C938B018E2Ac67Ac5a20c0;

    uint160 internal constant REQUIRED_MASK = 0x28C0;
    uint160 internal constant ALL_HOOK_MASK = 0x3FFF;

    event log_named_address(string key, address val);
    event log_named_bytes32(string key, bytes32 val);

    function _floorTick10(int24 t) internal pure returns (int24) {
        int24 q = t / 10;
        if (t < 0 && (t % 10) != 0) q -= 1;
        return q * 10;
    }

    function _v3AnchorInfo(address v3Pool) internal view returns (uint160 spEth0, int24 tkEth0, bool invert) {
        (uint160 sp, int24 tk, , , , , ) = IV3Slot0PhV2(v3Pool).slot0();
        invert = IV3Slot0PhV2(v3Pool).token0() != WETH;
        if (!invert) return (sp, tk, false);
        return (uint160((uint256(1) << 192) / uint256(sp)), -tk, true);
    }

    function _mineSalt(bytes memory initCode) internal pure returns (bytes32 salt, address predicted) {
        bytes32 initHash = keccak256(initCode);
        for (uint256 s = 0; s < 500_000; ++s) {
            address c = address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATE2_DEPLOYER, bytes32(s), initHash)))));
            if ((uint160(c) & ALL_HOOK_MASK) == REQUIRED_MASK) {
                return (bytes32(s), c);
            }
        }
        revert("salt not found");
    }

    function run() external {
        uint256 ownerPk = vm.envUint("POC_OWNER_PRIVATE_KEY");
        address owner = vm.envAddress("POC_OWNER_ADDRESS");
        address keeper = vm.envAddress("HOT_KEEPER_ADDRESS");

        (uint160 spUsdc, , bool invUsdc) = _v3AnchorInfo(V3_USDC_WETH_1BP);
        (, int24 tkPaxg, bool invPaxg) = _v3AnchorInfo(V3_PAXG_WETH_30BP);
        (, int24 tkLink, bool invLink) = _v3AnchorInfo(V3_LINK_WETH_30BP);
        (, int24 tkUni,  bool invUni)  = _v3AnchorInfo(V3_UNI_WETH_30BP);
        (, int24 tkWbtc, bool invWbtc) = _v3AnchorInfo(V3_WBTC_WETH_5BP);

        OpenCanaryBand tickMath = new OpenCanaryBand();
        uint160 spPaxg = tickMath.getSqrtRatioAtTick(_floorTick10(tkPaxg));
        uint160 spLink = tickMath.getSqrtRatioAtTick(_floorTick10(tkLink));
        uint160 spUni  = tickMath.getSqrtRatioAtTick(_floorTick10(tkUni));
        uint160 spWbtc = tickMath.getSqrtRatioAtTick(_floorTick10(tkWbtc));

        bytes memory initCode = abi.encodePacked(
            type(MizanPhantomOmnibusHook).creationCode,
            abi.encode(PM, owner, keeper)
        );
        (bytes32 salt, address phantomAddr) = _mineSalt(initCode);
        uint256 usdcBal = IERC20PhDeployV2(USDC).balanceOf(owner);
        uint256 seedUsdc = usdcBal > 1e6 ? (usdcBal - 1e6) : 0;

        emit log_named_address("PREDICTED_PHANTOM_V2_HALAL_HOOK", phantomAddr);
        emit log_named_bytes32("PHANTOM_V2_SALT", salt);

        vm.startBroadcast(ownerPk);

        (bool ok, ) = CREATE2_DEPLOYER.call(abi.encodePacked(salt, initCode));
        require(ok && phantomAddr.code.length > 0, "Phantom v2 CREATE2 failed");
        MizanPhantomOmnibusHook phantom = MizanPhantomOmnibusHook(payable(phantomAddr));

        // Safe ~$15 Genesis seed (0.004 ETH + $9.11 USDC) — stays capped here until multi-pair keeper is added!
        phantom.depositOmnibus{value: 0.004 ether}(address(0), 0.004 ether);
        if (seedUsdc > 0) {
            require(IERC20PhDeployV2(USDC).approve(phantomAddr, seedUsdc), "USDC approve");
            phantom.depositOmnibus(USDC, seedUsdc);
        }

        // Register all 5 strictly 100%-Halal V3-Anchored pools (`maxDriftBps = 150`)!
        bytes32 pidUsdc = phantom.registerAndSeedPool(
            PoolKey(address(0), USDC, phantom.DYNAMIC_FEE_FLAG(), 10, phantomAddr), spUsdc, V3_USDC_WETH_1BP, invUsdc, 10, 150, 50_000, 9900, 150, 1_000
        );
        bytes32 pidPaxg = phantom.registerAndSeedPool(
            PoolKey(address(0), PAXG, phantom.DYNAMIC_FEE_FLAG(), 10, phantomAddr), spPaxg, V3_PAXG_WETH_30BP, invPaxg, 10, 250, 50_000, 9900, 150, 1_000
        );
        bytes32 pidLink = phantom.registerAndSeedPool(
            PoolKey(address(0), LINK, phantom.DYNAMIC_FEE_FLAG(), 10, phantomAddr), spLink, V3_LINK_WETH_30BP, invLink, 10, 300, 50_000, 9900, 150, 1_000
        );
        bytes32 pidUni = phantom.registerAndSeedPool(
            PoolKey(address(0), UNI, phantom.DYNAMIC_FEE_FLAG(), 10, phantomAddr), spUni, V3_UNI_WETH_30BP, invUni, 10, 300, 50_000, 9900, 150, 1_000
        );
        bytes32 pidWbtc = phantom.registerAndSeedPool(
            PoolKey(address(0), WBTC, phantom.DYNAMIC_FEE_FLAG(), 10, phantomAddr), spWbtc, V3_WBTC_WETH_5BP, invWbtc, 10, 150, 50_000, 9900, 150, 1_000
        );

        vm.stopBroadcast();

        require(IStateViewPhDeployV2(SV).getLiquidity(pidUsdc) == 1_000, "USDC L==1000");
        require(IStateViewPhDeployV2(SV).getLiquidity(pidPaxg) == 1_000, "PAXG L==1000");
        require(IStateViewPhDeployV2(SV).getLiquidity(pidLink) == 1_000, "LINK L==1000");
        require(IStateViewPhDeployV2(SV).getLiquidity(pidUni)  == 1_000, "UNI  L==1000");
        require(IStateViewPhDeployV2(SV).getLiquidity(pidWbtc) == 1_000, "WBTC L==1000");

        emit log_named_bytes32("PID_V2_ETH_USDC", pidUsdc);
        emit log_named_bytes32("PID_V2_ETH_PAXG", pidPaxg);
        emit log_named_bytes32("PID_V2_ETH_LINK", pidLink);
        emit log_named_bytes32("PID_V2_ETH_UNI",  pidUni);
        emit log_named_bytes32("PID_V2_ETH_WBTC", pidWbtc);
    }
}
