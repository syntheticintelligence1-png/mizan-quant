// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MIP001Integration} from "./MIP001.t.sol";
import {MizanOmnibusV3Hook as Hook} from "../MizanOmnibusV3Hook.sol";

// Local callback transport test only. Economic vectors use unmodified core.
contract Echo {
    function unlock(bytes calldata cmd) external returns(bytes memory) {
        require(cmd.length==192);
        bytes memory changed=cmd;
        // A deposit does not use the recipient. This would remain a valid
        // action without the binding of every byte to the original request.
        changed[191]=bytes1(0x01);
        (bool altered,)=msg.sender.call(abi.encodeCall(Hook.unlockCallback,(changed)));
        require(!altered);
        (bool truncated,)=msg.sender.call(abi.encodeCall(Hook.unlockCallback,(cmd[:191])));
        require(!truncated);
        Hook(payable(msg.sender)).unlockCallback(cmd);
        (bool twice,)=msg.sender.call(abi.encodeCall(Hook.unlockCallback,(cmd)));
        require(!twice);
        return "";
    }
    function sync(address) external {}
    function settle() external payable returns(uint256) { return 1; }
    function mint(address,uint256,uint256) external {}
}
contract EchoTest is MIP001Integration {
    function test_BoundBytes() public {
        vm.etch(address(manager),type(Echo).runtimeCode);
        uint256 v=hook.vaultBalance(address(this),WETH);
        hook.depositOmnibus(WETH,1);
        hook.depositOmnibus(WETH,1);
        require(hook.vaultBalance(address(this),WETH)==v+2);
    }
}
