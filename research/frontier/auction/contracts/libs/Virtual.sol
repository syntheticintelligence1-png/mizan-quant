// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {PrefixRent} from "./PrefixRent.sol";

/// Reopened USDC-in interval only. Caller checks the committed root, the
/// peak input, original floor and live output, then collectible dominance.
library Virtual {
    function project(uint160 s,uint160 edge,uint128 l,uint128 v,uint256 x,
                     uint24 f,uint256 y) internal pure returns(uint24) {
        if (s<1<<74 || s>=1<<84 || v==0 || v>=l || l>=1<<64 || x>=1<<48 ||
            y>=1<<64 || f<50 || f>=50000) return f;
        unchecked {
            uint256 d=((x*(1000000-f)/1000000)<<96)/v;
            uint256 end=s+d;
            if (end>=edge) return f;
            // v*d <= net*Q, so the numerator fits 240 bits.
            uint256 target=(uint256(v)*d<<96)/s/end;
            if (target==0 || target>=y) return f;
            return PrefixRent.project(s,l,x,y,f,uint64(y-target));
        }
    }
}
