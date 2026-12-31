// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC4626} from "./libs/ERC4626.sol";
import {MizanAlphaMath} from "./libs/MizanAlphaMath.sol";

interface IMizanOmnibusV3Hook {
    function depositOmnibus(address currency, uint256 amount) external payable;
    function withdrawOmnibus(address currency, uint256 amount, address payable recipient) external;
    function withdrawAllVaultLiquidity(bytes32 pid, address payable recipient) external;
    function vaultBalance(address lpOwner, address currency) external view returns (uint256);
    function getVaultRestingAmounts(bytes32 pid) external view returns (address c0, uint256 amt0, address c1, uint256 amt1);
}

/// @title MizanAlphaVaultV2
/// @notice Zero-admin, EIP-1167 clone-safe ERC-4626 vault with path-independent `isqrt(P_t * 1e36 / P_0)`
///         geometric HODL ratchet, `[35/65..65/35]` skew crystallization gate, and non-custodial dual-asset exit.
contract MizanAlphaVaultV2 is ERC4626 {
    uint16 public constant MAX_PERF_FEE_BPS = 2_000;
    uint256 internal constant WAD = 1e18;
    uint256 internal constant TSLOT_LOCK = 0x51a9e7c240b8f3d16e9a04c8b7f2d3e15a6c8b90d1e2f3a4b5c6d7e8f9a0b1c2;

    address public baseToken;
    address public hook;
    bytes32 public poolId;
    address public v3Anchor;
    bool public v3Invert;
    uint8 public baseDec;
    uint8 public quoteDec;
    address public feeRecipient;
    uint16 public perfFeeBps;
    uint256 public initPx1e8;
    uint256 public hwmAlphaE18;
    bool public initialized;

    error AlreadyInitialized();
    error InvalidConfig();
    error Reentrancy();
    error InsufficientAssetLiquidityUseProRata();

    event AlphaFeeCrystallized(address indexed recipient, uint256 feeShares, uint256 newHwmAlphaE18);
    event ProRataBasketRedeemed(address indexed owner, address indexed receiver, uint256 shares, uint256 assetOut, uint256 baseOut);
    event IdleDeployedToOmnibus(uint256 assetAmt, uint256 baseAmt);

    modifier nonReentrant() {
        uint256 locked;
        assembly ("memory-safe") { locked := tload(TSLOT_LOCK) }
        if (locked != 0) revert Reentrancy();
        assembly ("memory-safe") { tstore(TSLOT_LOCK, 1) }
        _;
        assembly ("memory-safe") { tstore(TSLOT_LOCK, 0) }
    }

    constructor(
        address asset_, address baseToken_, address hook_, bytes32 poolId_, address v3Anchor_, bool v3Invert_,
        address feeRecipient_, uint16 perfFeeBps_, uint256 initPx1e8_, string memory name_, string memory symbol_
    ) {
        if (asset_ == address(0)) initialized = true;
        else _init(asset_, baseToken_, hook_, poolId_, v3Anchor_, v3Invert_, feeRecipient_, perfFeeBps_, initPx1e8_, name_, symbol_);
    }

    receive() external payable {}

    function initialize(
        address asset_, address baseToken_, address hook_, bytes32 poolId_, address v3Anchor_, bool v3Invert_,
        address feeRecipient_, uint16 perfFeeBps_, uint256 initPx1e8_, string memory name_, string memory symbol_
    ) external {
        if (initialized) revert AlreadyInitialized();
        _init(asset_, baseToken_, hook_, poolId_, v3Anchor_, v3Invert_, feeRecipient_, perfFeeBps_, initPx1e8_, name_, symbol_);
    }

    function _init(
        address asset_, address baseToken_, address hook_, bytes32 poolId_, address v3Anchor_, bool v3Invert_,
        address feeRecipient_, uint16 perfFeeBps_, uint256 initPx1e8_, string memory name_, string memory symbol_
    ) internal {
        if (
            asset_ == address(0) || baseToken_ == asset_ || v3Anchor_ == address(0)
                || feeRecipient_ == address(0) || perfFeeBps_ > MAX_PERF_FEE_BPS
        ) revert InvalidConfig();
        initialized = true;
        _initERC4626(asset_, name_, symbol_, 6);
        quoteDec = _decimals - 6;
        baseDec = baseToken_ == address(0) ? 18 : _readAssetDecimals(baseToken_);
        baseToken = baseToken_;
        hook = hook_;
        poolId = poolId_;
        v3Anchor = v3Anchor_;
        bool effInvert = MizanAlphaMath.resolveV3Invert(v3Anchor_, asset_, v3Invert_);
        v3Invert = effInvert;
        feeRecipient = feeRecipient_;
        perfFeeBps = perfFeeBps_;
        uint256 px = initPx1e8_ > 0 ? initPx1e8_ : MizanAlphaMath.readV3AnchorPrice1e8(v3Anchor_, effInvert, baseDec, quoteDec);
        if (px == 0) revert InvalidConfig();
        initPx1e8 = px;
    }

    function currentPrice1e8() public view returns (uint256) {
        uint256 px = MizanAlphaMath.readV3AnchorPrice1e8(v3Anchor, v3Invert, baseDec, quoteDec);
        return px > 0 ? px : initPx1e8;
    }

    function totalTokenBalances() public view returns (uint256 totalAsset, uint256 totalBase) {
        (uint256 iA, uint256 fA, uint256 rA, uint256 iB, uint256 fB, uint256 rB) = _allBuckets();
        return (iA + fA + rA, iB + fB + rB);
    }

    function availableAssetLiquidity() public view returns (uint256) {
        (uint256 iA, uint256 fA, uint256 rA,,,) = _allBuckets();
        return iA + fA + rA;
    }

    function totalAssets() public view override returns (uint256) {
        (uint256 baseVal, uint256 quoteVal,) = _valuation();
        return baseVal + quoteVal;
    }

    function inventorySkewBps() external view returns (uint256) {
        (uint256 baseVal, uint256 quoteVal,) = _valuation();
        return MizanAlphaMath.computeInventorySkewBps(baseVal, quoteVal);
    }

    function maxWithdraw(address owner) public view override returns (uint256) {
        uint256 ownerAssets = convertToAssets(balanceOf[owner]);
        uint256 avail = availableAssetLiquidity();
        return ownerAssets < avail ? ownerAssets : avail;
    }

    function maxRedeem(address owner) public view override returns (uint256) {
        uint256 ownerShares = balanceOf[owner];
        uint256 avail = availableAssetLiquidity();
        return avail >= convertToAssets(ownerShares) ? ownerShares : convertToShares(avail);
    }

    function deposit(uint256 assets, address receiver) public override nonReentrant returns (uint256) {
        return super.deposit(assets, receiver);
    }

    function mint(uint256 shares, address receiver) public override nonReentrant returns (uint256) {
        return super.mint(shares, receiver);
    }

    function withdraw(uint256 assets, address receiver, address owner) public override nonReentrant returns (uint256) {
        return super.withdraw(assets, receiver, owner);
    }

    function redeem(uint256 shares, address receiver, address owner) public override nonReentrant returns (uint256) {
        return super.redeem(shares, receiver, owner);
    }

    function deployIdleToOmnibus() external nonReentrant returns (uint256 assetAmt, uint256 baseAmt) {
        if (hook == address(0)) revert InvalidConfig();
        assetAmt = _tokenBalance(_asset);
        baseAmt = _tokenBalance(baseToken);
        if (assetAmt > 0) {
            _safeApprove(_asset, hook, assetAmt);
            IMizanOmnibusV3Hook(hook).depositOmnibus(_asset, assetAmt);
        }
        if (baseAmt > 0) {
            if (baseToken == address(0)) IMizanOmnibusV3Hook(hook).depositOmnibus{value: baseAmt}(address(0), baseAmt);
            else {
                _safeApprove(baseToken, hook, baseAmt);
                IMizanOmnibusV3Hook(hook).depositOmnibus(baseToken, baseAmt);
            }
        }
        emit IdleDeployedToOmnibus(assetAmt, baseAmt);
    }

    function crystallizeAlphaHwmFee() external nonReentrant returns (uint256 feeShares) {
        return _crystallizeAlpha(false);
    }

    function redeemProRataBasket(uint256 shares, address payable receiver, address owner)
        external
        nonReentrant
        returns (uint256 assetOut, uint256 baseOut)
    {
        if (shares == 0 || receiver == address(0)) revert ZeroAmount();
        if (balanceOf[owner] < shares) revert InsufficientBalance();
        if (msg.sender != owner) _spendAllowance(owner, msg.sender, shares);

        uint256 supplyBefore = totalSupply;
        if (shares == supplyBefore) {
            _burn(owner, shares);
            if (hook != address(0)) {
                if (poolId != bytes32(0)) IMizanOmnibusV3Hook(hook).withdrawAllVaultLiquidity(poolId, payable(address(this)));
                uint256 remA = IMizanOmnibusV3Hook(hook).vaultBalance(address(this), _asset);
                if (remA > 0) IMizanOmnibusV3Hook(hook).withdrawOmnibus(_asset, remA, payable(address(this)));
                uint256 remB = IMizanOmnibusV3Hook(hook).vaultBalance(address(this), baseToken);
                if (remB > 0) IMizanOmnibusV3Hook(hook).withdrawOmnibus(baseToken, remB, payable(address(this)));
            }
            assetOut = _tokenBalance(_asset);
            baseOut = _tokenBalance(baseToken);
        } else {
            (uint256 iA, uint256 fA, uint256 rA, uint256 iB, uint256 fB, uint256 rB) = _allBuckets();
            assetOut = _mulDiv(iA + fA + rA, shares, supplyBefore);
            baseOut = _mulDiv(iB + fB + rB, shares, supplyBefore);
            _burn(owner, shares);
            if (assetOut > iA && hook != address(0)) IMizanOmnibusV3Hook(hook).withdrawOmnibus(_asset, assetOut - iA, payable(address(this)));
            if (baseOut > iB && hook != address(0)) IMizanOmnibusV3Hook(hook).withdrawOmnibus(baseToken, baseOut - iB, payable(address(this)));
            uint256 balA = _tokenBalance(_asset);
            if (assetOut > balA) assetOut = balA;
            uint256 balB = _tokenBalance(baseToken);
            if (baseOut > balB) baseOut = balB;
        }

        if (assetOut > 0) _safeTransfer(_asset, receiver, assetOut);
        if (baseOut > 0) {
            if (baseToken == address(0)) _safeTransferETH(receiver, baseOut);
            else _safeTransfer(baseToken, receiver, baseOut);
        }
        emit ProRataBasketRedeemed(owner, receiver, shares, assetOut, baseOut);
        emit Withdraw(msg.sender, receiver, owner, assetOut, shares);
    }

    function _beforeDeposit() internal override {
        _crystallizeAlpha(true);
    }

    function _afterDeposit(uint256) internal override {
        if (hwmAlphaE18 == 0) {
            (uint256 baseVal, uint256 quoteVal, uint256 curPx) = _valuation();
            uint256 indexE18 = MizanAlphaMath.geometricBenchmarkIndex(initPx1e8, curPx);
            uint256 navPerShareE18 = _mulDiv(baseVal + quoteVal + VIRTUAL_ASSETS, WAD, totalSupply + VIRTUAL_SHARES);
            hwmAlphaE18 = _mulDiv(navPerShareE18, WAD, indexE18);
        }
    }

    function _beforeWithdraw(uint256 assets, uint256) internal override {
        uint256 idle = _tokenBalance(_asset);
        if (idle < assets) {
            uint256 need = assets - idle;
            (, uint256 fA, uint256 rA,,,) = _allBuckets();
            if (hook == address(0) || fA + rA < need) revert InsufficientAssetLiquidityUseProRata();
            IMizanOmnibusV3Hook(hook).withdrawOmnibus(_asset, need, payable(address(this)));
            if (_tokenBalance(_asset) < assets) revert InsufficientAssetLiquidityUseProRata();
        }
    }

    function _crystallizeAlpha(bool skipIfSkewed) internal returns (uint256 feeShares) {
        if (totalSupply == 0 || perfFeeBps == 0 || hwmAlphaE18 == 0) return 0;
        (uint256 baseVal, uint256 quoteVal, uint256 curPx) = _valuation();
        if (skipIfSkewed && MizanAlphaMath.computeInventorySkewBps(baseVal, quoteVal) > MizanAlphaMath.MAX_CRYSTALLIZE_SKEW_BPS) {
            return 0;
        }
        uint256 newHwm;
        (feeShares, newHwm) = MizanAlphaMath.computeAlphaHwmFeeShares(
            baseVal, quoteVal, totalSupply, VIRTUAL_SHARES, VIRTUAL_ASSETS, initPx1e8, curPx, hwmAlphaE18, perfFeeBps
        );
        if (feeShares > 0) {
            _mint(feeRecipient, feeShares);
            hwmAlphaE18 = newHwm;
            emit AlphaFeeCrystallized(feeRecipient, feeShares, newHwm);
        } else if (newHwm > hwmAlphaE18) {
            hwmAlphaE18 = newHwm;
        }
    }

    function _valuation() internal view returns (uint256 baseValQuote, uint256 quoteValQuote, uint256 curPx1e8) {
        (uint256 totalAsset, uint256 totalBase) = totalTokenBalances();
        curPx1e8 = currentPrice1e8();
        baseValQuote = MizanAlphaMath.valueBaseInQuoteUnits(totalBase, curPx1e8, baseDec, quoteDec);
        quoteValQuote = totalAsset;
    }

    function _allBuckets() internal view returns (uint256 iA, uint256 fA, uint256 rA, uint256 iB, uint256 fB, uint256 rB) {
        iA = _tokenBalance(_asset);
        iB = _tokenBalance(baseToken);
        if (hook != address(0)) {
            fA = IMizanOmnibusV3Hook(hook).vaultBalance(address(this), _asset);
            fB = IMizanOmnibusV3Hook(hook).vaultBalance(address(this), baseToken);
            if (poolId != bytes32(0)) {
                (address c0, uint256 a0, address c1, uint256 a1) = IMizanOmnibusV3Hook(hook).getVaultRestingAmounts(poolId);
                if (c0 == _asset) rA = a0;
                else if (c1 == _asset) rA = a1;
                if (c0 == baseToken) rB = a0;
                else if (c1 == baseToken) rB = a1;
            }
        }
    }

    function _tokenBalance(address tok) internal view returns (uint256) {
        return tok == address(0) ? address(this).balance : _erc20Balance(tok, address(this));
    }
}
