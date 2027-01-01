// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {MIP001Integration} from "./MIP001.t.sol";
interface Meter {
    struct Gas { uint64 limit; uint64 used; uint64 memoryCost; int64 refund; uint64 remaining; }
    function lastCallGas() external view returns(Gas memory);
}
contract Tender {
    mapping(address=>uint256) public balanceOf;
    mapping(address=>mapping(address=>uint256)) public allowance;
    bool short;
    function fund(address who,address spender,uint256 amt) external {
        balanceOf[who]=amt;
        allowance[who][spender]=amt;
    }
    function haircut() external { short=true; }
    function transferFrom(address from,address to,uint256 amt) external returns(bool){
        allowance[from][msg.sender]-=amt;
        move(from,to,amt);
        return true;
    }
    function transfer(address to,uint256 amt) external returns(bool){
        move(msg.sender,to,amt);
        return true;
    }
    function move(address from,address to,uint256 amt) private {
        balanceOf[from]-=amt;
        balanceOf[to]+=short ? amt-1 : amt;
    }
}
contract DepositTest is MIP001Integration {
    Tender coin;
    address constant vault=address(0xbabe);
    function setUp() public override {
        super.setUp();
        coin=new Tender();
        hook.setHalalToken(address(coin),true);
        hook.authorizeVault(vault,true);
        coin.fund(address(this),address(hook),20 ether);
        coin.fund(vault,address(hook),20 ether);
        hook.depositOmnibus(address(coin),2 ether);
    }
    function deposit(address who) private {
        bytes memory data=abi.encodeWithSelector(hook.depositOmnibus.selector,address(coin),1 ether);
        vm.prank(who);
        (bool ok,)=address(hook).call(data);
        require(ok);
        Meter.Gas memory g=Meter(address(vm)).lastCallGas();
        uint256 gross=21000+g.used;
        for(uint i;i<data.length;i++)gross+=data[i]==0?4:16;
        require(g.refund>=0);
        uint256 refund=uint64(g.refund);
        emit log_named_uint("gross",gross);
        emit log_named_uint("refund",refund);
        emit log_named_uint("net gas",gross-(refund<gross/5 ? refund : gross/5));
        require(coin.balanceOf(address(hook))==0 && coin.balanceOf(address(manager))==3 ether);
        require(manager.balanceOf(address(hook),uint160(address(coin)))==3 ether);
        require(hook.vaultBalance(who,address(coin))==(who==vault?1 ether:3 ether));
        require(coin.balanceOf(who)==coin.allowance(who,address(hook)));
    }
    function test_DepositTenant() public { deposit(vault); }
    function test_DepositOwner() public { deposit(address(this)); }
    function test_DepositShort() public {
        coin.haircut();
        vm.prank(vault);
        (bool ok,)=address(hook).call(abi.encodeWithSelector(hook.depositOmnibus.selector,address(coin),1 ether));
        require(!ok && hook.vaultBalance(vault,address(coin))==0);
        require(coin.balanceOf(vault)==20 ether && coin.allowance(vault,address(hook))==20 ether);
        require(coin.balanceOf(address(manager))==2 ether);
    }
}
