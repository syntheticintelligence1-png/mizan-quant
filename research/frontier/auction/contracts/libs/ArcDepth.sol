// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MizanDynamicMath as Math} from "./MizanDynamicMath.sol";

/// ETH-in partial inventory repair only. The caller supplies the existing
/// full-lot scalar quote after risk checks. No new storage or keeper message.
library ArcDepth {
    uint256 private constant Q=1<<96;

    function output(uint256 s,uint256 l,uint256 n) private pure returns (uint256) {
        return l*(n*s*s/(l*Q+n*s))/Q;
    }

    function solve(uint256 s,uint256 e,uint256 l,uint256 x,uint256 floor,uint256 quoted)
        internal pure returns (uint256 depth,uint64 gap)
    {
        if (e==0 || e>=s || s>=1<<84 || l==0 || l>=1<<64 || x<2 || x>=1<<64 ||
            floor<50 || quoted<=floor || quoted>50000) return (0,0);
        unchecked {
            // x,s,s use fewer than 232 bits. Output is below L*s/Q < 2^52.
            uint256 m=x*(1000000-quoted)/1000000;
            if(m*s*e>=l*Q*(s-e)) return (0,0);
            uint256 y=output(s,l,m);
            uint256 n=x*(1000000-floor)/1000000;
            uint256 a=n*s*s;
            if (y==0 || a<=y*Q*Q) return (0,0);
            uint256 den=a-y*Q*Q;
            uint256 b=y*Q;
            uint256 c=n*s;
            // A real minimum above cap cannot be accepted.
            uint256 v=Math.mulDivSafe(b,c,den);
            if (v==0 || v>=l) return (0,0);
            if (mulmod(b,c,den)!=0) ++v;
            uint256 first=c*e/(Q*(s-e))+1;
            if (first>v) v=first;
            // A failed certificate simply keeps the incoming fee.
            for(uint256 i;i<16 && v<l;++i) {
                uint256 d=a/(v*Q+c);
                if(d==0) break;
                uint256 need=(b+d-1)/d;
                if(need<=v) {
                    uint256 half=(x/2)*(1000000-floor)/1000000;
                    uint256 live=output(s,l,half);
                    uint256 alt=output(s,v,half);
                    uint256 full=output(s,l,n);
                    uint256 reduced=output(s,v,n);
                    if (live<=alt || full<reduced) return (v,0);
                    return (v,uint64((4*(live-alt)+full-reduced)/6));
                }
                v=need;
            }
        }
        return (0,0);
    }
}
