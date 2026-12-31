// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {SwapMath} from "./core/SwapMath.sol";
import {FullMath} from "./core/FullMath.sol";

/// Base research. Caller first verifies eligibility, single step, zero protocol
/// fee, valid original quote and funded wall. No state, settlement or hook calls.
library ArcWall {
    struct Wall {
        uint160 start;
        uint160 edge;
        uint128 liquidity;
        uint256 gross;
        bool down;
    }
    uint256 constant Q96=1<<96;
    uint256 constant PIP_DENOM=1_000_000;

    function step(Wall memory w,uint24 fee) private pure returns(uint256 y,uint160 end) {
        (end,,y,)=SwapMath.computeSwapStep(w.start,w.edge,w.liquidity,-int256(w.gross),fee);
    }

    function select(Wall memory input,uint24 f,uint24 base,uint160 limit,uint160 refSp,uint256 maxDrift)
        internal pure returns(uint24,uint128)
    {
        // Copy to keep the caller's pre-mint book immutable.
        Wall memory w=Wall(input.start,input.edge,input.liquidity,input.gross,input.down);
        uint128 l=w.liquidity;
        uint256 x=w.gross;
        uint256 s=w.start;
        if (f<=base || f>=PIP_DENOM || x==0 || x>=1<<70 || l==0 || l>=1<<80 ||
            s>=1<<104 || s<1<<64 || w.edge>=1<<104 || w.edge<1<<64 || refSp==0 ||
            (w.down ? w.edge>=s : w.edge<=s)) return (f,l);
        (uint256 target,uint160 post)=step(w,f);
        if(target==0 || post==w.edge || (w.down ? post<=limit : post>=limit)) return (f,l);
        uint256 m=x*(PIP_DENOM-f)/PIP_DENOM;
        uint256 edge=w.down ? (w.edge>limit ? w.edge : limit) : (w.edge<limit ? w.edge : limit);
        // The continuous terminal root scales inversely with net input
        // descending and directly ascending at equal payout.
        uint256 bound=w.down ? (m*uint256(post)-1)/edge : (m*edge-1)/post;
        if(bound<=m) return (f,l);
        uint256 g=bound>=x ? base : PIP_DENOM-bound*PIP_DENOM/x;
        if(g<base) g=base;
        if(g>=f) return (f,l);
        uint256 n=x*(PIP_DENOM-g)/PIP_DENOM;
        if(n<=m) return (f,l);
        uint256 a=m*n*(w.down ? s : Q96);
        uint256 b=(n-m)*l*(w.down ? Q96 : s);
        uint256 v=FullMath.mulDivRoundingUp(l,a,a+b);
        if(v==0 || v>=l) return (f,l);
        w.liquidity=uint128(v);
        (uint256 paid,uint160 end)=step(w,uint24(g));
        uint256 diff=end>refSp ? end-refSp : refSp-end;
        if(paid!=target || (w.down ? end<=edge : end>=edge) ||
           diff*20000/refSp>maxDrift) return (f,l);
        return (uint24(g),uint128(v));
    }
}
