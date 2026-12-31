// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "./MizanV2Hook.sol";
import {MizanOmnibusV3Hook} from "./MizanOmnibusV3Hook.sol";

/// @title IMizanAlphaVaultV2Init
/// @notice Minimal initializer interface for EIP-1167 MizanAlphaVaultV2 clones.
interface IMizanAlphaVaultV2Init {
    function initialize(
        address asset_,
        address baseToken_,
        address hook_,
        bytes32 poolId_,
        address v3Anchor_,
        bool v3Invert_,
        address feeRecipient_,
        uint16 perfFeeBps_,
        uint256 initPx1e8_,
        string memory name_,
        string memory symbol_
    ) external;
}

/// @title MizanPOLTaxDiversionSplitter
/// @notice Immutable Halal Ujrah software-licensing fee splitter routing `MIZAN_SHARE_BPS` (default 10%)
///         of vault HWM performance fee shares to `MIZAN_TREASURY` and the remainder to `DAO_TREASURY`.
contract MizanPOLTaxDiversionSplitter {
    address public immutable MIZAN_TREASURY;
    address public immutable DAO_TREASURY;
    uint16 public immutable MIZAN_SHARE_BPS; // e.g. 1000 = 10% Halal Ujrah software-licensing share

    error InvalidParams();
    error TransferFailed();

    event FeeDistributed(address indexed shareToken, uint256 mizanAmt, uint256 daoAmt);

    constructor(address _mizanTreasury, address _daoTreasury, uint16 _mizanShareBps) {
        if (_mizanTreasury == address(0) || _daoTreasury == address(0) || _mizanShareBps > 2_000) {
            revert InvalidParams();
        }
        MIZAN_TREASURY = _mizanTreasury;
        DAO_TREASURY = _daoTreasury;
        MIZAN_SHARE_BPS = _mizanShareBps;
    }

    function distribute(address shareToken) external returns (uint256 mizanAmt, uint256 daoAmt) {
        (bool okBal, bytes memory rawBal) =
            shareToken.staticcall(abi.encodeWithSignature("balanceOf(address)", address(this)));
        if (!okBal || rawBal.length < 32) revert TransferFailed();
        uint256 bal = abi.decode(rawBal, (uint256));
        if (bal == 0) return (0, 0);

        mizanAmt = (bal * uint256(MIZAN_SHARE_BPS)) / 10_000;
        daoAmt = bal - mizanAmt;

        if (mizanAmt > 0) {
            (bool ok1, bytes memory r1) =
                shareToken.call(abi.encodeWithSignature("transfer(address,uint256)", MIZAN_TREASURY, mizanAmt));
            if (!ok1 || (r1.length > 0 && !abi.decode(r1, (bool)))) revert TransferFailed();
        }
        if (daoAmt > 0) {
            (bool ok2, bytes memory r2) =
                shareToken.call(abi.encodeWithSignature("transfer(address,uint256)", DAO_TREASURY, daoAmt));
            if (!ok2 || (r2.length > 0 && !abi.decode(r2, (bool)))) revert TransferFailed();
        }
        emit FeeDistributed(shareToken, mizanAmt, daoAmt);
    }
}

/// @title MizanCloneFactory
/// @notice Permissionless EIP-1167 minimal-proxy deployer for Engine #4 (`MizanAlphaVaultV2`) plugging
///         into the shared Base Mainnet `MizanOmnibusV3Hook` with zero hook redeployment.
contract MizanCloneFactory {
    address public immutable POOL_MANAGER;
    MizanOmnibusV3Hook public immutable SHARED_HOOK;
    address public immutable VAULT_IMPLEMENTATION;
    address public immutable MIZAN_TREASURY;
    uint16 public immutable DEFAULT_UJRAH_BPS;

    uint256 public totalVaultsLaunched;
    mapping(bytes32 => address) public poolToVault;
    mapping(address => address) public vaultToSplitter;
    mapping(bytes32 => address) public poolToDaoTreasury;

    struct CloneLaunchParams {
        string vaultName;
        string vaultSymbol;
        address asset;
        address baseToken;
        address daoTreasury;
        address feeRecipient;
        uint16 perfFeeBps;
        uint16 ujrahShareBps;
        uint256 initPx1e8;
        PoolKey poolKey;
        MizanOmnibusV3Hook.OmnibusV3Config poolCfg;
    }

    error InvalidLaunchParams();
    error PoolAlreadyLaunched();
    error CloneDeployFailed();

    event VaultCloneLaunched(
        bytes32 indexed poolId,
        address indexed vaultClone,
        address indexed splitter,
        address asset,
        address baseToken,
        address daoTreasury,
        uint16 perfFeeBps
    );

    constructor(
        address _poolManager,
        MizanOmnibusV3Hook _sharedHook,
        address _vaultImplementation,
        address _mizanTreasury,
        uint16 _defaultUjrahBps
    ) {
        if (
            _poolManager == address(0) || address(_sharedHook) == address(0)
                || _vaultImplementation == address(0) || _mizanTreasury == address(0) || _defaultUjrahBps > 2_000
        ) {
            revert InvalidLaunchParams();
        }
        POOL_MANAGER = _poolManager;
        SHARED_HOOK = _sharedHook;
        VAULT_IMPLEMENTATION = _vaultImplementation;
        MIZAN_TREASURY = _mizanTreasury;
        DEFAULT_UJRAH_BPS = _defaultUjrahBps;
    }

    /// @notice Deploys an EIP-1167 `MizanAlphaVaultV2` clone + optional immutable `MizanPOLTaxDiversionSplitter`,
    ///         authorizes the clone on `SHARED_HOOK`, and lazily registers its isolated Uniswap v4 pool.
    function launchVaultClone(CloneLaunchParams calldata p)
        external
        returns (address vaultClone, address splitterAddr, bytes32 pid)
    {
        if (
            p.asset == p.baseToken || p.poolKey.hooks != address(SHARED_HOOK)
                || (p.poolKey.currency0 != p.asset && p.poolKey.currency1 != p.asset)
                || (p.poolKey.currency0 != p.baseToken && p.poolKey.currency1 != p.baseToken)
                || p.perfFeeBps > 2_000 || p.initPx1e8 == 0
        ) {
            revert InvalidLaunchParams();
        }

        uint16 shareBps = p.ujrahShareBps == 0 ? DEFAULT_UJRAH_BPS : p.ujrahShareBps;
        if (shareBps > 2_000) revert InvalidLaunchParams();
        if (p.daoTreasury == address(0) && p.feeRecipient == address(0)) revert InvalidLaunchParams();

        bytes32 expectedPid = SHARED_HOOK.computePoolId(p.poolKey);
        if (poolToVault[expectedPid] != address(0)) revert PoolAlreadyLaunched();

        // 1. Deploy EIP-1167 minimal proxy clone of VAULT_IMPLEMENTATION
        vaultClone = _clone(VAULT_IMPLEMENTATION);

        // 2. Deploy immutable MizanPOLTaxDiversionSplitter if daoTreasury is configured
        address actualFeeRecipient;
        if (p.daoTreasury != address(0)) {
            MizanPOLTaxDiversionSplitter splitter = new MizanPOLTaxDiversionSplitter(
                MIZAN_TREASURY, p.daoTreasury, shareBps
            );
            splitterAddr = address(splitter);
            actualFeeRecipient = splitterAddr;
        } else {
            actualFeeRecipient = p.feeRecipient;
        }

        // 3. Authorize vault on SHARED_HOOK and register its dedicated pool (zero-balance lazy anchor)
        SHARED_HOOK.authorizeVault(vaultClone, true);
        pid = SHARED_HOOK.registerPoolForVault(p.poolKey, p.poolCfg, vaultClone);

        // 4. Initialize clone once with bound poolId & feeRecipient
        IMizanAlphaVaultV2Init(vaultClone).initialize(
            p.asset,
            p.baseToken,
            address(SHARED_HOOK),
            pid,
            p.poolCfg.v3Anchor,
            p.poolCfg.v3Invert,
            actualFeeRecipient,
            p.perfFeeBps,
            p.initPx1e8,
            p.vaultName,
            p.vaultSymbol
        );

        poolToVault[pid] = vaultClone;
        vaultToSplitter[vaultClone] = splitterAddr;
        poolToDaoTreasury[pid] = p.daoTreasury;
        unchecked { ++totalVaultsLaunched; }

        emit VaultCloneLaunched(
            pid, vaultClone, splitterAddr, p.asset, p.baseToken, p.daoTreasury, p.perfFeeBps
        );
    }

    function _clone(address impl) internal returns (address instance) {
        assembly ("memory-safe") {
            mstore(0x00, or(shr(0xe8, shl(0x60, impl)), 0x3d602d80600a3d3981f3363d3d373d3d3d363d73000000))
            mstore(0x20, or(shl(0x78, impl), 0x5af43d82803e903d91602b57fd5bf3))
            instance := create(0, 0x09, 0x37)
        }
        if (instance == address(0)) revert CloneDeployFailed();
    }
}
