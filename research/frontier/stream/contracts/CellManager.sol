// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {PoolKey} from "./MizanV2Hook.sol";
import {MizanDynamicFeeHook} from "./MizanDynamicFeeHook.sol";
import {IPoolManagerSplit as PM,IERC20Split} from "./MizanSplitBookManager.sol";

/// Stream. Isolated native ETH / six-decimal token manager, one ten-tick interval.
/// An empty unlock carries no authority. The transient instruction authorizes exactly one callback.
contract CellManager {
    address immutable owner;
    PM immutable pm;
    MizanDynamicFeeHook immutable hook;
    address immutable usd;
    bytes32 public immutable poolId;
    address public keeper;
    bool public paused;
    uint88 public wall;
    uint256 constant ROOT = (1 << 84)-1;

    constructor(address o,address k,address p,MizanDynamicFeeHook h,PoolKey memory key) {
        require(o!=address(0) && o!=k && k!=address(0) && p.code.length!=0);
        require(key.currency0==address(0) && key.currency1.code.length!=0 && key.hooks==address(h)
            && key.tickSpacing==10 && key.fee==0x800000);
        owner=o;
        keeper=k;
        pm=PM(p);
        hook=h;
        usd=key.currency1;
        poolId=h.computePoolId(key);
    }
    receive() external payable {}
    function setKeeper(address k) external {
        require(msg.sender==owner && k!=address(0) && k!=owner);
        keeper=k;
    }
    function setPaused(bool p) external {
        require(msg.sender==owner);
        paused=p;
    }

    // Retain Relay's command ABI. Only validated single-spacing positions fit.
    function updateCell(uint256 w) external payable {
        require(!paused && (msg.sender==owner || msg.sender==keeper));
        uint256 s=uint112(w);
        uint256 l=uint80(w>>112);
        int24 tick=int24(uint24(w>>192));
        require(s>=1<<74 && s<=ROOT && l!=0 && l<=type(uint64).max && w>>241==10);
        require(tick>=-887272 && tick<=887262);
        (uint256 anchor,uint8 valid)=hook.readAnchorMedianPrice1e8(poolId,true);
        if (valid!=0 && anchor!=0) {
            // The two floors match the hook. Both products fit because s is at most 84 bits.
            uint256 px=((s*s>>96)*1e20)>>96;
            require((px>anchor ? px-anchor : anchor-px)*200<=anchor);
        }
        uint256 next=l | ((w>>192 & 0x1fffff)<<64) | ((w>>240 & 1)<<85);
        _run(uint256(wall) | (next<<86) | (s<<172));
        wall=uint88(next);
        hook.setRebalanceMode(poolId,uint24(w>>216));
    }

    function withdrawAll(address payable to) external {
        require(msg.sender==owner && to!=address(0));
        if (wall!=0) {
            // The 160-bit recipient and 86-bit live wall leave ten clear high bits.
            // Every accepted update sets at least one of those bits.
            _run(uint256(wall) | (uint256(uint160(address(to)))<<86));
            wall=0;
            try hook.setRebalanceMode(poolId,0) {} catch {}
        }
        // Return residual deposits, roll credits and unsolicited transfers.
        address token=usd;
        assembly ("memory-safe") {
            let p:=mload(0x40)
            mstore(p,shl(224,0x70a08231))
            mstore(add(p,4),address())
            if iszero(staticcall(gas(),token,p,36,0,32)) { revert(0,0) }
            if lt(returndatasize(),32) { revert(0,0) }
            let u:=mload(0)
            if u {
                mstore(p,shl(224,0xa9059cbb))
                mstore(add(p,4),and(to,0xffffffffffffffffffffffffffffffffffffffff))
                mstore(add(p,36),u)
                if iszero(call(gas(),token,0,p,68,0,32)) { revert(0,0) }
                if or(lt(returndatasize(),32),iszero(eq(mload(0),1))) { revert(0,0) }
            }
            if selfbalance() {
                if iszero(call(gas(),to,selfbalance(),0,0,0,0)) { revert(0,0) }
            }
        }
    }

    function _run(uint256 op) private {
        address manager=address(pm);
        assembly ("memory-safe") {
            let ptr:=mload(0x40)
            mstore(ptr, shl(224,0x48c89491)) // unlock(bytes)
            mstore(add(ptr,4),32)
            mstore(add(ptr,36),0)
            tstore(0,op)
            if iszero(call(gas(),manager,0,ptr,68,0,0)) { revert(0,0) }
            if tload(0) { revert(0,0) }
        }
    }

    function unlockCallback(bytes calldata) external returns(bytes memory) {
        address manager=address(pm);
        address token=usd;
        address feed=address(hook);
        bytes32 id=poolId;
        bytes4 slotSelector=MizanDynamicFeeHook.readPoolSlot0.selector;
        // Each PM operation contributes two signed int128 deltas. At most three
        // operations, so each widened accumulator stays strictly inside int256.
        assembly ("memory-safe") {
            function invoke(m,p,sel,n,v,ret) -> d {
                // The first argument is already in place, including all 20 address bytes.
                mstore(p,or(shl(224,sel),shr(32,mload(add(p,4)))))
                if iszero(call(gas(),m,v,p,n,0,ret)) { revert(0,0) }
                if lt(returndatasize(),ret) { revert(0,0) }
                d:=mload(0)
            }
            function leg(m,p,w,negative) -> d {
                let lo:=sar(235,shl(171,w))
                let size:=and(w,0xffffffffffffffff)
                if negative { size:=sub(0,size) }
                mstore(add(p,164),lo)
                mstore(add(p,196),add(lo,10))
                mstore(add(p,228),size)
                mstore(add(p,260),add(1,shr(85,w)))
                mstore(add(p,292),320)
                mstore(add(p,324),0)
                d:=invoke(m,p,0x5a6bcfda,356,0,64) // modifyLiquidity
            }
            function settle(m,p,t,d,dst) {
                if sgt(d,0) {
                    mstore(add(p,4),t)
                    mstore(add(p,36),dst)
                    mstore(add(p,68),d)
                    pop(invoke(m,p,0x0b0d9c09,100,0,0)) // take
                }
                if slt(d,0) {
                    let v:=sub(0,d)
                    if t {
                        mstore(add(p,4),t)
                        pop(invoke(m,p,0xa5841194,36,0,0)) // sync
                        mstore(add(p,4),m)
                        mstore(add(p,36),v)
                        let ok:=invoke(t,p,0xa9059cbb,68,0,32) // USDC transfer
                        if iszero(eq(ok,1)) { revert(0,0) }
                        v:=0
                    }
                    let paid:=invoke(m,p,0x11da60b4,4,v,32) // settle
                    if iszero(eq(paid,sub(0,d))) { revert(0,0) }
                }
            }
            if iszero(eq(caller(),manager)) { revert(0,0) }
            let op:=tload(0)
            if iszero(op) { revert(0,0) }
            tstore(0,0)
            // PoolKey is a common ABI prefix for both legs and the seam swap.
            let p:=mload(0x40)
            mstore(add(p,4),0)
            mstore(add(p,36),token)
            mstore(add(p,68),0x800000)
            mstore(add(p,100),10)
            mstore(add(p,132),feed)
            let x:=0
            let y:=0
            let prior:=and(op,0x3fffffffffffffffffffff)
            if prior {
                let d:=leg(manager,p,prior,1)
                x:=sar(128,d)
                y:=signextend(15,d)
            }
            let dst:=address()
            switch shr(246,op)
            case 0 { dst:=shr(86,op) }
            default {
                let root:=shr(172,op)
                let buf:=add(p,356)
                mstore(buf,slotSelector)
                mstore(add(buf,4),id)
                if iszero(staticcall(gas(),feed,buf,36,0,64)) { revert(0,0) }
                if lt(returndatasize(),64) { revert(0,0) }
                let cur:=mload(0)
                if iszero(eq(cur,root)) {
                    mstore(add(p,164),lt(root,cur))
                    mstore(add(p,196),not(0))
                    mstore(add(p,228),root)
                    mstore(add(p,260),288)
                    mstore(add(p,292),0)
                    let m:=invoke(manager,p,0xf3cd914c,324,0,32) // swap
                    x:=add(x,sar(128,m))
                    y:=add(y,signextend(15,m))
                }
                let d:=leg(manager,p,and(shr(86,op),0x3fffffffffffffffffffff),0)
                x:=add(x,sar(128,d))
                y:=add(y,signextend(15,d))
            }
            // Only pay ETH directly to recipients without code. Contract receivers
            // get one transfer after the lock closes, as in Pulse.
            settle(manager,p,token,y,dst)
            if or(selfbalance(), extcodesize(dst)) { dst:=address() }
            settle(manager,p,0,x,dst)
        }
        return "";
    }

}
