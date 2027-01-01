// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {Shard} from "./Shard.sol";
import {TicketMath as T} from "./TicketMath.sol";
import {UsdTicket} from "./UsdTicket.sol";

/// One eligible interior step with zero protocol fee and a prevalidated baseline.
/// Caller checks the historical size limit, risk, credit and collectible balances.
library Dividend {
    uint256 constant Q = 1 << 96;

    function budget(T.Quote memory w) internal pure returns (uint256) {
        uint256 s=w.start;
        uint256 l=w.liquidity;
        uint256 y=w.y;
        if (s<1<<74 || s>=1<<104 || l==0 || l>=1<<80 || y==0 || y>=1<<72 ||
            w.gross>=1<<70 || w.fee>=50000) return 0;
        unchecked {
            // y*y*s is below 2^248. All other products are narrower.
            uint256 n=w.gross*(1000000-w.fee)/1000000;
            if (n<2) return 0;
            uint256 h=w.down ? y*y*Q/(6*l*s) : y*y*s/(6*l*Q);
            uint256 e=w.down ? 2 : 2+(l*Q-1)/(s*s);
            uint256 loss=(h+n-1)/n+e;
            return h>loss ? h-loss : 0;
        }
    }

    function quote(T.Quote memory w,uint24 rate) internal pure returns(uint24,uint256) {
        uint256 t=budget(w);
        if (t!=0) {
            uint256 b=Shard.bound(w.start,w.liquidity,w.gross,w.y,w.fee,w.down);
            t+=b<t ? b : t;
        }
        if (t==0 || t>=w.y || rate==0 || w.fee>=w.cap || w.cap>50000) return (w.fee,t);
        // For y < 2^63 and L < 2^80, the descending numerator
        // (ceil(target*Q/L)*L)*Q < 2^255 + 2^176. The ascending
        // numerator fits when y < 2^62 and s < 2^97.
        if (w.y<1<<62 && w.start<1<<97) {
            uint256 s=w.start;
            uint256 l=w.liquidity;
            uint256 x=w.gross;
            uint256 y=w.y-t;
            uint256 n;
            bool down=w.down;
            assembly ("memory-safe") {
                switch down
                case 1 {
                    let d:=add(1,div(sub(shl(96,y),1),l))
                    n:=add(1,div(sub(shl(96,mul(l,d)),1),mul(s,sub(s,d))))
                }
                default {
                    let z:=mul(y,s)
                    let d:=add(1,div(sub(mul(z,s),1),sub(shl(96,l),z)))
                    n:=add(1,shr(96,sub(mul(l,d),1)))
                }
            }
            if (n==0 || n>x) return (w.fee,t);
            uint256 h=999999-(n*1000000-1)/x;
            uint256 stop=uint256(w.fee)+rate;
            if (h>stop) h=stop;
            if (h>w.cap) h=w.cap;
            return (h>w.fee ? uint24(h) : w.fee,t);
        }
        uint256 f;
        if (!w.down && w.start<1<<84 && w.liquidity<1<<64 && w.gross<1<<48 && w.y<1<<64) {
            f=UsdTicket.add(w.start,w.liquidity,w.gross,w.y,w.fee,t*2,false);
        } else {
            f=T.project(w,t*2,false);
        }
        uint256 limit=uint256(w.fee)+rate;
        if (f>limit) f=limit;
        return (f>w.cap ? w.cap : uint24(f),t);
    }
}
