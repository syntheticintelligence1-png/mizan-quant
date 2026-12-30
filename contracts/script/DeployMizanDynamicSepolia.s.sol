// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "../MizanV2Hook.sol";
import {MizanDynamicFeeHook} from "../MizanDynamicFeeHook.sol";
import {MizanBandManager} from "../MizanBandManager.sol";
import {MizanSlotMath} from "../libs/MizanSlotMath.sol";

interface VmSepolia {
    function envAddress(string calldata name) external view returns (address);
    function envUint(string calldata name) external view returns (uint256);
    function startBroadcast() external;
    function stopBroadcast() external;
}

/// @notice Minimal 6-decimal fake USDC for Stage 0 Sepolia fake-money testing ($0 real funds!).
contract SepoliaFakeUSDC {
    string public constant name = "Mizan Sepolia Test USDC";
    string public constant symbol = "mUSDC";
    uint8 public constant decimals = 6;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 amount);
    event Approval(address indexed owner, address indexed spender, uint256 amount);

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 a = allowance[from][msg.sender];
        if (a != type(uint256).max) allowance[from][msg.sender] = a - amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
        return true;
    }
}

/// @title DeployMizanDynamicSepolia
/// @notice Stage 0 Fake-Money Testnet Deployment Script on Live Ethereum Sepolia (Chain ID 11155111).
/// @dev Uses verified canonical Uniswap v4 Sepolia contracts:
///   - PoolManager    : 0xE03A1074c86CFeDd5C142C4F04F1a1536e203543 (24,009 B)
///   - StateView      : 0xe1dd9c3fa50edb962e442f60dfbc432e24537e4c (3,531 B)
///   - V4Quoter       : 0x68aFa8b853cAa7a2D40B0F6AEE5C4DbC147C8244 (6,118 B)
///   - UniversalRouter: 0x3A9D48AB9751398BbFa63ad67599Bb04e4BdF98b (19,540 B)
///   - CREATE2 Proxy  : 0x4e59b44847b379578588920cA78FbF26c0B4956C (69 B)
///
/// Mirrors the exact Stage 1 $500 canary ($250 ETH + $250 USDC, +/-80 ticks, tickSpacing=10)
/// using 100% FREE Sepolia testnet ETH + mintable `SepoliaFakeUSDC` ($0.00 real risk!).
///
/// Usage:
///   COLD_OWNER=0x<SEPOLIA_OWNER> HOT_KEEPER=0x<SEPOLIA_KEEPER> \
///   forge script contracts/script/DeployMizanDynamicSepolia.s.sol:DeployMizanDynamicSepolia \
///     --rpc-url https://ethereum-sepolia-rpc.publicnode.com --broadcast --interactive -vvv
contract DeployMizanDynamicSepolia {
    VmSepolia internal constant vm = VmSepolia(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant SEPOLIA_POOL_MANAGER = 0xE03A1074c86CFeDd5C142C4F04F1a1536e203543;
    uint160 internal constant REQUIRED_MASK = 0x28C0;
    uint160 internal constant ALL_HOOK_MASK = 0x3FFF;

    event DeployedMizanSepolia(
        address indexed hook,
        address indexed bandManager,
        address indexed fakeUsdc,
        bytes32 poolId,
        bytes32 create2Salt,
        uint64 initEthPx1e8
    );

    function computeCreate2(bytes32 salt, bytes32 initCodeHash) public pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATE2_DEPLOYER, salt, initCodeHash)))));
    }

    function _sqrt(uint256 x) internal pure returns (uint256 y) {
        if (x == 0) return 0;
        uint256 z = (x + 1) / 2;
        y = x;
        while (z < y) {
            y = z;
            z = (x / z + z) / 2;
        }
    }

    /// @notice Converts integer ETH/USD price (e.g. 1450) to exact Q96 sqrtPriceX96 for currency0=ETH(18), currency1=USDC(6).
    ///         rawPrice = (ethUsd * 1e6) / 1e18 = ethUsd / 1e12 -> sqrtPriceX96 = sqrt(ethUsd * 2^192 / 1e12).
    function ethUsdToSqrtPriceX96(uint256 ethUsd) public pure returns (uint160) {
        // Split 2^192 / 1e12 cleanly without 256-bit overflow:
        // sqrt(ethUsd * 1e12) * 2^96 / 1e12
        uint256 s = _sqrt(ethUsd * 1e12);
        return uint160((s << 96) / 1e12);
    }

    function run()
        external
        returns (MizanDynamicFeeHook hook, MizanBandManager manager, SepoliaFakeUSDC fakeUsdc, bytes32 pid)
    {
        require(block.chainid == 11155111, "Stage 0 script is strictly for Ethereum Sepolia (chainId 11155111)!");
        address coldOwner = vm.envAddress("COLD_OWNER");
        address hotKeeper = vm.envAddress("HOT_KEEPER");
        require(coldOwner != address(0) && hotKeeper != address(0), "set COLD_OWNER and HOT_KEEPER");
        require(coldOwner != hotKeeper, "SECURITY: COLD_OWNER must NOT equal HOT_KEEPER!");

        // Mirror $500 canary ($250/side) by default; override via CANARY_SIDE_USD or INIT_ETH_USD
        uint64 sideUsd = 250;
        try vm.envUint("CANARY_SIDE_USD") returns (uint256 v) {
            if (v >= 50 && v <= 100_000) sideUsd = uint64(v);
        } catch {}
        uint256 initEthUsd = 1450;
        try vm.envUint("INIT_ETH_USD") returns (uint256 p) {
            if (p >= 200 && p <= 50_000) initEthUsd = p;
        } catch {}

        uint64 sideCap1e8 = sideUsd * 1e8;
        uint64 initEthPx1e8 = uint64(initEthUsd * 1e8);
        uint160 initSqrtP = ethUsdToSqrtPriceX96(initEthUsd);

        uint16[5] memory weights = [uint16(5000), 5000, 0, 0, 0];
        bytes32 initCov = bytes32(uint256(0x9800_be00_bc00_c400_c100_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000));
        uint256 initSlot1 = MizanSlotMath.packSlot1State(uint40(block.timestamp * 1000), 0, 0, 0, 0, uint32(block.number), 0);
        uint256 initSlotBal = uint256(sideCap1e8) | (uint256(sideCap1e8) << 51);

        bytes memory initCode = abi.encodePacked(
            type(MizanDynamicFeeHook).creationCode,
            abi.encode(SEPOLIA_POOL_MANAGER, coldOwner, hotKeeper, uint8(0x06), weights, initCov, initSlot1, initSlotBal, true)
        );
        bytes32 initHash = keccak256(initCode);

        bytes32 foundSalt;
        address predictedHook;
        for (uint256 s = 0; s < 500_000; ++s) {
            address c = computeCreate2(bytes32(s), initHash);
            if ((uint160(c) & ALL_HOOK_MASK) == REQUIRED_MASK) {
                foundSalt = bytes32(s);
                predictedHook = c;
                break;
            }
        }
        require(predictedHook != address(0), "CREATE2 0x28C0 salt not found");

        vm.startBroadcast();

        // 1. Deploy free mintable fake USDC & mint $10,000 fake USDC to COLD_OWNER for testing!
        fakeUsdc = new SepoliaFakeUSDC();
        fakeUsdc.mint(coldOwner, 10_000e6);

        // 2. Deploy MizanDynamicFeeHook via canonical CREATE2 (0x...28C0) on real Sepolia PoolManager!
        (bool ok, ) = CREATE2_DEPLOYER.call(abi.encodePacked(foundSalt, initCode));
        require(ok && predictedHook.code.length > 0 && predictedHook.code.length < 24_576, "hook deploy failed");
        hook = MizanDynamicFeeHook(predictedHook);

        // 3. Deploy MizanBandManager with strict COLD_OWNER / HOT_KEEPER key separation!
        manager = new MizanBandManager(coldOwner, hotKeeper, SEPOLIA_POOL_MANAGER, hook, 10, 1200, 30);

        hook.setWhitelistedLP(address(manager), true);
        hook.setOracleKeeper(hotKeeper, true);

        // 4. Configure & initialize canonical native ETH (address(0)) / fakeUsdc pool (tickSpacing = 10)
        //    Anchors disabled (kind=0) on Sepolia since mainnet v3 pools don't exist on testnet; keeper oracle drives fair px!
        PoolKey memory key = PoolKey({
            currency0: address(0),
            currency1: address(fakeUsdc),
            fee: hook.DYNAMIC_FEE_FLAG(),
            tickSpacing: 10,
            hooks: address(hook)
        });
        MizanDynamicFeeHook.PoolConfig memory cfg = MizanDynamicFeeHook.PoolConfig({
            configured: true,
            baseIsCurrency0: true,
            baseAssetIdx: 1,
            quoteAssetIdx: 0,
            baseDecimals: 18,
            quoteDecimals: 6,
            sideCapUsd1e8: sideCap1e8,
            baseFeePips: 150,
            minFeePips: 100,
            maxFeePips: 50_000,
            sizeConvexKPips: 2_200,
            slacCapPermille: 330,
            slacRampPips: 600,
            staleSigmaPipsPerSqrtS: 150,
            oracleGraceSec: 24,
            hawkesCoeffPips: 150,
            hawkesDecayPerSecE4: 250,
            jumpShieldMultE2: 100,
            priorityThresholdMwei: 500,
            prioritySlopePipsPerGwei: 150,
            maxPriorityPips: 1_500
        });
        MizanDynamicFeeHook.AnchorSpec[3] memory noAnchors;
        hook.configurePool(key, cfg, noAnchors, initEthPx1e8);
        manager.registerAndInitializePool(key, initSqrtP, true);
        pid = manager.poolId();

        vm.stopBroadcast();

        emit DeployedMizanSepolia(address(hook), address(manager), address(fakeUsdc), pid, foundSalt, initEthPx1e8);
    }
}
