// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MizanBandManager} from "../MizanBandManager.sol";

interface VmWithdraw {
    function envAddress(string calldata name) external view returns (address);
    function startBroadcast() external;
    function stopBroadcast() external;
}

/// @title WithdrawCanary
/// @notice 1-Click OWNER-ONLY Emergency Exit for BOTH Stage 0 (Sepolia) and Stage 1 (Mainnet Canary).
/// @dev Atomically burns 100% of active Uniswap v4 LP liquidity, collects 100% of fees, clears RebalanceMode,
///      and returns ALL native ETH and USDC directly to `RECIPIENT` (default `COLD_OWNER`).
///
/// Usage:
///   BAND_MANAGER_ADDRESS=0x... COLD_OWNER=0x<YOUR_WALLET> \
///   forge script contracts/script/WithdrawCanary.s.sol:WithdrawCanary --rpc-url "$PRIMARY_RPC" --broadcast --interactive -vvv
contract WithdrawCanary {
    VmWithdraw internal constant vm = VmWithdraw(address(uint160(uint256(keccak256("hevm cheat code")))));

    function run() external {
        address mgrAddr = vm.envAddress("BAND_MANAGER_ADDRESS");
        address recipient;
        try vm.envAddress("USER_REFUND_METAMASK") returns (address r) {
            recipient = r;
        } catch {
            recipient = vm.envAddress("COLD_OWNER");
        }
        require(mgrAddr != address(0) && recipient != address(0), "set BAND_MANAGER_ADDRESS and USER_REFUND_METAMASK");

        vm.startBroadcast();
        MizanBandManager(payable(mgrAddr)).withdrawAll(payable(recipient));
        vm.stopBroadcast();
    }
}
