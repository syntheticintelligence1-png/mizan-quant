// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {Opening} from "../Opening.sol";
contract OpeningTest {
    event log_named_uint(string key, uint256 val);
    function testFuzz_Threshold(uint128 x, uint24 f, uint24 old, uint128 cap, uint128 edge) public pure {
        uint24 prior = old % 50001;
        uint24 floor = f % 50001;
        uint24 result = Opening.fee(x, prior, floor, cap, edge);
        uint256 a = x - (uint256(x)*prior+999999)/1000000;
        uint256 b = x - (uint256(x)*floor+999999)/1000000;
        require(result == (b > a && b-a <= cap && b < edge ? floor : prior));
    }
    function measure(uint128 x, uint24 f, uint24 old, uint128 cap, uint256 edge)
        external returns(uint24 r) {
        uint256 start=gasleft();
        r=Opening.fee(x,old,f,cap,edge);
        uint256 g=start-gasleft();
        emit log_named_uint("projection",g);
    }
    function test_Actual() public {
        require(this.measure(94100137,376,384,1942,2465963830)==376);
        require(this.measure(94100137,376,384,0,2465963830)==384);
    }
}
