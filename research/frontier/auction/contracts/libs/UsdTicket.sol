// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// ETH-out single-interval specialization. Quote eligibility and prior output are caller inputs.
/// Out-of-domain calls return the posted fee. No pool reads or repricing of other directions.
library UsdTicket {
    function add(uint256 s, uint256 l, uint256 x, uint256 y, uint256 posted,
                 uint256 budget, bool own) internal pure returns (uint256 f) {
        // x<2^48, y,L<2^64, s<2^84 imply (L<<96)*s<2^244 and y*y*s<2^212.
        // next fits uint160 because the prior output was reached in one interval.
        assembly ("memory-safe") {
            f := posted
            let wide := or(or(shr(84,s),shr(48,x)),shr(64,or(y,l)))
            if and(iszero(wide),and(gt(y,1),lt(posted,50000))) {
                let a := shl(96,l)
                if own {
                    let rent := div(mul(mul(y,y),s),a)
                    if lt(rent,budget) { budget := rent }
                }
                let t := shr(1,budget)
                if iszero(lt(t,y)) { t := sub(y,1) }
                let used := mul(sub(y,t),s)
                if and(gt(a,used),and(gt(used,0),gt(t,0))) {
                    let next := add(1,div(sub(mul(a,s),1),sub(a,used)))
                    if iszero(shr(160,next)) {
                        let net := add(1,shr(96,sub(mul(l,sub(next,s)),1)))
                        if iszero(gt(net,x)) {
                            let ceiling := sub(999999,div(sub(mul(net,1000000),1),x))
                            if gt(ceiling,50000) { ceiling := 50000 }
                            if gt(ceiling,f) { f := ceiling }
                        }
                    }
                }
            }
        }
    }
}
