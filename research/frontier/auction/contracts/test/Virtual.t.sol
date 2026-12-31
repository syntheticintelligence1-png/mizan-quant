// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {Virtual} from "../libs/Virtual.sol";
import {SwapMath} from "../core/SwapMath.sol";
interface ArcFile { function readFileBinary(string calldata) external view returns (bytes memory); }
contract VirtualTest {
    ArcFile constant vm=ArcFile(address(uint160(uint256(keccak256("hevm cheat code")))));
    struct Row {uint160 s;uint160 edge;uint128 l;uint128 v;uint256 x;uint24 floor;uint24 fee;uint256 paid;}
    event log_named_uint(string name,uint256 value);
    function check(Row memory r,bool fixture) private {
        (uint160 end,,uint256 target,)=SwapMath.computeSwapStep(r.s,r.edge,r.v,-int256(r.x),r.floor);
        if (end>=r.edge || target==0) {require(!fixture);return;}
        (,,uint256 y,)=SwapMath.computeSwapStep(r.s,r.edge,r.l,-int256(r.x),r.floor);
        if (target>=y) {require(!fixture);return;}
        uint256 start=gasleft();
        uint24 g=Virtual.project(r.s,r.edge,r.l,r.v,r.x,r.floor,y);
        uint256 gasUsed=start-gasleft();
        (,,uint256 paid,)=SwapMath.computeSwapStep(r.s,r.edge,r.l,-int256(r.x),g);
        require(g>=r.floor && g<=50000 && paid>=target && paid<=y);
        if (fixture) {
            emit log_named_uint("virtual",gasUsed);
            require(g==r.fee && paid==r.paid && gasUsed<=3500);
        }
    }
    function test_vectors() public {
        Row[] memory a=abi.decode(vm.readFileBinary("./fixtures/virtual.bin"),(Row[]));
        require(a.length>0);
        for(uint i;i<a.length;i++) check(a[i],true);
    }
    function testFuzz_virtual(uint64 l,uint64 v,uint32 x,uint80 shift,uint16 fee) public {
        if(l<2 || x==0)return;
        uint160 s=(uint160(1)<<81)+shift;
        check(Row(s,s+s/1000,l,1+v%(l-1),x,50+fee%49950,0,0),false);
    }
}
