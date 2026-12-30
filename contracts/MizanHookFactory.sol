// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "./MizanV2Hook.sol";
import {MizanDynamicFeeHook} from "./MizanDynamicFeeHook.sol";
import {MizanSplitBookVault} from "./MizanSplitBookVault.sol";

interface IPoolManagerFactory {
    function initialize(PoolKey memory key, uint160 sqrtPriceX96) external returns (int24 tick);
}

interface IERC20SplitFee {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
}

/// @title MizanProtocolFeeSplitter
/// @notice Minimal immutable share/fee splitter routing `PROTOCOL_SHARE_BPS` (10% `Ujrah` software licensing fee)
///         of a launched vault's HWM performance fee shares to `PROTOCOL_TREASURY` and 90% to the DAO / Vault Operator.
contract MizanProtocolFeeSplitter {
    address public immutable PROTOCOL_TREASURY;
    address public immutable OPERATOR_RECIPIENT;
    uint16 public immutable PROTOCOL_SHARE_BPS; // e.g. 1000 = 10% of performance fee shares!

    error TransferFailed();

    constructor(address _protocolTreasury, address _operatorRecipient, uint16 _protocolShareBps) {
        PROTOCOL_TREASURY = _protocolTreasury;
        OPERATOR_RECIPIENT = _operatorRecipient;
        PROTOCOL_SHARE_BPS = _protocolShareBps;
    }

    /// @notice Permissionlessly distributes accrued ERC-4626 fee shares between Protocol Treasury & DAO Operator!
    function distributeShares(address vaultToken) external returns (uint256 protocolAmt, uint256 operatorAmt) {
        uint256 bal = IERC20SplitFee(vaultToken).balanceOf(address(this));
        if (bal == 0) return (0, 0);
        protocolAmt = (bal * uint256(PROTOCOL_SHARE_BPS)) / 10_000;
        operatorAmt = bal - protocolAmt;
        if (protocolAmt > 0 && !IERC20SplitFee(vaultToken).transfer(PROTOCOL_TREASURY, protocolAmt)) revert TransferFailed();
        if (operatorAmt > 0 && !IERC20SplitFee(vaultToken).transfer(OPERATOR_RECIPIENT, operatorAmt)) revert TransferFailed();
    }
}

/// @title MizanHookFactory
/// @notice BREAKTHROUGH #3 — PERMISSIONLESS "ANTI-SNIPER / ZERO-LVR / 0%-TAX SPLIT-BOOK LIQUIDITY LAUNCHER" (SaaS RAIL):
/// @dev Decouples protocol revenue from personal capital WITHOUT grants, VCs, or KYC:
///   - Owns a shared, ZERO-`GASPRICE` / ZERO-`BASEFEE` multi-tenant `MizanDynamicFeeHook` v3.1 instance.
///   - ANY token project, DAO treasury, or whale LP calls `launchSovereignSplitBookPool(...)` in ONE transaction to get:
///       1. A non-custodial `MizanSplitBookVault` (ERC-4626, 1-block anti-JIT lock, `ZeroLivenessGapForbidden()` dust floor,
///          Zero-Cost `slot0` Teleportation even at `$50M+` TVL, and `0.00%` Uniswap Protocol Fee Tax!)
///       2. Sole `whitelistedLP` anti-sniper protection on the newly initialized Uniswap v4 pool
///       3. An immutable `MizanProtocolFeeSplitter` streaming `PROTOCOL_SHARE_BPS` (10% software licensing fee) of
///          captured HWM performance fee shares directly to `PROTOCOL_TREASURY` — scaling to `$100M+` TVL on `$0` own capital!
contract MizanHookFactory {
    address public immutable POOL_MANAGER;
    MizanDynamicFeeHook public immutable SHARED_HOOK;
    address public immutable PROTOCOL_TREASURY;
    uint16 public immutable PROTOCOL_SHARE_BPS; // e.g. 1000 = 10% software licensing share of HWM vault fees

    uint256 public totalVaultsLaunched;
    mapping(bytes32 => address) public poolToVault;
    mapping(bytes32 => address) public poolToOwner;
    mapping(bytes32 => address) public poolToKeeper;
    mapping(address => address) public vaultToSplitter;

    error InvalidLaunchParams();
    error PoolAlreadyLaunched();
    error Unauthorized();

    event SovereignVaultLaunched(
        bytes32 indexed poolId,
        address indexed vault,
        address indexed splitter,
        address daoOwner,
        address token1,
        uint16 vaultPerfFeeBps
    );

    constructor(address _poolManager, MizanDynamicFeeHook _sharedHook, address _protocolTreasury, uint16 _protocolShareBps) {
        if (_poolManager == address(0) || address(_sharedHook) == address(0) || _protocolTreasury == address(0) || _protocolShareBps > 2_500) {
            revert InvalidLaunchParams();
        }
        POOL_MANAGER = _poolManager;
        SHARED_HOOK = _sharedHook;
        PROTOCOL_TREASURY = _protocolTreasury;
        PROTOCOL_SHARE_BPS = _protocolShareBps;
    }

    struct LaunchParams {
        string vaultName;
        string vaultSymbol;
        address daoOwner;
        address daoKeeper;
        address daoFeeRecipient;
        uint16 vaultPerfFeeBps; // e.g. 1500 (15% total HWM fee: 13.5% DAO + 1.5% Mizan Protocol, or 10% of fee = 1.5%)
        address token1;         // Paired against native ETH (`address(0)`)
        int24 tickSpacing;
        uint160 initSqrtPriceX96;
        uint64 initEthPx1e8;
        MizanDynamicFeeHook.PoolConfig poolCfg;
        MizanDynamicFeeHook.AnchorSpec[3] anchors;
    }

    /// @notice 1-Click Permissionless Sovereign Split-Book Pool + Non-Custodial ERC-4626 Vault Launcher!
    function launchSovereignSplitBookPool(LaunchParams calldata p)
        external
        returns (address vaultAddr, address splitterAddr, bytes32 pid)
    {
        if (
            p.daoOwner == address(0) || p.daoKeeper == address(0) || p.daoOwner == p.daoKeeper
                || p.daoFeeRecipient == address(0) || p.token1 == address(0) || p.initSqrtPriceX96 == 0
                || p.vaultPerfFeeBps == 0 || p.vaultPerfFeeBps > 2_000
        ) {
            revert InvalidLaunchParams();
        }

        PoolKey memory key = PoolKey({
            currency0: address(0),
            currency1: p.token1,
            fee: SHARED_HOOK.DYNAMIC_FEE_FLAG(),
            tickSpacing: p.tickSpacing,
            hooks: address(SHARED_HOOK)
        });
        pid = SHARED_HOOK.computePoolId(key);
        if (poolToVault[pid] != address(0)) revert PoolAlreadyLaunched();

        // 1. Deploy immutable Protocol/DAO Fee Splitter
        MizanProtocolFeeSplitter splitter = new MizanProtocolFeeSplitter(
            PROTOCOL_TREASURY, p.daoFeeRecipient, PROTOCOL_SHARE_BPS
        );
        splitterAddr = address(splitter);

        // 2. Deploy non-custodial ERC-4626 MizanSplitBookVault owned by the DAO (with feeRecipient = splitter!)
        MizanSplitBookVault vault = new MizanSplitBookVault(
            p.vaultName,
            p.vaultSymbol,
            p.daoOwner,
            p.daoKeeper,
            splitterAddr,
            p.vaultPerfFeeBps,
            POOL_MANAGER,
            SHARED_HOOK,
            key
        );
        vaultAddr = address(vault);

        // 3. Configure shared zero-GASPRICE hook, whitelist ONLY this vault (immutable POOL_ID), isolate per-pool keeper via Factory!
        SHARED_HOOK.configurePool(key, p.poolCfg, p.anchors, p.initEthPx1e8);
        SHARED_HOOK.setWhitelistedLP(vaultAddr, true);
        SHARED_HOOK.setOracleKeeper(address(this), true);
        IPoolManagerFactory(POOL_MANAGER).initialize(key, p.initSqrtPriceX96);

        poolToVault[pid] = vaultAddr;
        poolToOwner[pid] = p.daoOwner;
        poolToKeeper[pid] = p.daoKeeper;
        vaultToSplitter[vaultAddr] = splitterAddr;
        unchecked { ++totalVaultsLaunched; }

        emit SovereignVaultLaunched(pid, vaultAddr, splitterAddr, p.daoOwner, p.token1, p.vaultPerfFeeBps);
    }

    /// @notice Multi-tenant isolated oracle relay: ONLY Pool `pid`'s own `daoKeeper` may update `pid`'s oracle!
    function updatePoolOracle(
        bytes32 pid,
        uint64 newPx1e8,
        int16 rebalanceBiasPips,
        uint48 jumpBits44,
        uint24 regimeExtraPips,
        uint24 modeFlags
    ) external {
        if (msg.sender != poolToKeeper[pid]) revert Unauthorized();
        SHARED_HOOK.updateOracle(pid, newPx1e8, rebalanceBiasPips, jumpBits44, regimeExtraPips, modeFlags);
    }

    /// @notice Allows a launched DAO owner to rotate their pool's keeper without affecting any other tenant!
    function setPoolKeeper(bytes32 pid, address newKeeper) external {
        if (msg.sender != poolToOwner[pid]) revert Unauthorized();
        if (newKeeper == address(0) || newKeeper == poolToOwner[pid]) revert InvalidLaunchParams();
        poolToKeeper[pid] = newKeeper;
    }
}
