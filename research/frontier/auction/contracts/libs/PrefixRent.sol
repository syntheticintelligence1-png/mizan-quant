// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {UsdTicket} from "./UsdTicket.sol";

/// Pure scalar postprocessor for an eligible interior USDC-in opening leg.
/// Caller supplies the quote at max(riskFloor, existingFee) and the precompiled
/// common output budget. No block context, transfer, state read or hook delta.
library PrefixRent {
    function project(uint160 root, uint128 depth, uint256 gross, uint256 output,
                     uint24 safeFee, uint64 budget) internal pure returns (uint24) {
        if (budget == 0 || gross == 0 || output <= budget || depth == 0
            || root < 1 << 74 || safeFee < 50 || safeFee >= 50000) return safeFee;
        return uint24(UsdTicket.add(root, depth, gross, output, safeFee, uint256(budget)*2, false));
    }
}
