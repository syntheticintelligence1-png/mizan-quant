// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {ArcDepth as I} from "../libs/ArcDepth.sol";
import {SwapMath as S} from "../core/SwapMath.sol";
interface FilesArea {function readFileBinary(string calldata) external view returns(bytes memory);}
contract AreaTest {
    FilesArea constant vm=FilesArea(address(uint160(uint256(keccak256("hevm cheat code")))));
    event log_named_uint(string name,uint256 value);
    struct Row {uint160 s; uint160 edge; uint128 l; uint256 x; uint24 floor; uint24 quote; uint256 v; uint64 gap;}
    function out(Row memory r,uint128 l,uint256 x,uint24 f) private pure returns(uint256){
        (uint160 z,,,)=S.computeSwapStep(r.s,r.edge,l,-int256(x),f);
        if(z==r.edge) return 0;
        (,,uint256 y,)=S.computeSwapStep(r.s,r.edge,l,-int256(x),f);
        return y;
    }
    function check(Row memory r,bool actual) private {
        uint256 start=gasleft();
        (uint256 v,uint64 gap)=I.solve(r.s,r.edge,r.l,r.x,r.floor,r.quote);
        uint256 g=start-gasleft();
        if(actual){
            emit log_named_uint("area",g);
            require(r.v==v && r.gap==gap);
        }
        if(v==0){ require(gap==0); return; }
        require(v<r.l);
        uint256 y=out(r,r.l,r.x,r.quote);
        require(y!=0 && out(r,uint128(v),r.x,r.floor)>=y);
        if(v>1) require(out(r,uint128(v-1),r.x,r.floor)<y);
        uint256 a=out(r,r.l,r.x/2,r.floor);
        uint256 b=out(r,uint128(v),r.x/2,r.floor);
        uint256 c=out(r,r.l,r.x,r.floor);
        uint256 d=out(r,uint128(v),r.x,r.floor);
        require(gap==(a>b && c>=d?(4*(a-b)+c-d)/6:0));
    }
    function test_Vectors() public {
        Row[] memory rows=abi.decode(vm.readFileBinary("./fixtures/area.bin"),(Row[]));
        require(rows.length>0);
        for(uint i;i<rows.length;i++)check(rows[i],true);
    }
    function testFuzz_inverse(uint64 l,uint64 x,uint80 shift,uint16 fee) public {
        uint160 s=(uint160(1)<<81)+shift;
        check(Row(s,s-s/1000,l,x,50,51+fee%49950,0,0),false);
    }
}
