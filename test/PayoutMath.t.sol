// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

import {TestBase} from "./utils/TestBase.sol";
import {PayoutMath} from "../src/ChallengeEscrow.sol";
import {NoveltyLens} from "../src/periphery/NoveltyLens.sol";
import {
    BPS,
    MAX_OPERATOR_FEE_BPS,
    MAX_PANEL,
    MAX_PROTOCOL_FEE_BPS,
    SettlementInput,
    SettlementOutput
} from "../src/NoveltyTypes.sol";

/// Property tests for the pure settlement math (run with `--fuzz-seed 0x1234` for deterministic replay).
contract PayoutMathTest is TestBase {
    NoveltyLens internal lens = new NoveltyLens();

    function _input(
        uint96 stake,
        uint96 fee,
        uint16 pBps,
        uint16 oBps,
        uint16 rBps,
        uint8 reveals,
        uint8 approvals,
        bool quorum,
        bool upheld
    ) internal pure returns (SettlementInput memory s) {
        reveals = uint8(bound(reveals, 0, MAX_PANEL));
        s = SettlementInput({
            submitterStake: stake,
            judgeFee: fee,
            protocolFeeBps: uint16(bound(pBps, 0, MAX_PROTOCOL_FEE_BPS)),
            operatorFeeBps: uint16(bound(oBps, 0, MAX_OPERATOR_FEE_BPS)),
            challengerRewardBps: uint16(bound(rBps, 0, BPS)),
            reveals: reveals,
            approvals: uint8(bound(approvals, 0, reveals)),
            quorum: quorum && reveals > 0,
            upheld: upheld
        });
    }

    function _sum(SettlementOutput memory o) internal pure returns (uint256) {
        return o.submitterRefund + o.judgeShare * o.paidJudges + o.operatorFee + o.protocolFee + o.dust
            + o.challengerReward + o.slashedToTreasury;
    }

    function testFuzz_conservesExactly(
        uint96 stake,
        uint96 fee,
        uint16 pBps,
        uint16 oBps,
        uint16 rBps,
        uint8 reveals,
        uint8 approvals,
        bool quorum,
        bool upheld
    ) public view {
        SettlementInput memory s = _input(stake, fee, pBps, oBps, rBps, reveals, approvals, quorum, upheld);
        SettlementOutput memory o = lens.previewSettlement(s);
        assertEq(_sum(o), uint256(stake) + fee, "every wei of stake + fee is allocated exactly once");
    }

    function testFuzz_outcomeShape(
        uint96 stake,
        uint96 fee,
        uint16 pBps,
        uint16 oBps,
        uint16 rBps,
        uint8 reveals,
        uint8 approvals,
        bool quorum,
        bool upheld
    ) public view {
        SettlementInput memory s = _input(stake, fee, pBps, oBps, rBps, reveals, approvals, quorum, upheld);
        SettlementOutput memory o = lens.previewSettlement(s);

        if (!s.upheld) {
            assertEq(o.challengerReward + o.slashedToTreasury, 0, "nothing forfeited without an upheld challenge");
            if (s.quorum) {
                assertEq(o.submitterRefund, stake, "stake refunded");
                assertEq(o.paidJudges, s.reveals, "every revealed judge is paid");
                assertLe(o.dust, s.reveals == 0 ? 0 : s.reveals - 1, "dust is a division remainder");
            } else {
                assertEq(o.submitterRefund, uint256(stake) + fee, "full refund without quorum");
                assertEq(o.judgeShare * o.paidJudges + o.protocolFee + o.operatorFee, 0, "no fees without quorum");
            }
        } else {
            assertEq(o.submitterRefund, 0, "upheld prior art forfeits the stake");
            assertEq(o.paidJudges, s.quorum ? s.reveals - s.approvals : 0, "only dissenters are paid");
            uint256 forfeited = o.challengerReward + o.slashedToTreasury;
            assertEq(o.challengerReward, forfeited * s.challengerRewardBps / BPS, "reward split");
            assertGe(forfeited, stake, "at least the stake is forfeited");
        }
        assertLe(o.protocolFee, uint256(fee) * MAX_PROTOCOL_FEE_BPS / BPS, "protocol fee capped");
        assertLe(o.operatorFee, uint256(fee) * MAX_OPERATOR_FEE_BPS / BPS, "operator fee capped");
    }

    /// Being right is never penalised: a dissenter earns the same share whether or not prior art is proven.
    function testFuzz_dissenterShareIndependentOfChallenge(
        uint96 stake,
        uint96 fee,
        uint16 pBps,
        uint16 oBps,
        uint16 rBps,
        uint8 reveals,
        uint8 approvals
    ) public view {
        SettlementInput memory s = _input(stake, fee, pBps, oBps, rBps, reveals, approvals, true, false);
        vm.assume(s.reveals > s.approvals);
        SettlementOutput memory normal = lens.previewSettlement(s);
        s.upheld = true;
        SettlementOutput memory overturned = lens.previewSettlement(s);
        assertEq(normal.judgeShare, overturned.judgeShare, "same share");
    }

    function testFuzz_invalidInputsRevert(uint8 reveals, uint8 approvals, uint16 pBps, uint16 oBps) public {
        reveals = uint8(bound(reveals, 0, 31));
        approvals = uint8(bound(approvals, uint256(reveals) + 1, 255));
        SettlementInput memory s = SettlementInput(1 ether, 1 ether, 0, 0, 0, reveals, approvals, true, false);
        vm.expectRevert(PayoutMath.InvalidSettlementInput.selector);
        lens.previewSettlement(s);

        pBps = uint16(bound(pBps, 5_001, type(uint16).max));
        oBps = uint16(bound(oBps, 5_000, type(uint16).max));
        s = SettlementInput(1 ether, 1 ether, pBps, oBps, 0, 3, 1, true, false);
        vm.expectRevert(PayoutMath.InvalidSettlementInput.selector);
        lens.previewSettlement(s);
    }
}
