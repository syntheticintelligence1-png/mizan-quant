// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title ERC4626
/// @notice Self-contained Solidity 0.8.26 ERC-4626 + ERC-20 abstract contract designed for both
///         standalone deployments and EIP-1167 minimal proxy clones (zero per-vault immutables).
abstract contract ERC4626 {
    uint256 internal constant VIRTUAL_SHARES = 1e6;
    uint256 internal constant VIRTUAL_ASSETS = 1;

    // ── Regular Storage (EIP-1167 Clone-Safe) ──
    address internal _asset;
    string internal _name;
    string internal _symbol;
    uint8 internal _decimals;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    // ── Events ──
    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event Deposit(address indexed sender, address indexed owner, uint256 assets, uint256 shares);
    event Withdraw(
        address indexed sender,
        address indexed receiver,
        address indexed owner,
        uint256 assets,
        uint256 shares
    );

    // ── Errors ──
    error ZeroAddress();
    error ZeroAmount();
    error InsufficientAllowance();
    error InsufficientBalance();
    error TransferFailed();

    // ── Clone-Safe Initializer ──
    function _initERC4626(address asset_, string memory name_, string memory symbol_, uint8 decimalsOffset_)
        internal
    {
        if (asset_ == address(0)) revert ZeroAddress();
        _asset = asset_;
        _name = name_;
        _symbol = symbol_;
        _decimals = _readAssetDecimals(asset_) + decimalsOffset_;
    }

    // ── ERC-20 Metadata & Ledger ──
    function name() public view virtual returns (string memory) {
        return _name;
    }

    function symbol() public view virtual returns (string memory) {
        return _symbol;
    }

    function decimals() public view virtual returns (uint8) {
        return _decimals;
    }

    function approve(address spender, uint256 amount) public virtual returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) public virtual returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) public virtual returns (bool) {
        _spendAllowance(from, msg.sender, amount);
        _transfer(from, to, amount);
        return true;
    }

    // ── ERC-4626 Accounting Views ──
    function asset() public view virtual returns (address) {
        return _asset;
    }

    function totalAssets() public view virtual returns (uint256) {
        return _erc20Balance(_asset, address(this));
    }

    function convertToShares(uint256 assets) public view virtual returns (uint256) {
        return _mulDiv(assets, totalSupply + VIRTUAL_SHARES, totalAssets() + VIRTUAL_ASSETS);
    }

    function convertToAssets(uint256 shares) public view virtual returns (uint256) {
        return _mulDiv(shares, totalAssets() + VIRTUAL_ASSETS, totalSupply + VIRTUAL_SHARES);
    }

    function maxDeposit(address) public view virtual returns (uint256) {
        return type(uint256).max;
    }

    function maxMint(address) public view virtual returns (uint256) {
        return type(uint256).max;
    }

    function maxWithdraw(address owner) public view virtual returns (uint256) {
        return convertToAssets(balanceOf[owner]);
    }

    function maxRedeem(address owner) public view virtual returns (uint256) {
        return balanceOf[owner];
    }

    function previewDeposit(uint256 assets) public view virtual returns (uint256) {
        return convertToShares(assets);
    }

    function previewMint(uint256 shares) public view virtual returns (uint256) {
        return _mulDivUp(shares, totalAssets() + VIRTUAL_ASSETS, totalSupply + VIRTUAL_SHARES);
    }

    function previewWithdraw(uint256 assets) public view virtual returns (uint256) {
        return _mulDivUp(assets, totalSupply + VIRTUAL_SHARES, totalAssets() + VIRTUAL_ASSETS);
    }

    function previewRedeem(uint256 shares) public view virtual returns (uint256) {
        return convertToAssets(shares);
    }

    // ── ERC-4626 Deposit / Mint / Withdraw / Redeem ──
    function deposit(uint256 assets, address receiver) public virtual returns (uint256 shares) {
        if (assets == 0 || receiver == address(0)) revert ZeroAmount();
        _beforeDeposit();
        shares = previewDeposit(assets);
        if (shares == 0) revert ZeroAmount();
        _deposit(msg.sender, receiver, assets, shares);
    }

    function mint(uint256 shares, address receiver) public virtual returns (uint256 assets) {
        if (shares == 0 || receiver == address(0)) revert ZeroAmount();
        _beforeDeposit();
        assets = previewMint(shares);
        if (assets == 0) revert ZeroAmount();
        _deposit(msg.sender, receiver, assets, shares);
    }

    function withdraw(uint256 assets, address receiver, address owner) public virtual returns (uint256 shares) {
        if (assets == 0 || receiver == address(0)) revert ZeroAmount();
        shares = previewWithdraw(assets);
        if (shares == 0) revert ZeroAmount();
        _withdraw(msg.sender, receiver, owner, assets, shares);
    }

    function redeem(uint256 shares, address receiver, address owner) public virtual returns (uint256 assets) {
        if (shares == 0 || receiver == address(0)) revert ZeroAmount();
        assets = previewRedeem(shares);
        if (assets == 0) revert ZeroAmount();
        _withdraw(msg.sender, receiver, owner, assets, shares);
    }

    // ── Internal Hooks & Transfers ──
    function _beforeDeposit() internal virtual {}
    function _afterDeposit(uint256) internal virtual {}
    function _beforeWithdraw(uint256, uint256) internal virtual {}

    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal virtual {
        uint256 supplyBefore = totalSupply;
        _safeTransferFrom(_asset, caller, address(this), assets);
        _mint(receiver, shares);
        _afterDeposit(supplyBefore);
        emit Deposit(caller, receiver, assets, shares);
    }

    function _withdraw(address caller, address receiver, address owner, uint256 assets, uint256 shares)
        internal
        virtual
    {
        if (balanceOf[owner] < shares) revert InsufficientBalance();
        if (caller != owner) _spendAllowance(owner, caller, shares);
        _burn(owner, shares);
        _beforeWithdraw(assets, shares);
        _safeTransfer(_asset, receiver, assets);
        emit Withdraw(caller, receiver, owner, assets, shares);
    }

    function _transfer(address from, address to, uint256 amount) internal virtual {
        if (to == address(0)) revert ZeroAddress();
        if (balanceOf[from] < amount) revert InsufficientBalance();
        unchecked {
            balanceOf[from] -= amount;
            balanceOf[to] += amount;
        }
        emit Transfer(from, to, amount);
    }

    function _mint(address to, uint256 amount) internal virtual {
        totalSupply += amount;
        unchecked {
            balanceOf[to] += amount;
        }
        emit Transfer(address(0), to, amount);
    }

    function _burn(address from, uint256 amount) internal virtual {
        if (balanceOf[from] < amount) revert InsufficientBalance();
        unchecked {
            balanceOf[from] -= amount;
            totalSupply -= amount;
        }
        emit Transfer(from, address(0), amount);
    }

    function _spendAllowance(address owner, address spender, uint256 amount) internal virtual {
        uint256 allowed = allowance[owner][spender];
        if (allowed != type(uint256).max) {
            if (allowed < amount) revert InsufficientAllowance();
            unchecked {
                allowance[owner][spender] = allowed - amount;
            }
        }
    }

    function _readAssetDecimals(address token) internal view returns (uint8) {
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSignature("decimals()"));
        if (ok && ret.length >= 32) return abi.decode(ret, (uint8));
        return 18;
    }

    function _erc20Balance(address token, address account) internal view returns (uint256) {
        (bool ok, bytes memory ret) = token.staticcall(abi.encodeWithSignature("balanceOf(address)", account));
        if (!ok || ret.length < 32) return 0;
        return abi.decode(ret, (uint256));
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

    function _safeTransferETH(address to, uint256 amt) internal {
        bool ok;
        assembly ("memory-safe") {
            ok := call(gas(), to, amt, 0, 0, 0, 0)
        }
        if (!ok) revert TransferFailed();
    }

    function _safeApprove(address token, address spender, uint256 amt) internal {
        (bool ok0, ) = token.call(abi.encodeWithSelector(0x095ea7b3, spender, 0));
        ok0;
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0x095ea7b3, spender, amt));
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) revert TransferFailed();
    }

    function _mulDivUp(uint256 a, uint256 b, uint256 d) internal pure returns (uint256 z) {
        z = _mulDiv(a, b, d);
        assembly ("memory-safe") {
            if mulmod(a, b, d) {
                z := add(z, 1)
            }
        }
    }

    function _mulDiv(uint256 a, uint256 b, uint256 d) internal pure returns (uint256 result) {
        assembly ("memory-safe") {
            let prod0
            let prod1
            let mm := mulmod(a, b, not(0))
            prod0 := mul(a, b)
            prod1 := sub(sub(mm, prod0), lt(mm, prod0))
            if iszero(prod1) {
                if iszero(d) {
                    revert(0, 0)
                }
                result := div(prod0, d)
            }
            if prod1 {
                if iszero(gt(d, prod1)) {
                    revert(0, 0)
                }
                let remainder := mulmod(a, b, d)
                prod1 := sub(prod1, gt(remainder, prod0))
                prod0 := sub(prod0, remainder)
                let twos := and(sub(0, d), d)
                d := div(d, twos)
                prod0 := div(prod0, twos)
                twos := add(div(sub(0, twos), twos), 1)
                prod0 := or(prod0, mul(prod1, twos))
                let inv := xor(mul(3, d), 2)
                inv := mul(inv, sub(2, mul(d, inv)))
                inv := mul(inv, sub(2, mul(d, inv)))
                inv := mul(inv, sub(2, mul(d, inv)))
                inv := mul(inv, sub(2, mul(d, inv)))
                inv := mul(inv, sub(2, mul(d, inv)))
                inv := mul(inv, sub(2, mul(d, inv)))
                result := mul(prod0, inv)
            }
        }
    }
}
