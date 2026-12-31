// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PoolKey, SwapParams} from "../MizanV2Hook.sol";
import {IPoolManagerSplit, MizanSplitBookManager as Book} from "../MizanSplitBookManager.sol";
import {CellManager} from "../CellManager.sol";

interface VmCell {
    struct Gas { uint64 limit; uint64 used; uint64 memoryCost; int64 refund; uint64 remaining; }
    function lastCallGas() external view returns(Gas memory);
    function chainId(uint256) external;
    function deal(address,uint256) external;
    function etch(address,bytes calldata) external;
    function getCode(string calldata) external returns(bytes memory);
    function envOr(string calldata, bool) external returns(bool);
    function envOr(string calldata, uint256) external returns(uint256);
    function envOr(string calldata, string calldata) external returns(string memory);
    function readFileBinary(string calldata) external returns(bytes memory);
    function prank(address) external;
}
interface Core is IPoolManagerSplit {
    function initialize(PoolKey memory, uint160) external returns(int24);
    function extsload(bytes32) external view returns(bytes32);
}
contract Cash {
    mapping(address => uint256) public balanceOf;
    function mint(address to, uint256 amount) external {balanceOf[to] += amount;}
    function transfer(address to, uint256 amount) external returns(bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}
contract FixtureFeed {
    Core public core;
    uint256 public median;
    uint24 public fee;
    uint24 public mode;
    function init(Core c) external {core=c;}
    function set(uint256 m,uint24 f) external {median=m; fee=f;}
    function computePoolId(PoolKey calldata k) external pure returns(bytes32){return keccak256(abi.encode(k));}
    function readAnchorMedianPrice1e8(bytes32,bool) external view returns(uint256,uint8){return (median,3);}
    function readPoolSlot0(bytes32 id) public view returns(uint160,int24) {
        uint256 s=uint256(core.extsload(keccak256(abi.encode(id,uint256(6)))));
        return (uint160(s), int24(uint24(s>>160)));
    }
    function slot3Oracle(bytes32) external pure returns(uint256){return 0;}
    function setRebalanceMode(bytes32,uint24 m) external {mode=m;}
    function beforeSwap(address,PoolKey calldata,SwapParams calldata,bytes calldata)
        external view returns(bytes4,int256,uint24) {
        return (this.beforeSwap.selector,0,fee | 0x400000);
    }
}
contract CellTest {
    VmCell constant vm=VmCell(address(uint160(uint256(keccak256("hevm cheat code")))));
    FixtureFeed constant feed=FixtureFeed(address(0x10080));
    address payable constant receiver=payable(address(0xCAFE));
    Core core;
    PoolKey key;
    Cash cash;
    Book book;
    bool fast;
    // Reserve address models a separately held, funded keeper wallet.
    address constant reserve = address(0xABCD);
    uint256 due;
    uint256 tail;
    struct Step {
        uint256 word; uint160 root; int24 lo; int24 hi; uint128 size; bool ask;
        uint256 median; uint24 fee; int256 fill0; int256 fill1;
        uint256 eth; uint256 usdc; uint160 end;
    }
    Step pending;
    bytes payload;
    event log_named_uint(string key,uint256 value);

    receive() external payable {}
    function deploy(string memory artifact,bytes memory args) private returns(address a){
        bytes memory code=abi.encodePacked(vm.getCode(artifact),args);
        assembly ("memory-safe") { a:=create(0,add(code,32),mload(code)) }
        require(a!=address(0),"create");
    }
    function setUp() public {
        vm.chainId(1);
        fast=vm.envOr("CELL_FAST",true);
        string memory path=vm.envOr("CELL_FIXTURE",string("./fixtures/10-won-new.bin"));
        (uint256 eth,uint256 usdc,Step[] memory rows)=abi.decode(vm.readFileBinary(path),(uint256,uint256,Step[]));
        core=Core(deploy("./fixtures/PoolManager.json",abi.encode(address(this))));
        vm.etch(address(feed),type(FixtureFeed).runtimeCode);
        feed.init(core);
        cash=new Cash();
        key=PoolKey(address(0),address(cash),0x800000,10,address(feed));
        core.initialize(key,rows[0].root);
        book=Book(payable(deploy(fast ? "CellManager.sol:CellManager" : "MizanSplitBookManager.sol:MizanSplitBookManager",
            abi.encode(address(this),address(0xABCD),core,feed,key))));
        uint256 heldETH;
        uint256 heldUSD;
        if(vm.envOr("STREAM_CAPITAL",false)) {
            (heldETH,heldUSD,tail)=abi.decode(vm.readFileBinary(string.concat(path,".capital.bin")),
                (uint256,uint256,uint256));
        }
        vm.deal(reserve,heldETH);
        cash.mint(reserve,heldUSD);
        vm.deal(address(book),eth-heldETH);
        cash.mint(address(book),usdc-heldUSD);
        vm.deal(address(this),100 ether);
        cash.mint(address(this),100000000000);
        uint256 target=vm.envOr("CELL_INDEX",uint256(0));
        for(uint256 i=0;i<rows.length;i++){
            Step memory s=rows[i];
            feed.set(s.median,s.fee);
            if(s.word!=0 || i+1==rows.length){
                bytes memory p=s.word==0 ? abi.encodeCall(Book.withdrawAll,(receiver)) : encode(s);
                // This fixture admits at most one roll after initial funding.
                due=(i!=0 && s.word!=0) ? tail : 0;
                if(target==0){pending=s; payload=p; return;}
                target--;
                runCall(p);
                checkBook(s);
            }
            execute(s);
        }
        revert("missing index");
    }
    function encode(Step memory s) private view returns(bytes memory){
        if(fast) return abi.encodeCall(CellManager.updateCell,(s.word));
        if(s.ask) return abi.encodeCall(Book.updateDualBook,(s.root,0,0,0,s.lo,s.hi,s.size,0,0));
        return abi.encodeCall(Book.updateDualBook,(s.root,s.lo,s.hi,s.size,0,0,0,0,0));
    }
    function runCall(bytes memory p) private {
        if (due!=0) vm.prank(reserve);
        (bool ok,bytes memory err)=address(book).call{value:due}(p);
        if(!ok) assembly ("memory-safe") {revert(add(err,32),mload(err))}
    }
    function checkBook(Step memory s) private view {
        uint256 packed=CellManager(payable(address(book))).wall();
        require(uint64(packed)==s.size && s.hi==s.lo+10);
        require((packed>>85)==(s.ask?1:0));
        require((packed>>64 & 0x1fffff)==(uint24(s.lo)&0x1fffff));
        (uint160 root,)=feed.readPoolSlot0(book.poolId());
        require(root==s.root,"seam");
    }
    function test_Operation() public {
        bytes memory p=payload;
        address manager=address(book);
        uint256 value=due;
        if (value!=0) vm.prank(reserve);
        uint256 start=gasleft();
        (bool success,bytes memory err)=manager.call{value:value}(p);
        uint256 used=start-gasleft();
        if(!success) assembly ("memory-safe") {revert(add(err,32),mload(err))}
        VmCell.Gas memory report=vm.lastCallGas();
        require(report.refund>=0 && report.used>0 && report.used<=used,"meter");
        emit log_named_uint("call",report.used);
        emit log_named_uint("refund",uint64(report.refund));
        uint256 data;
        for(uint256 i=0;i<p.length;i++) data+=p[i]==0?4:16;
        emit log_named_uint("data",data);
        Step memory s=pending;
        if(s.word!=0){
            checkBook(s);
            execute(s);
            book.withdrawAll(receiver);
        }
        require(receiver.balance+reserve.balance==s.eth,"ETH exit");
        require(cash.balanceOf(receiver)+cash.balanceOf(reserve)==s.usdc,"USD exit");
        require(address(book).balance==0 && cash.balanceOf(address(book))==0,"stranded");
        require(CellManager(payable(address(book))).wall()==0,"open");
    }
    function execute(Step memory s) private {
        if(s.fill0!=0 || s.fill1!=0) core.unlock(abi.encode(s.fill0,s.fill1));
        (uint160 root,)=feed.readPoolSlot0(book.poolId());
        require(root==s.end,"wrong price");
    }
    function unlockCallback(bytes calldata data) external returns(bytes memory){
        require(msg.sender==address(core));
        (int256 x,int256 y)=abi.decode(data,(int256,int256));
        bool down=x>0;
        int256 d=core.swap(key,SwapParams(down,down?-x:-y,
            down?4295128740:1461446703485210103287273052203988822378723970341),"");
        require(int128(d>>128)==-x && int128(d)==-y,"delta");
        if(down){
            core.settle{value:uint256(x)}();
            core.take(address(cash),address(this),uint256(-y));
        } else {
            core.sync(address(cash));
            cash.transfer(address(core),uint256(y));
            core.settle();
            core.take(address(0),address(this),uint256(-x));
        }
        return "";
    }
    /// forge-config: default.fuzz.runs = 256
    function test_FuzzFlip(uint48 liquidity, uint24 mode, bool ask, uint8 n) public {
        if (!fast || pending.word==0) return;
        Step memory s=pending;
        s.ask=ask;
        s.size=uint128(liquidity)+1;
        s.hi=s.lo+10; mode^=uint24(n);
        uint256 w=uint256(s.root) | (uint256(s.size)<<112) | (uint256(uint24(s.lo))<<192)
            | (uint256(mode)<<216) | (uint256(uint24(s.hi-s.lo))<<241);
        for (uint256 i=0;i<2;++i){
            s.word=w | (s.ask?uint256(1)<<240:0);
            runCall(encode(s));
            checkBook(s);
            require(feed.mode()==mode);
            s.ask=!s.ask;
        }
        book.withdrawAll(receiver);
        require(CellManager(payable(address(book))).wall()==0);
    }
    function test_Guards() public {
        if(!fast || pending.word==0) return;
        CellManager c=CellManager(payable(address(book)));
        uint256 w=pending.word;
        reject(w & ~uint256(type(uint112).max));
        reject(w & ~(uint256(type(uint80).max)<<112));
        reject(w & ((uint256(1)<<241)-1));
        reject(w ^ (uint256(1)<<192));
        feed.set(pending.median*2,0);
        reject(w);
        feed.set(pending.median,0);
        book.setPaused(true);
        reject(w);
        book.setPaused(false);
        vm.prank(address(0x7777));
        reject(w);
        (bool ok,)=address(c).call(abi.encodeCall(CellManager.unlockCallback,(abi.encode(w))));
        require(!ok);
        vm.prank(address(0xABCD));
        c.updateCell(w | (uint256(0x123456)<<216));
        require(feed.mode()==0x123456);
        checkBook(pending);
    }
    function reject(uint256 w) private {
        (bool ok,)=address(book).call(abi.encodeCall(CellManager.updateCell,(w)));
        require(!ok,"unexpected success");
    }


    function test_Unrepresentable() public {
        uint w=pending.word;
        reject(w|(uint256(1)<<84));
        reject(w|(uint256(1)<<176));
        reject(w+(uint256(10)<<241));
        vm.prank(address(core));
        (bool ok,)=address(book).call(abi.encodeCall(CellManager.unlockCallback,(bytes(""))));
        require(!ok);
    }
    function test_Control() public {
        CellManager c=CellManager(payable(address(book)));
        c.updateCell(pending.word);
        uint88 w=c.wall();
        c.setKeeper(address(0x1234));
        c.setPaused(true);
        require(c.wall()==w && c.paused() && c.keeper()==address(0x1234));
        vm.prank(address(0x1234));
        reject(pending.word);
        c.setPaused(false);
        vm.prank(address(0xABCD));
        reject(pending.word);
        // Redeploying the exact same maximum wall can cost a micro-unit of mint dust.
        cash.mint(address(c),1);
        vm.deal(address(c),address(c).balance+1);
        vm.prank(address(0x1234));
        c.updateCell(pending.word);
        require(c.wall()==w);
        vm.prank(address(0x1234));
        (bool ok,)=address(book).call(abi.encodeCall(Book.withdrawAll,(receiver)));
        require(!ok);
        c.setPaused(true);
        c.withdrawAll(receiver);
        require(c.wall()==0 && c.paused());
    }
    function test_TooSmallRoot() public {
        // Use a disabled median to ensure the wire format rejects the ambiguous root.
        feed.set(0,0);
        reject((pending.word & ~uint256(type(uint112).max)) | ((1<<74)-1));
    }

    function test_DestinationAndRollback() public {
        runCall(encode(pending));
        execute(pending);
        uint88 live=CellManager(payable(address(book))).wall();
        // Contract unable to receive native ETH must leave the original position intact.
        (bool ok,)=address(book).call(abi.encodeCall(Book.withdrawAll,(payable(address(cash)))));
        require(!ok && live!=0 && CellManager(payable(address(book))).wall()==live);
        require(cash.balanceOf(address(cash))==0);
        uint256 beforeETH=address(this).balance;
        uint256 beforeUSD=cash.balanceOf(address(this));
        book.withdrawAll(payable(address(this)));
        require(address(this).balance-beforeETH==pending.eth);
        require(cash.balanceOf(address(this))-beforeUSD==pending.usdc);
    }

    function test_UpperRecipient() public {
        runCall(encode(pending));
        execute(pending);
        address payable dst=payable(address(type(uint160).max));
        book.withdrawAll(dst);
        require(dst.balance==pending.eth && cash.balanceOf(dst)==pending.usdc);
    }

    function test_NoSlack() public {
        CellManager cell=CellManager(payable(address(book)));
        uint256 e=address(cell).balance;
        vm.deal(address(cell),0);
        reject(pending.word);
        require(cell.wall()==0);
        cell.updateCell{value:e}(pending.word);
        execute(pending);
        book.withdrawAll(receiver);
        require(receiver.balance==pending.eth && cash.balanceOf(receiver)==pending.usdc);
    }
}
