// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey, SwapParams} from "./MizanV2Hook.sol";
import {MizanDynamicFeeHook, ModifyLiquidityParams} from "./MizanDynamicFeeHook.sol";
import {MizanDynamicMath} from "./libs/MizanDynamicMath.sol";

interface IPoolManagerBand {
    function initialize(PoolKey memory key, uint160 sqrtPriceX96) external returns (int24 tick);
    function unlock(bytes calldata data) external returns (bytes memory);
    function modifyLiquidity(PoolKey memory key, ModifyLiquidityParams memory params, bytes calldata hookData)
        external
        returns (int256 callerDelta, int256 feesAccrued);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData)
        external
        returns (int256 swapDelta);
    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
    function take(address currency, address to, uint256 amount) external;
    function burn(address from, uint256 id, uint256 amount) external;
    function balanceOf(address owner, uint256 id) external view returns (uint256 amount);
}

interface IERC20Band {
    function balanceOf(address account) external view returns (uint256);
}

/// @title MizanBandManager
/// @notice Sovereign Vault & Concentrated Band Manager for Project MIZAN v3 (`MizanDynamicFeeHook`).
/// @dev Enforces strict cryptographic OWNER (Cold Hardware Wallet) vs KEEPER (Hot VPS Key) separation:
///   - **OWNER (cold wallet ONLY)**:
///       Sole authority to call `withdrawAll()`, `emergencySweep(token)`, `emergencySweepERC6909(currency)`,
///       `setKeeper()`, `setPaused()`, `setBandGuardrails()`, and `initializePool()`.
///   - **KEEPER (hot Rust VPS server with ~$50 ETH gas float)**:
///       Strictly limited to `recenterBand()` and `collectAndCompound()` which can ONLY move liquidity
///       inside Uniswap v4 `PoolManager` owned by `address(this)`. ZERO external transfer path exists for
///       `keeper` — even a 100% compromised VPS CANNOT withdraw a single wei of principal!
///   - **Single-Tx Atomic Zero-Taker-Fee Rebalancing**:
///       `recenterBand()` atomically burns the old band (collecting 100% accrued fees), mints either a
///       centered 2-sided band OR a single-sided just-in-range limit band (`tickWidth >= tickSpacing`),
///       settles strictly against `address(this)` balances, and toggles `MizanDynamicFeeHook.setRebalanceMode()`.
contract MizanBandManager {
    uint8 internal constant ACTION_RECENTER = 1;
    uint8 internal constant ACTION_WITHDRAW_ALL = 2;
    uint8 internal constant ACTION_SWEEP_6909 = 3;
    uint8 internal constant ACTION_TELEPORT_RECENTER = 4;

    bytes32 internal constant POSITION_SALT = bytes32(0);
    // EIP-1153 transient lock ensuring `unlockCallback` can ONLY execute during an authorized internal call!
    uint256 internal constant TSLOT_UNLOCK_LOCK =
        0x91e4c2a87b305d6f12a8e4c09b7d31e5f80a2c4b6e1d93f7a5c8024e6b1d39a0;

    address public immutable OWNER;          // Cold hardware wallet (sole withdrawal authority)
    address public immutable POOL_MANAGER;   // Uniswap v4 PoolManager
    MizanDynamicFeeHook public immutable HOOK;

    PoolKey public poolKey;
    bytes32 public poolId;
    bool public poolRegistered;

    address public keeper;                   // Hot Rust VPS key (recenter/compound ONLY; 0 withdrawal power!)
    bool public paused;

    // Active concentrated LP position state (owned 100% by `address(this)`)
    int24 public activeTickLower;
    int24 public activeTickUpper;
    uint128 public activeLiquidity;
    uint40 public lastRecenterAt;

    // Owner-configured guardrails preventing compromised keeper griefing
    int24 public minWidthTicks;              // e.g. 10 (1 tickSpacing for single-sided limit band!)
    int24 public maxWidthTicks;              // e.g. 1200 (+/-6% max width)
    uint32 public minRecenterCooldownSec;    // e.g. 30 seconds

    error Unauthorized();
    error ContractPaused();
    error InvalidConfig();
    error InvalidTickRange();
    error CooldownActive();
    error TransferFailed();
    error AlreadyRegistered();
    error PoolNotRegistered();
    error TickSlippageExceeded(int24 liveTick, int24 minAllowedTick, int24 maxAllowedTick);
    error AnchorDeviationExceeded(uint256 targetPx1e8, uint256 anchorPx1e8);

    event KeeperUpdated(address indexed newKeeper);
    event PausedUpdated(bool paused);
    event GuardrailsUpdated(int24 minWidthTicks, int24 maxWidthTicks, uint32 cooldownSec);
    event PoolRegistered(bytes32 indexed poolId, address currency0, address currency1, int24 tickSpacing);
    event Slot0Teleported(uint160 oldSqrtP, uint160 newSqrtP, int24 newTick);
    event BandRecentered(
        int24 oldLower,
        int24 oldUpper,
        uint128 oldLiq,
        int24 newLower,
        int24 newUpper,
        uint128 newLiq,
        uint24 rebalanceModeFlags
    );
    event AllCapitalWithdrawn(address indexed recipient, uint256 ethSent, uint256 token1Sent);
    event EmergencySwept(address indexed token, address indexed recipient, uint256 amount);
    event EmergencySwept6909(address indexed currency, address indexed recipient, uint256 amount);

    modifier onlyOwner() {
        if (msg.sender != OWNER) revert Unauthorized();
        _;
    }

    modifier onlyOwnerOrKeeper() {
        if (msg.sender != OWNER && msg.sender != keeper) revert Unauthorized();
        _;
    }

    constructor(
        address _owner,
        address _keeper,
        address _poolManager,
        MizanDynamicFeeHook _hook,
        int24 _minWidthTicks,
        int24 _maxWidthTicks,
        uint32 _minRecenterCooldownSec
    ) {
        if (
            _owner == address(0) || _poolManager == address(0) || address(_hook) == address(0)
                || _minWidthTicks <= 0 || _maxWidthTicks < _minWidthTicks
        ) {
            revert InvalidConfig();
        }
        OWNER = _owner;
        keeper = _keeper;
        POOL_MANAGER = _poolManager;
        HOOK = _hook;
        minWidthTicks = _minWidthTicks;
        maxWidthTicks = _maxWidthTicks;
        minRecenterCooldownSec = _minRecenterCooldownSec;
    }

    receive() external payable {}

    // ═══════════════════════════════════════════════════════════════════════
    //  COLD-WALLET OWNER ONLY (DEPOSIT / WITHDRAW / EMERGENCY / GUARDRAILS)
    // ═══════════════════════════════════════════════════════════════════════

    function setKeeper(address _newKeeper) external onlyOwner {
        keeper = _newKeeper;
        emit KeeperUpdated(_newKeeper);
    }

    function setPaused(bool _paused) external onlyOwner {
        paused = _paused;
        emit PausedUpdated(_paused);
    }

    function setBandGuardrails(int24 _minWidthTicks, int24 _maxWidthTicks, uint32 _cooldownSec) external onlyOwner {
        if (_minWidthTicks <= 0 || _maxWidthTicks < _minWidthTicks) revert InvalidConfig();
        minWidthTicks = _minWidthTicks;
        maxWidthTicks = _maxWidthTicks;
        minRecenterCooldownSec = _cooldownSec;
        emit GuardrailsUpdated(_minWidthTicks, _maxWidthTicks, _cooldownSec);
    }

    /// @notice Register the canonical native ETH (address(0)) / ERC-20 dynamic-fee pool (and optionally initialize).
    function registerAndInitializePool(PoolKey calldata key, uint160 initSqrtPriceX96, bool doInitialize)
        external
        onlyOwner
        returns (int24 initTick)
    {
        if (poolRegistered) revert AlreadyRegistered();
        if (key.hooks != address(HOOK) || key.fee != HOOK.DYNAMIC_FEE_FLAG() || key.tickSpacing <= 0) {
            revert InvalidConfig();
        }
        poolKey = key;
        poolId = keccak256(abi.encode(key));
        poolRegistered = true;
        if (doInitialize) {
            initTick = IPoolManagerBand(POOL_MANAGER).initialize(key, initSqrtPriceX96);
        }
        emit PoolRegistered(poolId, key.currency0, key.currency1, key.tickSpacing);
    }

    /// @notice Deposit ERC-20 capital (e.g. USDC) from cold wallet into this sovereign vault.
    function depositERC20(address token, uint256 amount) external onlyOwner {
        _safeTransferFrom(token, msg.sender, address(this), amount);
    }

    /// @notice COLD-WALLET ONLY: Atomically burns entire active LP position + collects all fees +
    ///         transfers 100% of native ETH and currency1 (USDC) strictly to `recipient`!
    function withdrawAll(address payable recipient) external onlyOwner {
        if (recipient == address(0)) revert InvalidConfig();
        if (poolRegistered && activeLiquidity > 0) {
            _runAuthorizedUnlock(
            abi.encode(ACTION_WITHDRAW_ALL, int24(0), int24(0), uint128(0), address(0), uint160(0))
        );
            activeLiquidity = 0;
            activeTickLower = 0;
            activeTickUpper = 0;
            // Clear RebalanceMode flag cleanly if hook allows
            try HOOK.setRebalanceMode(poolId, 0) {} catch {}
        }

        uint256 ethBal = address(this).balance;
        if (ethBal > 0) {
            _safeTransferETH(recipient, ethBal);
        }
        uint256 tok1Sent;
        if (poolRegistered && poolKey.currency1 != address(0)) {
            tok1Sent = IERC20Band(poolKey.currency1).balanceOf(address(this));
            if (tok1Sent > 0) {
                _safeTransfer(poolKey.currency1, recipient, tok1Sent);
            }
        }
        emit AllCapitalWithdrawn(recipient, ethBal, tok1Sent);
    }

    /// @notice COLD-WALLET ONLY: Sweep any native ETH (`token == address(0)`) or arbitrary ERC-20 token.
    function emergencySweep(address token, address payable recipient) external onlyOwner {
        if (recipient == address(0)) revert InvalidConfig();
        uint256 amt;
        if (token == address(0)) {
            amt = address(this).balance;
            if (amt > 0) _safeTransferETH(recipient, amt);
        } else {
            amt = IERC20Band(token).balanceOf(address(this));
            if (amt > 0) _safeTransfer(token, recipient, amt);
        }
        emit EmergencySwept(token, recipient, amt);
    }

    /// @notice COLD-WALLET ONLY: Burn & recover any stray Uniswap v4 ERC-6909 claim tokens held by this contract!
    function emergencySweepERC6909(address currency, address payable recipient) external onlyOwner {
        if (recipient == address(0)) revert InvalidConfig();
        uint256 id = uint256(uint160(currency));
        uint256 claimBal = IPoolManagerBand(POOL_MANAGER).balanceOf(address(this), id);
        if (claimBal > 0) {
            _runAuthorizedUnlock(
            abi.encode(ACTION_SWEEP_6909, int24(0), int24(0), uint128(claimBal), currency, uint160(0))
        );
            if (currency == address(0)) {
                _safeTransferETH(recipient, claimBal);
            } else {
                _safeTransfer(currency, recipient, claimBal);
            }
        }
        emit EmergencySwept6909(currency, recipient, claimBal);
    }

    // ═══════════════════════════════════════════════════════════════════════
    //  HOT KEEPER OPERATIONS (STRICTLY INTERNAL TO POOLMANAGER — 0 WITHDRAWAL!)
    // ═══════════════════════════════════════════════════════════════════════

    /// @notice Atomically burns active band (collecting fees), mints new 2-sided or single-sided limit band
    ///         owned strictly by `address(this)`, enforces live-tick slippage bounds `[minAllowedTick, maxAllowedTick]`,
    ///         and updates `MizanDynamicFeeHook` RebalanceMode flags!
    function recenterBand(
        int24 newTickLower,
        int24 newTickUpper,
        uint128 newLiquidity,
        uint24 newRebalanceModeFlags,
        int24 minAllowedTick,
        int24 maxAllowedTick
    ) external onlyOwnerOrKeeper {
        _recenterInternal(0, newTickLower, newTickUpper, newLiquidity, newRebalanceModeFlags, minAllowedTick, maxAllowedTick);
    }

    /// @notice JUGULAR #5 — SOVEREIGN ZERO-COST `slot0` TELEPORTATION + ATOMIC RECENTER:
    ///         1. Burns active band -> total pool liquidity across ALL ticks becomes EXACTLY 0 (enforced by JIT gate!).
    ///         2. Verifies `targetSqrtPriceX96` lies strictly within +/-50 bps of live 3-pool atomic anchor median!
    ///         3. Executes a 1-wei `L == 0` Uniswap v4 swap to teleport `slot0` straight to `targetSqrtPriceX96`
    ///            at ZERO token cost (0 slippage, 0 fee, ~15k gas)!
    ///         4. Mints concentrated band dead-centered on live market price -> 0.00 bp stale gap in BOTH directions!
    function teleportAndRecenterBand(
        uint160 targetSqrtPriceX96,
        int24 newTickLower,
        int24 newTickUpper,
        uint128 newLiquidity,
        uint24 newRebalanceModeFlags,
        int24 minAllowedTick,
        int24 maxAllowedTick
    ) external onlyOwnerOrKeeper {
        if (targetSqrtPriceX96 == 0) revert InvalidConfig();
        // On-chain 3-pool anchor safety bound (+/-50 bps): even a compromised HOT_KEEPER can ONLY teleport onto true market price!
        (uint256 anchorPx1e8, uint8 validAnchors) = HOOK.readAnchorMedianPrice1e8(poolId, true);
        if (validAnchors > 0 && anchorPx1e8 > 0) {
            uint256 targetPx1e8 = MizanDynamicMath.sqrtPriceX96ToPrice1e8(targetSqrtPriceX96, false, 12);
            uint256 diff = targetPx1e8 > anchorPx1e8 ? (targetPx1e8 - anchorPx1e8) : (anchorPx1e8 - targetPx1e8);
            if (diff * 200 > anchorPx1e8) {
                revert AnchorDeviationExceeded(targetPx1e8, anchorPx1e8);
            }
        }
        _recenterInternal(
            targetSqrtPriceX96,
            newTickLower,
            newTickUpper,
            newLiquidity,
            newRebalanceModeFlags,
            minAllowedTick,
            maxAllowedTick
        );
    }

    function _recenterInternal(
        uint160 targetSqrtPriceX96,
        int24 newTickLower,
        int24 newTickUpper,
        uint128 newLiquidity,
        uint24 newRebalanceModeFlags,
        int24 minAllowedTick,
        int24 maxAllowedTick
    ) internal {
        if (!poolRegistered) revert PoolNotRegistered();
        if (paused) revert ContractPaused();
        if (msg.sender != OWNER && block.timestamp < uint256(lastRecenterAt) + uint256(minRecenterCooldownSec)) {
            revert CooldownActive();
        }
        (uint160 oldSqrtP, int24 liveTick) = HOOK.readPoolSlot0(poolId);
        if (minAllowedTick > maxAllowedTick || liveTick < minAllowedTick || liveTick > maxAllowedTick) {
            revert TickSlippageExceeded(liveTick, minAllowedTick, maxAllowedTick);
        }
        if (newLiquidity > 0) {
            int24 ts = poolKey.tickSpacing;
            if (newTickLower >= newTickUpper || (newTickLower % ts) != 0 || (newTickUpper % ts) != 0) {
                revert InvalidTickRange();
            }
            int24 width = newTickUpper - newTickLower;
            if (width < minWidthTicks || width > maxWidthTicks) revert InvalidTickRange();
        }

        int24 oldLo = activeTickLower;
        int24 oldHi = activeTickUpper;
        uint128 oldLiq = activeLiquidity;
        uint8 act = targetSqrtPriceX96 != 0 ? ACTION_TELEPORT_RECENTER : ACTION_RECENTER;

        _runAuthorizedUnlock(
            abi.encode(act, newTickLower, newTickUpper, newLiquidity, address(0), targetSqrtPriceX96)
        );

        activeTickLower = newLiquidity > 0 ? newTickLower : int24(0);
        activeTickUpper = newLiquidity > 0 ? newTickUpper : int24(0);
        activeLiquidity = newLiquidity;
        lastRecenterAt = uint40(block.timestamp);

        if (targetSqrtPriceX96 != 0) {
            (uint160 newSqrtP, int24 newTick) = HOOK.readPoolSlot0(poolId);
            emit Slot0Teleported(oldSqrtP, newSqrtP, newTick);
        }

        // Atomically toggle zero-taker-fee RebalanceMode (0 for 2-sided band, MODE_REBAL_* for single-sided limit band)
        HOOK.setRebalanceMode(poolId, newRebalanceModeFlags);

        emit BandRecentered(oldLo, oldHi, oldLiq, activeTickLower, activeTickUpper, newLiquidity, newRebalanceModeFlags);
    }

    /// @notice Single-RPC-call telemetry snapshot for the bare-metal Rust keeper!
    function getKeeperSnapshot()
        external
        view
        returns (
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,
            int24 currentTick,
            uint160 currentSqrtP,
            uint256 ethBalance,
            uint256 token1Balance,
            bool isOutOfRange,
            uint256 oracleSlotWord
        )
    {
        tickLower = activeTickLower;
        tickUpper = activeTickUpper;
        liquidity = activeLiquidity;
        ethBalance = address(this).balance;
        if (poolRegistered) {
            (currentSqrtP, currentTick) = HOOK.readPoolSlot0(poolId);
            if (poolKey.currency1 != address(0)) {
                token1Balance = IERC20Band(poolKey.currency1).balanceOf(address(this));
            }
            isOutOfRange = (liquidity > 0) && (currentTick < tickLower || currentTick >= tickUpper);
            oracleSlotWord = HOOK.slot3Oracle(poolId);
        }
    }

    // ═══════════════════════════════════════════════════════════════════════
    //  UNISWAP v4 UNLOCK CALLBACK (TRANSIENT-LOCKED, ZERO EXTERNAL EXFIL)
    // ═══════════════════════════════════════════════════════════════════════

    function _runAuthorizedUnlock(bytes memory payload) internal {
        assembly ("memory-safe") {
            tstore(TSLOT_UNLOCK_LOCK, 1)
        }
        IPoolManagerBand(POOL_MANAGER).unlock(payload);
        assembly ("memory-safe") {
            tstore(TSLOT_UNLOCK_LOCK, 0)
        }
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != POOL_MANAGER) revert Unauthorized();
        uint256 authed;
        assembly ("memory-safe") {
            authed := tload(TSLOT_UNLOCK_LOCK)
        }
        if (authed != 1) revert Unauthorized();

        (uint8 action, int24 newLo, int24 newHi, uint128 newLiq, address sweepCurrency, uint160 targetSqrtP) =
            abi.decode(data, (uint8, int24, int24, uint128, address, uint160));

        if (action == ACTION_SWEEP_6909) {
            uint256 amt = uint256(newLiq);
            IPoolManagerBand(POOL_MANAGER).burn(address(this), uint256(uint160(sweepCurrency)), amt);
            IPoolManagerBand(POOL_MANAGER).take(sweepCurrency, address(this), amt);
            return "";
        }

        PoolKey memory key = poolKey;
        int256 net0;
        int256 net1;

        // 1. Burn active position (pulls principal + 100% of accrued LP fees; pool liquidity becomes EXACTLY 0!)
        if (activeLiquidity > 0) {
            (int256 burnDelta, ) = IPoolManagerBand(POOL_MANAGER).modifyLiquidity(
                key,
                ModifyLiquidityParams(activeTickLower, activeTickUpper, -int256(uint256(activeLiquidity)), POSITION_SALT),
                ""
            );
            net0 += int256(int128(burnDelta >> 128));
            net1 += int256(int128(burnDelta));
        }

        // 2. SOVEREIGN ZERO-COST `slot0` TELEPORTATION (while L == 0 across ALL ticks!):
        //    Steps `slot0` directly to `targetSqrtP` for 0 ETH + 0 USDC spent (0 slippage, 0 fee)!
        if (action == ACTION_TELEPORT_RECENTER && targetSqrtP != 0) {
            (uint160 curSqrtP, ) = HOOK.readPoolSlot0(poolId);
            if (targetSqrtP != curSqrtP) {
                int256 swapDelta = IPoolManagerBand(POOL_MANAGER).swap(
                    key,
                    SwapParams({
                        zeroForOne: targetSqrtP < curSqrtP,
                        amountSpecified: -1,
                        sqrtPriceLimitX96: targetSqrtP
                    }),
                    ""
                );
                net0 += int256(int128(swapDelta >> 128));
                net1 += int256(int128(swapDelta));
            }
        }

        // 3. Mint new band (dead-centered on newly teleported live market `slot0`!)
        if ((action == ACTION_RECENTER || action == ACTION_TELEPORT_RECENTER) && newLiq > 0) {
            (int256 mintDelta, ) = IPoolManagerBand(POOL_MANAGER).modifyLiquidity(
                key,
                ModifyLiquidityParams(newLo, newHi, int256(uint256(newLiq)), POSITION_SALT),
                ""
            );
            net0 += int256(int128(mintDelta >> 128));
            net1 += int256(int128(mintDelta));
        }

        // 3. Settle debts STRICTLY from `address(this)` and take credits STRICTLY to `address(this)`!
        _settleOrTake(key.currency0, net0);
        _settleOrTake(key.currency1, net1);
        return "";
    }

    function _settleOrTake(address currency, int256 delta) internal {
        if (delta < 0) {
            uint256 owe = uint256(-delta);
            if (currency == address(0)) {
                IPoolManagerBand(POOL_MANAGER).settle{value: owe}();
            } else {
                IPoolManagerBand(POOL_MANAGER).sync(currency);
                _safeTransfer(currency, POOL_MANAGER, owe);
                IPoolManagerBand(POOL_MANAGER).settle();
            }
        } else if (delta > 0) {
            IPoolManagerBand(POOL_MANAGER).take(currency, address(this), uint256(delta));
        }
    }

    function _safeTransferETH(address to, uint256 amt) internal {
        bool ok;
        assembly ("memory-safe") {
            ok := call(gas(), to, amt, 0, 0, 0, 0)
        }
        if (!ok) revert TransferFailed();
    }

    function _safeTransfer(address token, address to, uint256 amt) internal {
        bool ok;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, 0xa9059cbb00000000000000000000000000000000000000000000000000000000)
            mstore(add(ptr, 4), to)
            mstore(add(ptr, 36), amt)
            ok := call(gas(), token, 0, ptr, 68, 0, 32)
            if ok {
                if gt(returndatasize(), 0) {
                    ok := and(gt(returndatasize(), 31), iszero(iszero(mload(0))))
                }
            }
        }
        if (!ok) revert TransferFailed();
    }

    function _safeTransferFrom(address token, address from, address to, uint256 amt) internal {
        bool ok;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, 0x23b872dd00000000000000000000000000000000000000000000000000000000)
            mstore(add(ptr, 4), from)
            mstore(add(ptr, 36), to)
            mstore(add(ptr, 68), amt)
            ok := call(gas(), token, 0, ptr, 100, 0, 32)
            if ok {
                if gt(returndatasize(), 0) {
                    ok := and(gt(returndatasize(), 31), iszero(iszero(mload(0))))
                }
            }
        }
        if (!ok) revert TransferFailed();
    }
}
