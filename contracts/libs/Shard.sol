// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// Lower bound on the raw output advantage of any supported nonzero split
/// across three independent copies. Caller supplies an interior v4 quote y.
/// Inputs: 2^74 <= s < 2^104, 0 < L < 2^80, x < 2^70, y < 2^72, f <= 50000.
library Shard {
    function bound(uint256 s,uint256 l,uint256 x,uint256 y,uint256 f,bool down)
        internal pure returns(uint256 t)
    {
        assembly ("memory-safe") {
            let n:=div(mul(x,sub(1000000,f)),1000000)
            if gt(n,99) {
                let i
                let loss
                switch down
                case 1 {
                    i:=div(shl(96,mul(y,y)),mul(l,s))
                    // At most two net units disappears. Each descending leg
                    // rounds its end root up and its output down.
                    loss:=add(8,mul(2,shr(192,sub(mul(s,s),1))))
                }
                default {
                    i:=shr(96,div(mul(mul(y,y),s),l))
                    let square:=mul(s,s)
                    loss:=add(add(8,mul(2,div(sub(shl(192,1),1),square))),
                              mul(3,div(sub(shl(96,l),1),square)))
                }
                // floor(0.0776*i) minus ceil(8*(i+1)/n) and raw rounding loss.
                let gross:=div(mul(194,i),2500)
                loss:=add(loss,add(1,div(add(mul(8,i),7),n)))
                if gt(gross,loss) { t:=sub(gross,loss) }
            }
        }
    }
}
