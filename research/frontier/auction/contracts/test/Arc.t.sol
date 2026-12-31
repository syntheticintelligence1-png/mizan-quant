// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {Prism} from "../libs/Prism.sol";
import {SwapMath as S} from "../core/SwapMath.sol";
interface Files21 {function readFileBinary(string calldata) external view returns(bytes memory);}
contract ArcTest {
    Files21 constant vm=Files21(address(uint160(uint256(keccak256("hevm cheat code")))));
    event log_named_uint(string name,uint256 value);
    struct Example {uint160 root; uint160 edge; uint128 depth; uint256 x; uint24 fee; uint64 gap; uint24 want; uint256 out;}
    function swap(Example memory e,uint24 fee) private pure returns(uint256) {
        (uint160 next,uint256 net,uint256 y,uint256 cost)=S.computeSwapStep(e.root,e.edge,e.depth,-int256(e.x),fee);
        if(next<=e.edge) return 0;
        require(net+cost==e.x);
        return y;
    }
    function check(Example memory e,bool actual) private {
        uint256 y=swap(e,e.fee);
        if (y==0) {require(!actual); return;}
        uint256 start=gasleft();
        uint24 f=Prism.repair(e.root,e.depth,e.x,y,e.fee,e.gap);
        uint256 units=start-gasleft();
        uint256 paid=swap(e,f);
        require(f>=e.fee && f<=50000 && paid<=y && y-paid<=e.gap);
        if(actual) {
            require(f==e.want && paid==e.out);
            emit log_named_uint("repair",units);
        }
        if(y>e.gap && e.gap!=0 && f<50000)
            require(swap(e,f+1)<y-e.gap);
    }
    function testFuzz_repair(uint64 x,uint64 l,uint80 offset,uint24 f,uint32 gap) public {
        uint160 s=(uint160(1)<<81)+offset;
        if(x==0||l==0)return;
        check(Example(s,s/2,l,x,50+f%49951,gap,0,0),false);
    }
    function test_RepairVectors() public {
        Example[] memory a=abi.decode(vm.readFileBinary("./fixtures/arc.bin"),(Example[]));
        require(a.length>0);
        for(uint i;i<a.length;i++)check(a[i],true);
    }
}
