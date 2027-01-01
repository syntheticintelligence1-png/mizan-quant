// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {TicketMath as T} from "../libs/TicketMath.sol";
import {Dividend} from "../libs/Dividend.sol";
import {MizanDynamicMath as M} from "../libs/MizanDynamicMath.sol";

contract InverseTest {
    uint256 constant Q=1<<96;
    function testFuzz_Displacement(uint96 offset,uint80 depth,uint64 amount,uint16 f,bool down) external pure {
        amount >>= 3;
        uint160 root=uint160((1<<95)+uint256(offset));
        uint128 l=uint128(depth)+1;
        uint24 fee=uint24(50+f%49950);
        uint256 n=uint256(amount)*(1000000-fee)/1000000;
        uint256 a=uint256(l)<<96;
        uint256 y;
        if(down){
            uint256 denominator=a+n*root;
            uint256 next=M.mulDivSafe(a,root,denominator);
            if(mulmod(a,root,denominator)>0) ++next;
            y=uint256(l)*(root-next)/Q;
        } else {
            uint256 d=n*Q/l;
            if(d>1<<112) return;
            y=M.mulDivSafe(a,d,uint256(root)*(root+d));
        }
        if(y==0 || y>=1<<62) return;
        T.Quote memory w=T.Quote(root,l,amount,y,fee,50000,down);
        (uint24 g,uint256 t)=Dividend.quote(w,50000);
        if(t==0 || t>=y) require(g==fee);
        else require(g==T.project(w,t*2,false));
    }
}
