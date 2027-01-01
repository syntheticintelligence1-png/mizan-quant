// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {IPoolManagerV3H,PoolKey} from "../MizanOmnibusV3Hook.sol";

contract Claims {
    mapping(uint256 => uint256) public balance;
    uint256 public count;
    function mint(address to,uint256 id,uint256 amount) external {
        require(to==msg.sender && amount<=uint128(type(int128).max));
        balance[id]+=amount;
        count++;
    }
    function burn(address from,uint256 id,uint256 amount) external {
        require(from==msg.sender && amount<=uint128(type(int128).max));
        balance[id]-=amount;
        count++;
    }
}
contract StageTest {
    mapping(address => mapping(address => uint256)) vaultBalance;
    address immutable POOL_MANAGER=address(new Claims());
    error InsufficientOmnibusSide();
    address constant A=address(11);
    address constant B=address(22);
    address constant X=address(1);
    address constant Y=address(2);
    uint256 internal constant FLOW0 = 0x710b;
    uint256 internal constant FLOW1 = 0x710c;
    function _settlePair(address lpOwner, PoolKey memory key, int256 d) internal {
        // Both lanes belong to the same JIT frame. Issue one snapshot and one publish.
        int256 prior;
        assembly ("memory-safe") { prior := tload(FLOW0) }
        int256 x = _stage(prior >> 128, lpOwner, key.currency0, d >> 128);
        int256 y = _stage(int128(prior), lpOwner, key.currency1, int128(d));
        assembly ("memory-safe") {
            tstore(FLOW0, or(shl(128, x), and(y, 0xffffffffffffffffffffffffffffffff)))
        }
    }

    function _stage(int256 prior, address owner, address token, int256 delta) internal returns (int256) {
        if (delta == 0) return prior;
        if (delta == type(int128).min) revert InsufficientOmnibusSide();
        uint256 available = vaultBalance[owner][token];
        // delta is an int128 lane. Unsigned wrap must agree with its sign.
        unchecked {
            uint256 next = available + uint256(delta);
            if ((next < available) != (delta < 0)) revert InsufficientOmnibusSide();
            vaultBalance[owner][token] = next;
            int256 net = prior + delta;
            if (net != int128(net) || net == type(int128).min) {
                _convert(token, prior);
                net = delta;
            }
            return net;
        }
    }

    function _flush(PoolKey memory k) internal {
        int256 pair;
        assembly ("memory-safe") {
            pair := tload(FLOW0)
            tstore(FLOW0, 0)
        }
        _convert(k.currency0, pair >> 128);
        _convert(k.currency1, int128(pair));
    }

    function _convert(address token, int256 d) internal {
        unchecked {
            if (d != 0) _claim(token, uint256(d > 0 ? d : -d), d > 0);
        }
    }

    function _claim(address currency, uint256 amount, bool credit) internal {
        address pm = POOL_MANAGER;
        bytes4 selector = credit ? IPoolManagerV3H.mint.selector : IPoolManagerV3H.burn.selector;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, selector)
            mstore(add(ptr, 4), address())
            mstore(add(ptr, 36), and(currency, 0xffffffffffffffffffffffffffffffffffffffff))
            mstore(add(ptr, 68), amount)
            if iszero(extcodesize(pm)) { revert(0, 0) }
            if iszero(call(gas(), pm, 0, ptr, 100, 0, 0)) {
                returndatacopy(ptr, 0, returndatasize())
                revert(ptr, returndatasize())
            }
        }
    }


    function finish() private {
        _flush(PoolKey(X,Y,0x800000,10,address(this)));
        uint256 residual;
        assembly ("memory-safe") { residual:=or(tload(FLOW0),tload(FLOW1)) }
        require(residual==0);
    }
    function testFuzz_Prefix(int128[5] calldata xs,int128[5] calldata ys) public {
        uint256 a=1<<132;
        uint256 b=a;
        Claims pm=Claims(POOL_MANAGER);
        vaultBalance[A][X]=a;
        vaultBalance[A][Y]=b;
        vaultBalance[B][X]=7;
        for(uint i;i<64;++i){
            _claim(X,1<<126,true);
            _claim(Y,1<<126,true);
        }
        _claim(X,7,true);
        for(uint i;i<5;++i) {
            int256 x=xs[i]==type(int128).min?int256(0):xs[i];
            int256 y=ys[i]==type(int128).min?int256(0):ys[i];
            pair(x,y);
            a=uint256(int256(a)+x);
            b=uint256(int256(b)+y);
            require(vaultBalance[A][X]==a && vaultBalance[A][Y]==b);
        }
        finish();
        require(pm.balance(1)==a+7 && pm.balance(2)==b && vaultBalance[B][X]==7);
    }
    function pair(int256 x,int256 y) private {
        _settlePair(A, PoolKey(X,Y,0x800000,10,address(this)), (x<<128) | int256(uint256(uint128(int128(y)))));
    }
    function debit(int256 x) external { pair(x,0); }
    function test_UnderfundedPrefix() public {
        vaultBalance[B][X]=1 ether;
        try this.debit(-1) {revert("cross-tenant debit");} catch {}
        try this.debit(type(int128).min) {revert("unrepresentable");} catch {}
        vaultBalance[A][X]=type(uint256).max;
        try this.debit(1) {revert("overflow");} catch {}
        finish();
    }
    function test_Cancel() public {
        for(uint i;i<4;++i){
            pair(100,0);
            pair(-100,0);
            finish();
        }
        require(Claims(POOL_MANAGER).count()==0);
    }
}
