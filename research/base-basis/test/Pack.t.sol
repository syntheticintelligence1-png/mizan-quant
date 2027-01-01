// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
contract PackTest {
    uint256 constant TSLOT_JIT_STATE=0x7102;
    uint256 constant TSLOT_ANCHOR_SP=0x7103;
    function write(uint128 jitL,int24 matLo,int24 matHi,uint16 maxPost,uint160 refSp,address lpOwner) private {
        assembly ("memory-safe") {
            // Exactly 512 bits. The nonzero JIT liquidity itself is the active flag.
            // word A = L128 | lo24 | hi24 | drift16 | low64(root)
            // word B = high96(root) | owner160
            let state := or(and(jitL, 0xffffffffffffffffffffffffffffffff), shl(128, and(matLo, 0xffffff)))
            state := or(state, shl(152, and(matHi, 0xffffff)))
            state := or(state, shl(176, and(maxPost, 0xffff)))
            tstore(TSLOT_JIT_STATE, or(state, shl(192, refSp)))
            tstore(TSLOT_ANCHOR_SP, or(shl(96, lpOwner), shr(64, and(refSp, 0xffffffffffffffffffffffffffffffffffffffff))))
        }
    }
    function read() private returns (uint128 jitL,int24 matLo,int24 matHi,uint256 maxPostDrift,uint160 anchorSp,address lpOwner) {
        assembly ("memory-safe") {
            let st := tload(TSLOT_JIT_STATE)
            let aux := tload(TSLOT_ANCHOR_SP)
            jitL := and(st, 0xffffffffffffffffffffffffffffffff)
            matLo := signextend(2, shr(128, st))
            matHi := signextend(2, shr(152, st))
            maxPostDrift := and(shr(176, st), 0xffff)
            anchorSp := or(shr(192, st), shl(64, and(aux, 0xffffffffffffffffffffffff)))
            lpOwner := shr(96, aux)
            tstore(TSLOT_JIT_STATE, 0)
            tstore(TSLOT_ANCHOR_SP, 0)
        }
    }
    function testFuzz_Identity(uint128 l,int24 lo,int24 hi,uint16 drift,uint160 root,address owner) public {
        write(l,lo,hi,drift,root,owner);
        (uint128 a,int24 b,int24 c,uint256 d,uint160 e,address f)=read();
        require(a==l && b==lo && c==hi && d==drift && e==root && f==owner,"bits");
        (a,b,c,d,e,f)=read();
        require(a==0 && b==0 && c==0 && d==0 && e==0 && f==address(0),"clear");
    }
}
