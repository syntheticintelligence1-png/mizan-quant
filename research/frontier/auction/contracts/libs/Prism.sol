// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {TicketMath as T} from "./TicketMath.sol";

/// Prequalified single-cell repair. The keeper computes the virtual depth
/// and quote gap before posting. The fee comes after all risk floors.
/// The caller supplies the original output at that fee, with no tick crossing.
library Prism {
    function repair(uint160 s,uint128 l,uint256 x,uint256 y,uint24 fee,uint64 gap)
        internal pure returns (uint24)
    {
        if (gap==0 || gap>=y || fee<50) return fee;
        return T.project(T.Quote(s,l,x,y,fee,50000,true),uint256(gap)*2,false);
    }
}
