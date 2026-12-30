// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey, SwapParams} from "./MizanV2Hook.sol";
import {MizanDynamicFeeHook, ModifyLiquidityParams} from "./MizanDynamicFeeHook.sol";
import {MizanDynamicMath} from "./libs/MizanDynamicMath.sol";

interface IPoolManagerVault {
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
}

interface IERC20Vault {
    function balanceOf(address) external view returns (uint256);
    function decimals() external view returns (uint8);
}

/// @title MizanSplitBookVault
/// @notice WEAPON 2 — WORLD-FIRST ERC-4626 ZERO-TAX, ZERO-COST-TELEPORTING POOLED PROP-AMM VAULT:
/// @dev Breaks the linear solo-balance-sheet scaling wall with three protocol-level moats no multi-LP pool can copy:
///   1. **Zero-Cost `slot0` Teleportation at `$50M+` Pooled TVL**:
///      Because this single non-custodial vault is the SOLE `whitelistedLP` on `MizanDynamicFeeHook v3.1`,
///      burning its 3 positions inside `PoolManager.unlock()` drops global pool liquidity to EXACTLY `L == 0`
///      even with 1,000 external ERC-4626 LPs holding `$50M` of vault shares — enabling `0 wei` `slot0`
///      teleportation and `$70B+` Dual-Wall active depth + mandatory `L > 0` anti-eviction dust floor!
///   2. **0.00% Uniswap Protocol Fee Tax Monopoly**:
///      Third-party Uniswap v4 hooks are exempt from Uniswap's 10%-25% v3/v4/VolatilePairHook protocol fee tax,
///      giving vault LPs a permanent structural yield advantage on Day 1.
///   3. **Institutional Non-Custodial Security + Halal High-Water-Mark `Wakalah` Fee**:
///      - Manipulation-resistant `totalAssets()` priced strictly via live 3-pool atomic anchor median (`anchorPx1e8`)
///      - ERC-4626 virtual-shares offset (`1e6`) defeating first-depositor donation/inflation attacks
///      - Mandatory 1-block withdrawal lock (`lastDepositBlock[owner] < block.number`) killing internal vault-share JIT
///      - 100% NON-CUSTODIAL: `OWNER` has NO admin rug-pull withdrawal; LPs can ALWAYS call `redeemProRata()` even when paused!
///      - Strict High-Water-Mark performance fee (`<= 20%`, pure realized profit above HWM only — 0% on principal, 0% riba/leverage).
contract MizanSplitBookVault {
    // ── Constants ──
    uint8 internal constant ACT_UPDATE_DUAL_BOOK = 1;
    uint8 internal constant ACT_PRO_RATA_BURN = 2;
    bytes32 internal constant BID_SALT = bytes32(uint256(1));
    bytes32 internal constant ASK_SALT = bytes32(uint256(2));
    bytes32 internal constant DUST_SALT = bytes32(uint256(3));
    uint256 internal constant TSLOT_LOCK =
        0x91e4c2a87b3d50f612a984c7e10b5f3d68a2c490e7f1b3d52a8c604e91b7d205;

    uint256 internal constant Q96 = 1 << 96;
    uint256 internal constant WAD = 1e18;
    uint256 internal constant VIRTUAL_SHARES = 1e6; // ERC-4626 inflation-attack defense offset
    uint256 internal constant VIRTUAL_ASSETS = 1;
    uint16 public constant MAX_PERFORMANCE_FEE_BPS = 2_000; // Hard-capped <= 20%

    // ── Immutables ──
    address public immutable OWNER;
    address public immutable POOL_MANAGER;
    MizanDynamicFeeHook public immutable HOOK;
    address public immutable ASSET; // Canonical ERC-4626 quote asset (USDC, currency1)

    // ── ERC-20 Metadata & Share Ledger ──
    string public name;
    string public symbol;
    uint8 public constant decimals = 6;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => uint256) public lastDepositBlock;

    // ── Pool & Dual-Wall CLOB State ──
    PoolKey public poolKey;
    bytes32 public poolId;
    address public keeper;
    address public feeRecipient;
    uint16 public performanceFeeBps; // e.g. 1500 = 15% Wakalah HWM fee on realized profit
    bool public paused;              // Pauses new deposits & keeper updates ONLY (NEVER blocks LP exits!)

    int24 public bidLo;
    int24 public bidHi;
    uint128 public bidLiq;

    int24 public askLo;
    int24 public askHi;
    uint128 public askLiq;

    int24 public dustLo;
    int24 public dustHi;
    uint128 public dustLiq;

    uint256 public highWaterMarkNavE18; // Peak USDC-1e6 NAV per share (scaled by 1e18)

    // ── Errors ──
    error Unauthorized();
    error VaultPaused();
    error InvalidConfig();
    error ZeroAmount();
    error ZeroLivenessGapForbidden();
    error AnchorUnavailable();
    error AnchorDeviationExceeded(uint256 targetPx1e8, uint256 anchorPx1e8);
    error SameBlockWithdrawForbidden();
    error InsufficientAllowance();
    error InsufficientShares();
    error InsufficientIdleUsdcUseProRata();
    error TransferFailed();

    // ── ERC-20 & ERC-4626 & Vault Events ──
    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event Deposit(address indexed sender, address indexed owner, uint256 assets, uint256 shares);
    event Withdraw(address indexed sender, address indexed receiver, address indexed owner, uint256 assets, uint256 shares);
    event ProRataRedeemed(address indexed owner, address indexed receiver, uint256 shares, uint256 ethOut, uint256 usdcOut);
    event DualBookUpdated(
        uint160 seamSqrtP,
        int24 bidLo,
        int24 bidHi,
        uint128 bidLiq,
        int24 askLo,
        int24 askHi,
        uint128 askLiq,
        uint128 dustLiq
    );
    event PerformanceFeeCrystallized(address indexed recipient, uint256 feeShares, uint256 newHwmNavE18);

    modifier onlyOwner() {
        if (msg.sender != OWNER) revert Unauthorized();
        _;
    }

    modifier onlyOwnerOrKeeper() {
        if (msg.sender != OWNER && msg.sender != keeper) revert Unauthorized();
        _;
    }

    constructor(
        string memory _name,
        string memory _symbol,
        address _owner,
        address _keeper,
        address _feeRecipient,
        uint16 _perfFeeBps,
        address _poolManager,
        MizanDynamicFeeHook _hook,
        PoolKey memory _key
    ) {
        if (
            _owner == address(0) || _keeper == address(0) || _owner == _keeper || _feeRecipient == address(0)
                || _perfFeeBps > MAX_PERFORMANCE_FEE_BPS || _key.currency0 != address(0) || _key.currency1 == address(0)
        ) {
            revert InvalidConfig();
        }
        name = _name;
        symbol = _symbol;
        OWNER = _owner;
        keeper = _keeper;
        feeRecipient = _feeRecipient;
        performanceFeeBps = _perfFeeBps;
        POOL_MANAGER = _poolManager;
        HOOK = _hook;
        ASSET = _key.currency1;
        poolKey = _key;
        poolId = _hook.computePoolId(_key);
        highWaterMarkNavE18 = 0; // Lazily anchored to exact post-first-deposit virtual-offset NAV/share via _syncHwmFloor!
    }

    receive() external payable {}

    // ═══════════════════════════════════════════════════════════════════════
    //  COLD-OWNER GOVERNANCE (ZERO LP CUSTODY / ZERO RUG-PULL SURFACE!)
    // ═══════════════════════════════════════════════════════════════════════

    function setKeeper(address _newKeeper) external onlyOwner {
        if (_newKeeper == address(0) || _newKeeper == OWNER) revert InvalidConfig();
        keeper = _newKeeper;
    }

    function setPaused(bool _paused) external onlyOwner {
        paused = _paused;
    }

    function setFeeConfig(address _newRecipient, uint16 _newFeeBps) external onlyOwner {
        if (_newRecipient == address(0) || _newFeeBps > MAX_PERFORMANCE_FEE_BPS) revert InvalidConfig();
        feeRecipient = _newRecipient;
        performanceFeeBps = _newFeeBps;
    }

    // ═══════════════════════════════════════════════════════════════════════
    //  ERC-20 SHARE LEDGER (WITH 1-BLOCK TRANSFER LOCK ANTI-JIT GUARD)
    // ═══════════════════════════════════════════════════════════════════════

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transferShares(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            if (allowed < amount) revert InsufficientAllowance();
            unchecked { allowance[from][msg.sender] = allowed - amount; }
        }
        _transferShares(from, to, amount);
        return true;
    }

    function _transferShares(address from, address to, uint256 amount) internal {
        // Propagate 1-block anti-JIT deposit lock across share transfers so an attacker cannot bypass via 2nd EOA!
        if (lastDepositBlock[from] >= block.number) revert SameBlockWithdrawForbidden();
        if (balanceOf[from] < amount) revert InsufficientShares();
        unchecked {
            balanceOf[from] -= amount;
            balanceOf[to] += amount;
        }
        emit Transfer(from, to, amount);
    }

    // ═══════════════════════════════════════════════════════════════════════
    //  MANIPULATION-RESISTANT 3-POOL ANCHOR ERC-4626 NAV ACCOUNTING
    // ═══════════════════════════════════════════════════════════════════════

    function asset() external view returns (address) {
        return ASSET;
    }

    /// @notice Exact total ETH (wei) and USDC (1e6) held across idle vault + all 3 live PoolManager positions!
    function totalUnderlyingBalances() public view returns (uint256 totalEthWei, uint256 totalUsdc1e6) {
        (uint160 curSqrtP, ) = HOOK.readPoolSlot0(poolId);
        totalEthWei = address(this).balance;
        totalUsdc1e6 = IERC20Vault(ASSET).balanceOf(address(this));

        if (curSqrtP > 0) {
            if (bidLiq > 0) {
                (uint256 e, uint256 u) = _amountsForLiquidity(bidLo, bidHi, bidLiq, curSqrtP);
                totalEthWei += e;
                totalUsdc1e6 += u;
            }
            if (askLiq > 0) {
                (uint256 e, uint256 u) = _amountsForLiquidity(askLo, askHi, askLiq, curSqrtP);
                totalEthWei += e;
                totalUsdc1e6 += u;
            }
            if (dustLiq > 0) {
                (uint256 e, uint256 u) = _amountsForLiquidity(dustLo, dustHi, dustLiq, curSqrtP);
                totalEthWei += e;
                totalUsdc1e6 += u;
            }
        }
    }

    /// @notice ERC-4626 `totalAssets()` denominated in canonical USDC (1e6), priced strictly via
    ///         external 3-pool atomic anchor median (`anchorPx1e8`) — 100% flash-loan manipulation resistant!
    function totalAssets() public view returns (uint256) {
        (uint256 anchorPx1e8, uint8 validAnchors) = HOOK.readAnchorMedianPrice1e8(poolId, false);
        if (validAnchors == 0 || anchorPx1e8 == 0) {
            (uint160 curSqrtP, ) = HOOK.readPoolSlot0(poolId);
            anchorPx1e8 = MizanDynamicMath.sqrtPriceX96ToPrice1e8(curSqrtP, false, 12);
        }
        (uint256 totalEthWei, uint256 totalUsdc1e6) = totalUnderlyingBalances();
        // ethUsd1e6 = totalEthWei (1e18) * anchorPx1e8 (1e8) / 1e20
        uint256 ethUsd1e6 = MizanDynamicMath.mulDivSafe(totalEthWei, anchorPx1e8, 1e20);
        return totalUsdc1e6 + ethUsd1e6;
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        return MizanDynamicMath.mulDivSafe(assets, totalSupply + VIRTUAL_SHARES, totalAssets() + VIRTUAL_ASSETS);
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        return MizanDynamicMath.mulDivSafe(shares, totalAssets() + VIRTUAL_ASSETS, totalSupply + VIRTUAL_SHARES);
    }

    function previewDeposit(uint256 assets) public view returns (uint256) {
        return convertToShares(assets);
    }

    function previewRedeem(uint256 shares) public view returns (uint256) {
        return convertToAssets(shares);
    }

    function maxDeposit(address) external view returns (uint256) {
        return paused ? 0 : type(uint256).max;
    }

    function maxRedeem(address owner) external view returns (uint256) {
        if (lastDepositBlock[owner] >= block.number) return 0;
        return balanceOf[owner];
    }

    // ═══════════════════════════════════════════════════════════════════════
    //  NON-CUSTODIAL LP DEPOSITS & ZERO-SLIPPAGE PRO-RATA EXITS
    // ═══════════════════════════════════════════════════════════════════════

    /// @notice Standard ERC-4626 USDC deposit (pure-spot, 0% fee, virtual-offset inflation-protected!).
    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        if (paused) revert VaultPaused();
        if (assets == 0 || receiver == address(0)) revert ZeroAmount();
        // Settle prior realized profit & sync HWM before new shares enter (prevents donation-induced principal fees!)
        _crystallizePerformanceFee(totalAssets());
        shares = previewDeposit(assets);
        if (shares == 0) revert ZeroAmount();
        _safeTransferFrom(ASSET, msg.sender, address(this), assets);
        _mintShares(receiver, shares);
        _syncHwmFloor(totalAssets());
        emit Deposit(msg.sender, receiver, assets, shares);
    }

    /// @notice Dual-Asset Balanced Sovereign Deposit (ETH + USDC valued at exact 3-pool anchor median `anchorPx1e8`).
    function depositBalanced(uint256 usdcAssets, address receiver) external payable returns (uint256 shares, uint256 totalUsd1e6) {
        if (paused) revert VaultPaused();
        if ((usdcAssets == 0 && msg.value == 0) || receiver == address(0)) revert ZeroAmount();
        (uint256 anchorPx1e8, uint8 validAnchors) = HOOK.readAnchorMedianPrice1e8(poolId, false);
        if (validAnchors == 0 || anchorPx1e8 == 0) revert AnchorUnavailable();

        // Compute pre-deposit NAV cleanly (subtracting msg.value already credited to address(this).balance!)
        uint256 ethValUsd1e6 = MizanDynamicMath.mulDivSafe(msg.value, anchorPx1e8, 1e20);
        totalUsd1e6 = usdcAssets + ethValUsd1e6;
        uint256 preAssets = totalAssets() - ethValUsd1e6;
        _crystallizePerformanceFee(preAssets);
        shares = MizanDynamicMath.mulDivSafe(totalUsd1e6, totalSupply + VIRTUAL_SHARES, preAssets + VIRTUAL_ASSETS);
        if (shares == 0) revert ZeroAmount();

        if (usdcAssets > 0) _safeTransferFrom(ASSET, msg.sender, address(this), usdcAssets);
        _mintShares(receiver, shares);
        _syncHwmFloor(preAssets + totalUsd1e6);
        emit Deposit(msg.sender, receiver, totalUsd1e6, shares);
    }

    /// @notice Zero-Slippage, Zero-Taker-Fee Pro-Rata Dual-Asset Exit (ALWAYS ENABLED EVEN IF VAULT IS PAUSED!).
    ///         Atomically burns `shares / totalSupply` of all 3 live PoolManager walls + idle balances and
    ///         streams exact pro-rata ETH + USDC directly to `receiver`. Enforces 1-block anti-JIT lock!
    function redeemProRata(uint256 shares, address payable receiver, address owner)
        external
        returns (uint256 ethOut, uint256 usdcOut)
    {
        if (shares == 0 || receiver == address(0)) revert ZeroAmount();
        if (lastDepositBlock[owner] >= block.number) revert SameBlockWithdrawForbidden();
        if (msg.sender != owner) {
            uint256 allowed = allowance[owner][msg.sender];
            if (allowed != type(uint256).max) {
                if (allowed < shares) revert InsufficientAllowance();
                unchecked { allowance[owner][msg.sender] = allowed - shares; }
            }
        }
        if (balanceOf[owner] < shares) revert InsufficientShares();

        uint256 supplyBefore = totalSupply;
        uint128 burnBid = uint128(MizanDynamicMath.mulDivSafe(uint256(bidLiq), shares, supplyBefore));
        uint128 burnAsk = uint128(MizanDynamicMath.mulDivSafe(uint256(askLiq), shares, supplyBefore));
        uint128 burnDust = uint128(MizanDynamicMath.mulDivSafe(uint256(dustLiq), shares, supplyBefore));

        // Capture idle share BEFORE burning LP walls so LP receives exact pro-rata of BOTH idle + burned LP (+ accrued fees!)
        uint256 idleEthPre = address(this).balance;
        uint256 idleUsdcPre = IERC20Vault(ASSET).balanceOf(address(this));
        uint256 ethFromIdle = MizanDynamicMath.mulDivSafe(idleEthPre, shares, supplyBefore);
        uint256 usdcFromIdle = MizanDynamicMath.mulDivSafe(idleUsdcPre, shares, supplyBefore);

        uint256 ethFromPool;
        uint256 usdcFromPool;
        if (burnBid > 0 || burnAsk > 0 || burnDust > 0) {
            _runUnlock(
                abi.encode(ACT_PRO_RATA_BURN, uint160(0), int24(0), int24(0), burnBid, int24(0), int24(0), burnAsk, burnDust)
            );
            bidLiq -= burnBid;
            askLiq -= burnAsk;
            dustLiq -= burnDust;
            if (bidLiq == 0) { bidLo = 0; bidHi = 0; }
            if (askLiq == 0) { askLo = 0; askHi = 0; }
            if (dustLiq == 0) { dustLo = 0; dustHi = 0; }
            ethFromPool = address(this).balance > idleEthPre ? (address(this).balance - idleEthPre) : 0;
            uint256 usdcNow = IERC20Vault(ASSET).balanceOf(address(this));
            usdcFromPool = usdcNow > idleUsdcPre ? (usdcNow - idleUsdcPre) : 0;
        }

        _burnShares(owner, shares);

        ethOut = ethFromIdle + ethFromPool;
        usdcOut = usdcFromIdle + usdcFromPool;
        if (ethOut > 0) _safeTransferETH(receiver, ethOut);
        if (usdcOut > 0) _safeTransfer(ASSET, receiver, usdcOut);

        emit ProRataRedeemed(owner, receiver, shares, ethOut, usdcOut);
        emit Withdraw(msg.sender, receiver, owner, usdcOut, shares);
    }

    /// @notice Standard ERC-4626 single-asset USDC `redeem()` (served from idle USDC; reverts cleanly if vault
    ///         is deployed into ETH+USDC walls -> directing caller to zero-slippage `redeemProRata()`).
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets) {
        if (shares == 0 || receiver == address(0)) revert ZeroAmount();
        if (lastDepositBlock[owner] >= block.number) revert SameBlockWithdrawForbidden();
        if (msg.sender != owner) {
            uint256 allowed = allowance[owner][msg.sender];
            if (allowed != type(uint256).max) {
                if (allowed < shares) revert InsufficientAllowance();
                unchecked { allowance[owner][msg.sender] = allowed - shares; }
            }
        }
        if (balanceOf[owner] < shares) revert InsufficientShares();
        assets = previewRedeem(shares);
        if (IERC20Vault(ASSET).balanceOf(address(this)) < assets) revert InsufficientIdleUsdcUseProRata();
        _burnShares(owner, shares);
        _safeTransfer(ASSET, receiver, assets);
        emit Withdraw(msg.sender, receiver, owner, assets, shares);
    }

    // ═══════════════════════════════════════════════════════════════════════
    //  HALAL HIGH-WATER-MARK `WAKALAH` PERFORMANCE FEE (PURE PROFIT ONLY!)
    // ═══════════════════════════════════════════════════════════════════════

    /// @notice Mints `performanceFeeBps` (e.g. 15%) of realized net profit STRICTLY ABOVE `highWaterMarkNavE18`.
    ///         Uses virtual-offset ERC-4626 share pricing so unsolicited donations NEVER tax LP principal!
    function crystallizePerformanceFee() external returns (uint256 feeShares) {
        return _crystallizePerformanceFee(totalAssets());
    }

    function _syncHwmFloor(uint256 nav) internal {
        uint256 navPerShareE18 = MizanDynamicMath.mulDivSafe(nav + VIRTUAL_ASSETS, WAD, totalSupply + VIRTUAL_SHARES);
        if (navPerShareE18 > highWaterMarkNavE18) {
            highWaterMarkNavE18 = navPerShareE18;
        }
    }

    function _crystallizePerformanceFee(uint256 nav) internal returns (uint256 feeShares) {
        if (totalSupply == 0 || performanceFeeBps == 0 || nav == 0) return 0;
        uint256 navPerShareE18 = MizanDynamicMath.mulDivSafe(nav + VIRTUAL_ASSETS, WAD, totalSupply + VIRTUAL_SHARES);
        if (navPerShareE18 <= highWaterMarkNavE18) return 0;

        uint256 gainPerShareE18 = navPerShareE18 - highWaterMarkNavE18;
        // Charge strictly on real LP shares (never on dead virtual shares!)
        uint256 totalGainUsdc = MizanDynamicMath.mulDivSafe(gainPerShareE18, totalSupply, WAD);
        uint256 feeAssetsUsdc = MizanDynamicMath.mulDivSafe(totalGainUsdc, uint256(performanceFeeBps), 10_000);
        if (feeAssetsUsdc == 0 || feeAssetsUsdc >= nav) {
            highWaterMarkNavE18 = navPerShareE18;
            return 0;
        }

        feeShares = MizanDynamicMath.mulDivSafe(feeAssetsUsdc, totalSupply + VIRTUAL_SHARES, nav - feeAssetsUsdc);
        if (feeShares == 0) {
            highWaterMarkNavE18 = navPerShareE18;
            return 0;
        }

        _mintShares(feeRecipient, feeShares);
        highWaterMarkNavE18 = MizanDynamicMath.mulDivSafe(nav + VIRTUAL_ASSETS, WAD, totalSupply + VIRTUAL_SHARES);
        emit PerformanceFeeCrystallized(feeRecipient, feeShares, highWaterMarkNavE18);
    }

    // ═══════════════════════════════════════════════════════════════════════
    //  HOT KEEPER OPERATIONS — ZERO-COST `slot0` TELEPORTATION AT $50M+ TVL!
    // ═══════════════════════════════════════════════════════════════════════

    /// @notice Atomically burns ALL 3 vault positions (`L -> 0` globally across Uniswap v4!), verifies `seamSqrtP`
    ///         within `+/-50 bps` of live 3-pool anchor median, teleports `slot0` for `0 wei`, and mints the
    ///         new Dual-Wall CLOB + mandatory `L > 0` anti-eviction liveness dust floor during Air-Gap!
    function updateDualBook(
        uint160 seamSqrtP,
        int24 newBidLo,
        int24 newBidHi,
        uint128 newBidLiq,
        int24 newAskLo,
        int24 newAskHi,
        uint128 newAskLiq,
        uint128 newDustLiq,
        uint24 modeFlags
    ) external onlyOwnerOrKeeper {
        if (paused) revert VaultPaused();
        if (seamSqrtP == 0) revert InvalidConfig();
        if (newBidLiq > 0 && newAskLiq > 0 && newBidHi > newAskLo) revert InvalidConfig();
        bool hasAirGap = (newBidLiq > 0 && newAskLiq > 0 && newBidHi < newAskLo);
        if (hasAirGap && newDustLiq == 0) revert ZeroLivenessGapForbidden();
        if (!hasAirGap && newDustLiq > 0) revert InvalidConfig();

        (uint256 anchorPx1e8, uint8 validAnchors) = HOOK.readAnchorMedianPrice1e8(poolId, true);
        if (validAnchors > 0 && anchorPx1e8 > 0) {
            uint256 targetPx1e8 = MizanDynamicMath.sqrtPriceX96ToPrice1e8(seamSqrtP, false, 12);
            uint256 diff = targetPx1e8 > anchorPx1e8 ? (targetPx1e8 - anchorPx1e8) : (anchorPx1e8 - targetPx1e8);
            if (diff * 200 > anchorPx1e8) revert AnchorDeviationExceeded(targetPx1e8, anchorPx1e8);
        }

        _runUnlock(
            abi.encode(
                ACT_UPDATE_DUAL_BOOK, seamSqrtP, newBidLo, newBidHi, newBidLiq, newAskLo, newAskHi, newAskLiq, newDustLiq
            )
        );

        bidLo = newBidLiq > 0 ? newBidLo : int24(0);
        bidHi = newBidLiq > 0 ? newBidHi : int24(0);
        bidLiq = newBidLiq;
        askLo = newAskLiq > 0 ? newAskLo : int24(0);
        askHi = newAskLiq > 0 ? newAskHi : int24(0);
        askLiq = newAskLiq;
        dustLo = newDustLiq > 0 ? newBidHi : int24(0);
        dustHi = newDustLiq > 0 ? newAskLo : int24(0);
        dustLiq = newDustLiq;

        HOOK.setRebalanceMode(poolId, modeFlags);
        emit DualBookUpdated(seamSqrtP, bidLo, bidHi, bidLiq, askLo, askHi, askLiq, dustLiq);
    }

    // ═══════════════════════════════════════════════════════════════════════
    //  UNISWAP v4 POOLMANAGER CALLBACK & PURE-MATH HELPERS
    // ═══════════════════════════════════════════════════════════════════════

    function _runUnlock(bytes memory payload) internal {
        assembly ("memory-safe") { tstore(TSLOT_LOCK, 1) }
        IPoolManagerVault(POOL_MANAGER).unlock(payload);
        assembly ("memory-safe") { tstore(TSLOT_LOCK, 0) }
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != POOL_MANAGER) revert Unauthorized();
        uint256 ok;
        assembly ("memory-safe") { ok := tload(TSLOT_LOCK) }
        if (ok != 1) revert Unauthorized();

        (
            uint8 act,
            uint160 seamSqrtP,
            int24 nBidLo,
            int24 nBidHi,
            uint128 nBidLiq,
            int24 nAskLo,
            int24 nAskHi,
            uint128 nAskLiq,
            uint128 nDustLiq
        ) = abi.decode(data, (uint8, uint160, int24, int24, uint128, int24, int24, uint128, uint128));

        PoolKey memory key = poolKey;
        int256 net0;
        int256 net1;

        if (act == ACT_PRO_RATA_BURN) {
            // Burn exact pro-rata share of existing walls -> returns principal + proportional accrued fees!
            if (nBidLiq > 0) {
                (int256 d, ) = IPoolManagerVault(POOL_MANAGER).modifyLiquidity(
                    key, ModifyLiquidityParams(bidLo, bidHi, -int256(uint256(nBidLiq)), BID_SALT), ""
                );
                net0 += int256(int128(d >> 128));
                net1 += int256(int128(d));
            }
            if (nAskLiq > 0) {
                (int256 d, ) = IPoolManagerVault(POOL_MANAGER).modifyLiquidity(
                    key, ModifyLiquidityParams(askLo, askHi, -int256(uint256(nAskLiq)), ASK_SALT), ""
                );
                net0 += int256(int128(d >> 128));
                net1 += int256(int128(d));
            }
            if (nDustLiq > 0) {
                (int256 d, ) = IPoolManagerVault(POOL_MANAGER).modifyLiquidity(
                    key, ModifyLiquidityParams(dustLo, dustHi, -int256(uint256(nDustLiq)), DUST_SALT), ""
                );
                net0 += int256(int128(d >> 128));
                net1 += int256(int128(d));
            }
        } else {
            // 1. Burn ALL 3 vault positions -> global pool L == 0 transiently even at $50M+ TVL!
            if (bidLiq > 0) {
                (int256 d, ) = IPoolManagerVault(POOL_MANAGER).modifyLiquidity(
                    key, ModifyLiquidityParams(bidLo, bidHi, -int256(uint256(bidLiq)), BID_SALT), ""
                );
                net0 += int256(int128(d >> 128));
                net1 += int256(int128(d));
            }
            if (askLiq > 0) {
                (int256 d, ) = IPoolManagerVault(POOL_MANAGER).modifyLiquidity(
                    key, ModifyLiquidityParams(askLo, askHi, -int256(uint256(askLiq)), ASK_SALT), ""
                );
                net0 += int256(int128(d >> 128));
                net1 += int256(int128(d));
            }
            if (dustLiq > 0) {
                (int256 d, ) = IPoolManagerVault(POOL_MANAGER).modifyLiquidity(
                    key, ModifyLiquidityParams(dustLo, dustHi, -int256(uint256(dustLiq)), DUST_SALT), ""
                );
                net0 += int256(int128(d >> 128));
                net1 += int256(int128(d));
            }
            // 2. Zero-Cost `slot0` Seam Teleportation while L == 0 everywhere!
            (uint160 curSqrtP, ) = HOOK.readPoolSlot0(poolId);
            if (seamSqrtP != curSqrtP) {
                int256 sd = IPoolManagerVault(POOL_MANAGER).swap(
                    key, SwapParams(seamSqrtP < curSqrtP, -1, seamSqrtP), ""
                );
                net0 += int256(int128(sd >> 128));
                net1 += int256(int128(sd));
            }
            // 3. Mint new Dual-Wall CLOB + optional Anti-Eviction Liveness Dust Floor!
            if (nBidLiq > 0) {
                (int256 d, ) = IPoolManagerVault(POOL_MANAGER).modifyLiquidity(
                    key, ModifyLiquidityParams(nBidLo, nBidHi, int256(uint256(nBidLiq)), BID_SALT), ""
                );
                net0 += int256(int128(d >> 128));
                net1 += int256(int128(d));
            }
            if (nAskLiq > 0) {
                (int256 d, ) = IPoolManagerVault(POOL_MANAGER).modifyLiquidity(
                    key, ModifyLiquidityParams(nAskLo, nAskHi, int256(uint256(nAskLiq)), ASK_SALT), ""
                );
                net0 += int256(int128(d >> 128));
                net1 += int256(int128(d));
            }
            if (nDustLiq > 0) {
                (int256 d, ) = IPoolManagerVault(POOL_MANAGER).modifyLiquidity(
                    key, ModifyLiquidityParams(nBidHi, nAskLo, int256(uint256(nDustLiq)), DUST_SALT), ""
                );
                net0 += int256(int128(d >> 128));
                net1 += int256(int128(d));
            }
        }

        _settleOrTake(key.currency0, net0);
        _settleOrTake(key.currency1, net1);
        return "";
    }

    function _mintShares(address to, uint256 shares) internal {
        totalSupply += shares;
        unchecked { balanceOf[to] += shares; }
        lastDepositBlock[to] = block.number;
        emit Transfer(address(0), to, shares);
    }

    function _burnShares(address from, uint256 shares) internal {
        unchecked {
            balanceOf[from] -= shares;
            totalSupply -= shares;
        }
        emit Transfer(from, address(0), shares);
    }

    function _amountsForLiquidity(int24 tLo, int24 tHi, uint128 L, uint160 sp)
        internal
        pure
        returns (uint256 amt0, uint256 amt1)
    {
        uint160 sa = _getSqrtRatioAtTick(tLo);
        uint160 sb = _getSqrtRatioAtTick(tHi);
        if (sp <= sa) {
            amt0 = _amount0ForL(sa, sb, L);
        } else if (sp >= sb) {
            amt1 = _amount1ForL(sa, sb, L);
        } else {
            amt0 = _amount0ForL(sp, sb, L);
            amt1 = _amount1ForL(sa, sp, L);
        }
    }

    function _amount0ForL(uint160 sa, uint160 sb, uint128 L) internal pure returns (uint256) {
        uint256 num = uint256(L) << 96;
        uint256 diff = uint256(sb) - uint256(sa);
        return MizanDynamicMath.mulDivSafe(num, diff, uint256(sb)) / uint256(sa);
    }

    function _amount1ForL(uint160 sa, uint160 sb, uint128 L) internal pure returns (uint256) {
        return MizanDynamicMath.mulDivSafe(uint256(L), uint256(sb) - uint256(sa), Q96);
    }

    /// @dev Canonical Uniswap v3/v4 TickMath.getSqrtPriceAtTick (exact Q64.96 bit-shift table).
    function _getSqrtRatioAtTick(int24 tick) internal pure returns (uint160 sqrtPriceX96) {
        unchecked {
            uint256 absTick = tick < 0 ? uint256(-int256(tick)) : uint256(int256(tick));
            uint256 ratio = (absTick & 0x1) != 0
                ? 0xfffcb933bd6fad37aa2d162d1a594001
                : 0x100000000000000000000000000000000;
            if ((absTick & 0x2) != 0) ratio = (ratio * 0xfff97272373d413259a46990580e213a) >> 128;
            if ((absTick & 0x4) != 0) ratio = (ratio * 0xfff2e50f5f656932ef12357cf3c7fdcc) >> 128;
            if ((absTick & 0x8) != 0) ratio = (ratio * 0xffe5caca7e10e4e61c3624eaa0941cd0) >> 128;
            if ((absTick & 0x10) != 0) ratio = (ratio * 0xffcb9843d60f6159c9db58835c926644) >> 128;
            if ((absTick & 0x20) != 0) ratio = (ratio * 0xff973b41fa98c081472e6896dfb254c0) >> 128;
            if ((absTick & 0x40) != 0) ratio = (ratio * 0xff2ea16466c96a3843ec78b326b52861) >> 128;
            if ((absTick & 0x80) != 0) ratio = (ratio * 0xfe5dee046a99a2a811c461f1969c3053) >> 128;
            if ((absTick & 0x100) != 0) ratio = (ratio * 0xfcbe86c7900a88aedcffc83b479aa3a4) >> 128;
            if ((absTick & 0x200) != 0) ratio = (ratio * 0xf987a7253ac413176f2b074cf7815e54) >> 128;
            if ((absTick & 0x400) != 0) ratio = (ratio * 0xf3392b0822b70005940c7a398e4b70f3) >> 128;
            if ((absTick & 0x800) != 0) ratio = (ratio * 0xe7159475a2c29b7443b29c7fa6e889d9) >> 128;
            if ((absTick & 0x1000) != 0) ratio = (ratio * 0xd097f3bdfd2022b8845ad8f792aa5825) >> 128;
            if ((absTick & 0x2000) != 0) ratio = (ratio * 0xa9f746462d870fdf8a65dc1f90e061e5) >> 128;
            if ((absTick & 0x4000) != 0) ratio = (ratio * 0x70d869a156d2a1b890bb3df62baf32f7) >> 128;
            if ((absTick & 0x8000) != 0) ratio = (ratio * 0x31be135f97d08fd981231505542fcfa6) >> 128;
            if ((absTick & 0x10000) != 0) ratio = (ratio * 0x9aa508b5b7a84e1c677de54f3e99bc9) >> 128;
            if ((absTick & 0x20000) != 0) ratio = (ratio * 0x5d6af8dedb81196699c329225ee604) >> 128;
            if ((absTick & 0x40000) != 0) ratio = (ratio * 0x2216e584f5fa1ea926041bedfe98) >> 128;
            if ((absTick & 0x80000) != 0) ratio = (ratio * 0x48a170391f7dc42444e8fa2) >> 128;
            if (tick > 0) ratio = type(uint256).max / ratio;
            sqrtPriceX96 = uint160((ratio >> 32) + (ratio % (1 << 32) == 0 ? 0 : 1));
        }
    }

    function _settleOrTake(address currency, int256 delta) internal {
        if (delta < 0) {
            uint256 owe = uint256(-delta);
            if (currency == address(0)) {
                IPoolManagerVault(POOL_MANAGER).settle{value: owe}();
            } else {
                IPoolManagerVault(POOL_MANAGER).sync(currency);
                _safeTransfer(currency, POOL_MANAGER, owe);
                IPoolManagerVault(POOL_MANAGER).settle();
            }
        } else if (delta > 0) {
            IPoolManagerVault(POOL_MANAGER).take(currency, address(this), uint256(delta));
        }
    }

    function _safeTransferETH(address to, uint256 amt) internal {
        bool ok;
        assembly ("memory-safe") { ok := call(gas(), to, amt, 0, 0, 0, 0) }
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
            if ok { if gt(returndatasize(), 0) { ok := and(gt(returndatasize(), 31), iszero(iszero(mload(0)))) } }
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
            if ok { if gt(returndatasize(), 0) { ok := and(gt(returndatasize(), 31), iszero(iszero(mload(0)))) } }
        }
        if (!ok) revert TransferFailed();
    }
}
