// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {ArcWall as A} from "../ArcWall.sol";
import {SwapMath as S} from "../core/SwapMath.sol";

contract ArcWallTest {
    uint160 constant root=83290069058676223003182343270;
    function wall(bool down) private pure returns(A.Wall memory) {
        return A.Wall(root,down ? 83206824780837667432080327944 : 83373396618262533218885721949,
                      down ? 9422375077989227145493 : 10413282852320879521688,1 ether,down);
    }
    function check(A.Wall memory w,uint24 fee,uint24 floor) private pure returns(uint24 g,uint128 v) {
        uint128 l=w.liquidity;
        (g,v)=A.select(w,fee,floor,w.edge,root,200);
        require(w.liquidity==l && floor<=g && g<=fee && v>0 && v<=l);
        (uint160 old,,uint256 before,)=S.computeSwapStep(root,w.edge,l,-int256(w.gross),fee);
        (uint160 end,uint256 net,uint256 afterOut,uint256 cost)=S.computeSwapStep(root,w.edge,v,-int256(w.gross),g);
        require(before==afterOut);
        if(v<l) require(end!=w.edge && old!=w.edge && net+cost==w.gross);
    }
    function test_FourSimulations() public pure {
        (uint24 g,uint128 v)=check(wall(true),1795,700);
        require(g==908 && v==1050245424251321053663);
        (g,v)=check(wall(false),2355,1800);
        require(g==1800 && v==1466453983328031482313);
        (g,v)=check(wall(true),1745,600);
        require(g==858 && v==1050338870056668935921);
        (g,v)=check(wall(false),2357,1805);
        require(g==1805 && v==1473287375884866349942);
    }
    function testFuzz_Projection(bool down,uint64 gross,uint16 spread,uint16 base) public pure {
        A.Wall memory w=wall(down);
        w.gross=1+uint256(gross);
        check(w,uint24(base)+spread,base);
    }
}
