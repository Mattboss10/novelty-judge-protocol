// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

import {PayoutMath} from "../ChallengeEscrow.sol";
import {NoveltyRegistry} from "../NoveltyRegistry.sol";
import {Claim, Ledger, RubricParams, SettlementInput, SettlementOutput, Vote, VoteState} from "../NoveltyTypes.sol";

/// @title NoveltyLens
/// @notice Stateless read helpers for integrators, dashboards and monitors. Kept out of the registry so that
///         the core stays under the EIP-170 size limit; it holds no funds and no privileges.
contract NoveltyLens {
    function ledger(NoveltyRegistry registry) public view returns (Ledger memory l) {
        l = Ledger({
            totalDeposited: registry.totalDeposited(),
            lockedEscrow: registry.lockedEscrow(),
            totalPayouts: registry.totalPayouts(),
            totalSlashed: registry.totalSlashed(),
            totalTreasury: registry.totalTreasury(),
            totalWithdrawn: registry.totalWithdrawn(),
            totalOwed: registry.totalOwed(),
            balance: address(registry).balance
        });
    }

    /// @notice The conservation law plus solvency, as one boolean a monitor can alert on.
    function isConserved(NoveltyRegistry registry) external view returns (bool) {
        Ledger memory l = ledger(registry);
        return l.totalDeposited == l.lockedEscrow + l.totalPayouts + l.totalSlashed + l.totalTreasury
            && l.totalOwed + l.totalWithdrawn == l.totalPayouts + l.totalSlashed + l.totalTreasury
            && l.balance >= l.lockedEscrow + l.totalOwed;
    }

    /// @notice Same math the escrow executes at settlement.
    function previewSettlement(SettlementInput memory s) external pure returns (SettlementOutput memory) {
        return PayoutMath.compute(s);
    }

    /// @notice What `finalize` would pay out if the claim settled now without an upheld challenge.
    function previewFinalization(NoveltyRegistry registry, uint256 claimId)
        external
        view
        returns (SettlementOutput memory)
    {
        Claim memory c = registry.getClaim(claimId);
        RubricParams memory r = registry.getRubric(c.rubricHash);
        return PayoutMath.compute(
            SettlementInput({
                submitterStake: r.submitterStake,
                judgeFee: r.judgeFee,
                protocolFeeBps: c.protocolFeeBps,
                operatorFeeBps: r.operatorFeeBps,
                challengerRewardBps: r.challengerRewardBps,
                reveals: c.reveals,
                approvals: c.approvals,
                quorum: c.reveals >= r.minReveals,
                upheld: false
            })
        );
    }

    /// @notice Lower median of revealed scores (informational). It is >= the rubric threshold exactly when a
    ///         strict majority of revealed judges approved, which is the rule settlement applies.
    function lowerMedianScore(NoveltyRegistry registry, uint256 claimId)
        external
        view
        returns (uint16 median, uint256 count)
    {
        address[] memory panel = registry.getPanel(claimId);
        uint16[] memory scores = new uint16[](panel.length);
        for (uint256 i = 0; i < panel.length; ++i) {
            Vote memory v = registry.getVote(claimId, panel[i]);
            if (v.state != VoteState.Revealed) continue;
            uint256 j = count++;
            while (j > 0 && scores[j - 1] > v.score) {
                scores[j] = scores[j - 1];
                --j;
            }
            scores[j] = v.score;
        }
        if (count > 0) median = scores[(count - 1) / 2];
    }
}
