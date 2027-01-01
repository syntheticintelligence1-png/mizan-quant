// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {MizanDynamicMath as Math} from "./MizanDynamicMath.sol";

/// Internal projection for one positive-liquidity exact-input interval.
/// The caller has already checked eligibility, direction, price limit and risk floors.
/// y is the full prior output. budget is a trusted raw-output ceiling, never user calldata.
/// Domain matches MIP-001. No state reads, settlement or price feed in this library.
library TicketMath {
    uint256 private constant Q = 1 << 96;
    uint256 private constant UNIT = 1_000_000;

    struct Quote {
        uint160 start;
        uint128 liquidity;
        uint256 gross;
        uint256 y;
        uint24 fee;
        uint24 cap;
        bool down;
    }

    function project(Quote memory w, uint256 budget, bool own) internal pure returns (uint24) {
        uint256 s = w.start;
        uint256 l = w.liquidity;
        uint256 y = w.y;
        if (budget < 2 || w.fee >= w.cap || w.cap > 50_000 || s < 1 << 64 || s >= 1 << 128
            || l == 0 || w.gross == 0 || w.gross >= 1 << 112 || y < 2 || y >= 1 << 127) return w.fee;
        uint256 a = l << 96;
        if (own) {
            // For the integer output, y^2 divided by the virtual output reserve.
            uint256 rent = w.down ? Math.mulDivSafe(y*y, Q, l*s) : Math.mulDivSafe(y*y, s, a);
            if (rent < budget) budget = rent;
        }
        uint256 ticket = budget >> 1;
        if (ticket == 0) return w.fee;
        uint256 target = ticket >= y ? 1 : y-ticket;
        uint256 net;
        if (w.down) {
            uint256 dz = (target*Q + l-1)/l;
            if (dz >= s) return w.fee;
            net = _ceil(a, dz, s*(s-dz));
        } else {
            if (target*s >= a) return w.fee;
            uint256 next = _ceil(a, s, a-target*s);
            if (next <= s || next >= 1 << 160) return w.fee;
            net = _ceil(l, next-s, Q);
        }
        if (net == 0 || net > w.gross) return w.fee;
        uint256 f = UNIT - (net*UNIT + w.gross-1)/w.gross;
        if (f > w.cap) f = w.cap;
        return f > w.fee ? uint24(f) : w.fee;
    }

    function _ceil(uint256 x, uint256 y, uint256 z) private pure returns (uint256) {
        uint256 v = Math.mulDivSafe(x,y,z);
        if (v == 0 && x > type(uint256).max/y) return 0;
        if (v == type(uint256).max) return 0;
        return v + (mulmod(x,y,z) == 0 ? 0 : 1);
    }
}
