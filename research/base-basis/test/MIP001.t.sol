// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MizanOmnibusV3Hook as Hook, IPoolManagerV3H as Manager, PoolKey, SwapParams}
    from "../MizanOmnibusV3Hook.sol";

interface LocalVm001 {
    function prank(address) external;
    function chainId(uint256) external;
    function etch(address, bytes calldata) external;
    function getCode(string calldata) external returns (bytes memory);
    function envOr(string calldata, bool) external returns (bool);
    function recordLogs() external;
    struct Log { bytes32[] topics; bytes data; address emitter; }
    function getRecordedLogs() external returns (Log[] memory);
}

contract MockCoin001 {
    mapping(address => uint256) public balanceOf;
    function mint(address who, uint256 qty) external { balanceOf[who] += qty; }
    function transfer(address to, uint256 qty) external returns (bool) {
        return transferFrom(msg.sender, to, qty);
    }
    function transferFrom(address from, address to, uint256 qty) public returns (bool) {
        balanceOf[from] -= qty;
        balanceOf[to] += qty;
        return true;
    }
}

contract MockSpot001 {
    function slot0() external pure returns (uint160, int24, uint16, uint16, uint16, uint8, bool) {
        return (83290069058676223003182343270, 1000, 0, 2, 2, 0, true);
    }
    function observe(uint32[] calldata ago) external pure returns (int56[] memory c, uint160[] memory l) {
        c = new int56[](2);
        l = new uint160[](2);
        c[1] = 1000 * int56(uint56(ago[0]));
    }
}

interface LocalProtocol001 {
    function setProtocolFeeController(address) external;
    function setProtocolFee(PoolKey memory key, uint24 fee) external;
}

// Fresh in-memory EVM only. The manager artifact is the published v4-core package.
// The two ERC20s and the 36-second spot/TWAP feed are synthetic.
contract MIP001Integration {
    LocalVm001 constant vm = LocalVm001(address(uint160(uint256(keccak256("hevm cheat code")))));
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant AERO = 0x940181a94A35A4569E4529A3CDfB74e38FD98631;
    address constant TAO = 0xf3081494B87e8D5fb7960f066E931D1D0e6E3d67;
    address constant A = 0x3d5D143381916280ff91407FeBEB52f2b60f33Cf;
    address constant T = 0x82dD34C6631C286cDD1dB16f2c232f60E402Dd5A;
    bytes32 constant SWAP = keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");
    Manager manager;
    Hook hook;
    bool baseline;
    event log_named_uint(string key, uint256 val);

    function setUp() public virtual {
        vm.chainId(8453);
        baseline = vm.envOr("MIP001_BASELINE", false);
        bytes memory code = abi.encodePacked(vm.getCode("./fixtures/PoolManager.json"), abi.encode(address(this)));
        address m;
        assembly ("memory-safe") { m := create(0, add(code, 32), mload(code)) }
        require(m != address(0));
        manager = Manager(m);
        code = abi.encodePacked(vm.getCode("MizanOmnibusV3Hook.sol:MizanOmnibusV3Hook"),
                                abi.encode(m, address(this), address(1234)));
        bytes32 h = keccak256(code);
        for (uint256 i; i < 500_000; ++i) {
            uint160 addr = uint160(uint256(keccak256(abi.encodePacked(hex"ff", address(this), i, h))));
            if ((addr & 0x3fff) == 0x28c0) {
                address target;
                assembly ("memory-safe") { target := create2(0, add(code, 32), mload(code), i) }
                require(target != address(0) && target.code.length <= 24576, "hook size");
                hook = Hook(payable(target));
                break;
            }
        }
        require(address(hook) != address(0));
        vm.etch(A, type(MockSpot001).runtimeCode);
        vm.etch(T, type(MockSpot001).runtimeCode);
        for (uint256 i; i < 3; ++i) {
            address coin = i == 0 ? WETH : i == 1 ? AERO : TAO;
            vm.etch(coin, type(MockCoin001).runtimeCode);
            MockCoin001(coin).mint(address(this), 100 ether);
            hook.depositOmnibus(coin, 10 ether);
        }
    }

    function open(bool tao) internal returns (PoolKey memory key) {
        return openWidth(tao,20);
    }
    function openWidth(bool tao,int24 width) internal returns(PoolKey memory key) {
        key = PoolKey(WETH, tao ? TAO : AERO, 0x800000, 10, address(hook));
        Hook.OmnibusV3Config memory c;
        c.v3Anchor = tao ? T : A;
        c.twapWindowSec = 36;
        c.halfWidthTicks = width;
        c.acqFeePips = 1800;
        c.recycleFeePips = tao ? 600 : 700;
        c.sizeConvexKPips = 1200;
        c.overshootFeePips = 4200;
        c.maxFeePips = 50000;
        c.haircutBps = 9900;
        c.maxAnchorDivBps = 200;
        c.maxPostDriftBps = 200;
        c.maxSpokeAcquireRaw = tao ? 15 ether : 500 ether;
        c.restingHubSeedRaw = 0.01 ether;
        hook.registerPool(key, c);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(manager));
        (PoolKey memory k, SwapParams memory p) = abi.decode(data, (PoolKey, SwapParams));
        int256 d = manager.swap(k, p, "");
        int128 a = int128(d >> 128);
        int128 b = int128(d);
        for (uint256 i; i < 2; ++i) {
            address t = i == 0 ? k.currency0 : k.currency1;
            int128 v = i == 0 ? a : b;
            if (v < 0) {
                manager.sync(t);
                MockCoin001(t).transfer(address(manager), uint128(-v));
                require(manager.settle() == uint128(-v));
            } else if (v > 0) manager.take(t, address(this), uint128(v));
        }
        return abi.encode(a, b);
    }

    function trade(PoolKey memory k, bool down, int256 amount) internal returns (uint24 fee, uint256 out) {
        return tradeLimit(k,down,amount,down ? 4295128740 : 1461446703485210103287273052203988822378723970341);
    }
    function tradeLimit(PoolKey memory k,bool down,int256 amount,uint160 limit) internal returns(uint24 fee,uint256 out) {
        bytes memory data=abi.encode(k,SwapParams(down,amount,limit));
        vm.recordLogs();
        uint256 start = gasleft();
        bytes memory r = manager.unlock(data);
        uint256 used = start - gasleft();
        LocalVm001.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            LocalVm001.Log memory item = logs[i];
            if (item.emitter == address(manager) && item.topics.length == 3 &&
                item.topics[0] == keccak256("ModifyLiquidity(bytes32,address,int24,int24,int256,bytes32)")) {
                (int24 lo,int24 hi,int256 change,bytes32 salt)=abi.decode(item.data,(int24,int24,int256,bytes32));
                if (salt==bytes32(uint256(2)) && change>0) {
                    emit log_named_uint("wall",uint256(change));
                    emit log_named_uint("width",uint256(uint24(hi-lo)));
                }
            }
            if (item.emitter == address(manager) && item.topics.length == 3 && item.topics[0] == SWAP
                && item.topics[2] == bytes32(uint256(uint160(address(this))))) {
                (,,,,,fee) = abi.decode(item.data, (int128,int128,uint160,uint128,int24,uint24));
                found = true;
            }
        }
        require(found, "missing user swap");
        (int128 a, int128 b) = abi.decode(r, (int128, int128));
        require(down ? (a < 0 && b > 0) : (a > 0 && b < 0));
        out = uint128(down ? b : a);
        if (amount < 0) require(int256(down ? a : b) == amount, "partial");
        else require(out == uint256(amount));
        emit log_named_uint("unlock gas", used);
        emit log_named_uint("fee pips", fee);
        emit log_named_uint("output", out);
        for (uint256 i; i < 2; ++i) {
            address coin = i == 0 ? k.currency0 : k.currency1;
            require(manager.balanceOf(address(hook), uint160(coin)) == hook.vaultBalance(address(this), coin));
            require(MockCoin001(coin).balanceOf(address(this)) + MockCoin001(coin).balanceOf(address(manager))
                == 100 ether, "token conservation");
        }
    }

    function test_AnchorAddresses() public pure {
        address factory = 0x33128a8fC17869897dcE68Ed026d694621f6FDfD;
        bytes32 initHash = 0xe34f199b19b2b4f47f68442619d555527d244f78a3297ea89325f843f87b8b54;
        for (uint256 i; i < 2; ++i) {
            address token = i == 0 ? AERO : TAO;
            require(WETH < token);
            bytes32 salt = keccak256(abi.encode(WETH, token, uint24(3000)));
            bytes32 digest = keccak256(abi.encodePacked(hex"ff", factory, salt, initHash));
            require(address(uint160(uint256(digest))) == (i == 0 ? A : T));
        }
    }
    function cashOut(PoolKey memory k, bool down, uint256 y) internal {
        redeem(k,down,y,1 ether);
    }
    function test_SmallAeroDown() public { small(false,true); }
    function test_SmallAeroUp() public { small(false,false); }
    function test_SmallTaoDown() public { small(true,true); }
    function test_SmallTaoUp() public { small(true,false); }
    function test_LimitAeroDown() public { limited(false,true); }
    function test_LimitAeroUp() public { limited(false,false); }
    function test_LimitTaoDown() public { limited(true,true); }
    function test_LimitTaoUp() public { limited(true,false); }
    function test_MidAeroDown() public { middle(false,true,false); }
    function test_ExactAeroDown() public { middle(false,true,true); }
    function test_MidAeroUp() public { middle(false,false,false); }
    function test_ExactAeroUp() public { middle(false,false,true); }
    function test_MidTaoDown() public { middle(true,true,false); }
    function test_ExactTaoDown() public { middle(true,true,true); }
    function test_MidTaoUp() public { middle(true,false,false); }
    function test_ExactTaoUp() public { middle(true,false,true); }
    function middle(bool tao,bool down,bool exact) internal {
        PoolKey memory k=openWidth(tao,40);
        uint160 limit=exact ? (down ? 83248436514742674201615946657 : 83331722423045409318760427019)
                            : (down ? 83227628047186843297371715242 : 83352556916147006940943967857);
        (,uint256 out)=tradeLimit(k,down,-0.1 ether,limit);
        redeem(k,down,out,0.1 ether);
    }
    function limited(bool tao,bool down) internal {
        PoolKey memory k=open(tao);
        // Price limit exactly halfway to the next usable tick (995 or 1005).
        uint160 limit=down ? 83269250184805559332822899144 : 83310893137655714730351084373;
        (,uint256 out)=tradeLimit(k,down,-0.1 ether,limit);
        redeem(k,down,out,0.1 ether);
    }
    function small(bool tao,bool down) internal {
        PoolKey memory k=open(tao);
        (,uint256 out)=trade(k,down,-0.1 ether);
        redeem(k,down,out,0.1 ether);
    }
    function redeem(PoolKey memory k, bool down, uint256 y,uint256 amount) internal {
        address receiver = address(0x9001);
        uint256 start = gasleft();
        (uint256 a, uint256 b) = hook.withdrawAllVaultLiquidity(hook.computePoolId(k), payable(receiver));
        emit log_named_uint("exit gas", start-gasleft());
        require(a == MockCoin001(k.currency0).balanceOf(receiver));
        require(b == MockCoin001(k.currency1).balanceOf(receiver));
        uint256 expected0 = down ? 10 ether + amount : 10 ether - y;
        uint256 expected1 = down ? 10 ether - y : 10 ether + amount;
        for (uint256 i; i < 2; ++i) {
            address t = i == 0 ? k.currency0 : k.currency1;
            require(hook.vaultBalance(address(this), t) == 0);
            require(manager.balanceOf(address(hook), uint160(t)) == 0);
            uint256 dust = MockCoin001(t).balanceOf(address(manager));
            require(dust <= 5 && (i == 0 ? a : b) + dust == (i == 0 ? expected0 : expected1));
        }
        emit log_named_uint("withdrawn token0", a);
        emit log_named_uint("withdrawn token1", b);
    }

    // Fee and payout derived independently from the archived Arc wall in compare29.py.
    function test_AeroDown() public {
        PoolKey memory k = open(false);
        (uint24 f, uint256 y) = trade(k, true, -1 ether);
        require(f == 1152);
        require(y == (baseline ? 1104268658167417687 : 1102789649844837107));
        cashOut(k, true, y);
    }
    function test_AeroUp() public {
        PoolKey memory k = open(false);
        (uint24 f, uint256 y) = trade(k, false, -1 ether);
        require(f == 1957);
        require(y == (baseline ? 903130875802364146 : 902486903657282117));
        cashOut(k, false, y);
    }
    function test_TaoDown() public {
        PoolKey memory k = open(true);
        (uint24 f, uint256 y) = trade(k, true, -1 ether);
        require(f == 1102);
        require(y == (baseline ? 1104379150065837988 : 1102844895786926362));
        cashOut(k, true, y);
    }
    function test_TaoUp() public {
        PoolKey memory k = open(true);
        (uint24 f, uint256 y) = trade(k, false, -1 ether);
        require(f == 1962);
        require(y == (baseline ? 903126352417606141 : 902485093450728288));
        cashOut(k, false, y);
    }
    function test_ExactOut() public {
        (uint24 f,) = trade(open(false), true, 1 ether);
        require(f == 700);
    }
    function test_ProtocolBypass() public {
        PoolKey memory k = open(false);
        LocalProtocol001(address(manager)).setProtocolFeeController(address(this));
        LocalProtocol001(address(manager)).setProtocolFee(k, 100);
        (uint24 f,) = trade(k, true, -1 ether);
        require(f == 800);
    }
    function test_OtherChain() public {
        PoolKey memory k = open(false);
        vm.chainId(1);
        (uint24 f,) = trade(k, true, -1 ether);
        require(f == 700);
    }
    function test_RoundTripTeleport() public {
        PoolKey memory k = open(false);
        trade(k, true, -1 ether);
        trade(k, false, -1 ether);
    }

    function test_EmptyAndRepeat() public {
        PoolKey memory k = open(false);
        bytes32 pid=hook.computePoolId(k);
        address payable dest=payable(address(0x9300));
        hook.withdrawAllVaultLiquidity(pid,dest);
        require(manager.balanceOf(address(hook),uint160(WETH))==0);
        (uint a,uint b)=hook.withdrawAllVaultLiquidity(pid,dest);
        require(a==0 && b==0);
    }
    function test_PartialAndFull() public {
        PoolKey memory k=open(false);
        trade(k,true,-1 ether);
        address payable dest=payable(address(0x9400));
        hook.withdrawOmnibus(WETH,1 ether,dest);
        (uint a,uint b)=hook.withdrawAllVaultLiquidity(hook.computePoolId(k),dest);
        require(MockCoin001(WETH).balanceOf(dest)==a+1 ether);
        require(MockCoin001(AERO).balanceOf(dest)==b);
        require(manager.balanceOf(address(hook),uint160(WETH))==0);
        require(manager.balanceOf(address(hook),uint160(AERO))==0);
        require(hook.vaultBalance(address(this),TAO)==10 ether);
        emit log_named_uint("partial0",a);
        emit log_named_uint("partial1",b);
    }

    function partialVault(bool second, uint256 fraction, bool drain) private {
        address vault = address(0x6060);
        address payable dest = payable(address(0x5151));
        address coin = second ? AERO : WETH;
        uint256 ownerBefore = hook.vaultBalance(address(this), coin);
        hook.authorizeVault(vault, true);
        MockCoin001(coin).mint(vault, 10 ether);
        vm.prank(vault);
        hook.depositOmnibus(coin, 10 ether);
        PoolKey memory k = PoolKey(WETH, AERO, 0x800000, 10, address(hook));
        Hook.OmnibusV3Config memory c;
        c.v3Anchor=A; c.halfWidthTicks=20; c.haircutBps=9900;
        c.spokeIsCurrency0=second; c.restingHubSeedRaw=0.01 ether;
        bytes32 pid=hook.registerPoolForVault(k,c,vault);
        (,uint256 a,,uint256 b)=hook.getVaultRestingAmounts(pid);
        uint256 rest=second ? b : a;
        uint256 free=hook.vaultBalance(vault,coin);
        require(rest>0 && free+rest<=10 ether && free+rest>=10 ether-2);
        if (drain) {
            vm.prank(vault);
            hook.withdrawOmnibus(coin,free,dest);
        }
        uint256 pay=(drain ? 0 : free)+rest/fraction;
        vm.prank(vault);
        uint256 start=gasleft();
        hook.withdrawOmnibus(coin,pay,dest);
        uint256 used=start-gasleft();
        require(MockCoin001(coin).balanceOf(dest)==pay+(drain ? free : 0));
        vm.prank(vault);
        hook.withdrawAllVaultLiquidity(pid,dest);
        uint256 total=MockCoin001(coin).balanceOf(dest);
        require(total<=10 ether && total>=10 ether-4 && hook.vaultBalance(vault,coin)==0);
        require(hook.vaultBalance(address(this),coin)==ownerBefore);
        emit log_named_uint("partial gas",used);
        emit log_named_uint("paid",pay);
        emit log_named_uint("total",total);
    }
    function test_Draw0() public { partialVault(false,2,false); }
    function test_Draw1() public { partialVault(true,2,false); }
    function test_Exact0() public { partialVault(false,1,true); }
    function test_Exact1() public { partialVault(true,1,true); }
    function test_Remainder0() public { partialVault(false,3,true); }
    function test_Remainder1() public { partialVault(true,3,true); }
}
