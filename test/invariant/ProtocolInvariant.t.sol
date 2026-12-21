// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

import {ProtocolFixture} from "../utils/ProtocolFixture.sol";
import {ProtocolHandler} from "./ProtocolHandler.sol";
import {Challenge, ChallengeStatus, Claim, ClaimStatus, RubricParams, VoteState} from "../../src/NoveltyTypes.sol";

/// Stateful fuzzing of the whole protocol: `forge test --match-contract Invariant`.
contract ProtocolInvariantTest is ProtocolFixture {
    ProtocolHandler internal handler;
    bytes32 internal lane;
    RubricParams internal laneParams;

    function setUp() public override {
        super.setUp();
        laneParams = defaultParams();
        laneParams.minReveals = 2;
        laneParams.maxJudges = 4;
        laneParams.commitBlocks = 4;
        laneParams.revealBlocks = 4;
        laneParams.challengeBlocks = 8;
        laneParams.resolutionBlocks = 6;
        laneParams.maxCorpusAge = type(uint32).max;
        vm.prank(operator);
        lane = registry.registerRubric(keccak256("invariant lane"), laneParams);

        address[] memory subs = new address[](3);
        address[] memory chals = new address[](3);
        for (uint256 i = 0; i < 3; ++i) {
            subs[i] = makeAddr(string.concat("inv-submitter", vm.toString(i)));
            chals[i] = makeAddr(string.concat("inv-challenger", vm.toString(i)));
        }
        address[] memory passive = new address[](2);
        passive[0] = operator;
        passive[1] = treasury;

        ProtocolHandler.Corpus memory c;
        uint256 n = entries.length;
        c.kinds = new uint8[](n);
        c.pathHashes = new bytes32[](n);
        c.digests = new bytes32[](n);
        for (uint256 i = 0; i < n; ++i) {
            c.kinds[i] = entries[i].kind;
            c.pathHashes[i] = entries[i].pathHash;
            c.digests[i] = entries[i].digest;
        }
        c.leaves = leaves;
        c.root = corpusRoot;

        handler = new ProtocolHandler(registry, staking, lane, c, judges, subs, chals, passive);

        bytes4[] memory selectors = new bytes4[](14);
        selectors[0] = ProtocolHandler.register.selector;
        selectors[1] = ProtocolHandler.commit.selector;
        selectors[2] = ProtocolHandler.reveal.selector;
        selectors[3] = ProtocolHandler.reportLeak.selector;
        selectors[4] = ProtocolHandler.challengeInSnapshot.selector;
        selectors[5] = ProtocolHandler.challengeOutOfSnapshot.selector;
        selectors[6] = ProtocolHandler.rule.selector;
        selectors[7] = ProtocolHandler.resolveStale.selector;
        selectors[8] = ProtocolHandler.finalize.selector;
        selectors[9] = ProtocolHandler.withdraw.selector;
        selectors[10] = ProtocolHandler.advance.selector;
        selectors[11] = ProtocolHandler.forceFeed.selector;
        selectors[12] = ProtocolHandler.sweep.selector;
        selectors[13] = ProtocolHandler.restake.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    /// totalDeposits == totalPayouts + totalSlashed + totalTreasury + lockedEscrow
    function invariant_conservationLaw() public view {
        assertEq(
            registry.totalDeposited(),
            registry.totalPayouts() + registry.totalSlashed() + registry.totalTreasury() + registry.lockedEscrow(),
            "conservation"
        );
        assertEq(
            registry.totalDeposited(), handler.ghostDeposits() + handler.ghostSwept(), "deposits match ETH sent in"
        );
        assertTrue(lens.isConserved(registry), "lens self-audit");
    }

    /// Every wei in the contract is either locked, owed to someone, or not-yet-swept force-fed surplus.
    function invariant_solvency() public view {
        uint256 balance = address(registry).balance;
        assertEq(balance, handler.ghostDeposits() + handler.ghostForced() - handler.ghostWithdrawn(), "ETH flow ghost");
        assertEq(
            balance,
            registry.lockedEscrow() + registry.totalOwed() + (handler.ghostForced() - handler.ghostSwept()),
            "balance == locked + owed + unswept surplus"
        );
        assertEq(
            registry.totalOwed() + registry.totalWithdrawn(),
            registry.totalPayouts() + registry.totalSlashed() + registry.totalTreasury(),
            "released == owed + withdrawn"
        );
    }

    function invariant_owedSumsToTotal() public view {
        uint256 sum;
        for (uint256 i = 0; i < handler.accountCount(); ++i) {
            sum += registry.owed(handler.accounts(i));
        }
        assertEq(sum, registry.totalOwed(), "per-account credits sum to totalOwed");
    }

    /// lockedEscrow is exactly the open claims' pools plus the pending challenges' bonds.
    function invariant_escrowComposition() public view {
        uint256 expected;
        uint256 n = handler.claimCount();
        for (uint256 i = 0; i < n; ++i) {
            uint256 id = handler.claimIds(i);
            Claim memory c = registry.getClaim(id);
            if (c.status == ClaimStatus.Open) {
                assertEq(uint256(c.pool), uint256(laneParams.submitterStake) + laneParams.judgeFee, "open pool");
                expected += c.pool;
            } else {
                assertEq(uint256(c.pool), 0, "settled claims hold nothing");
            }
            assertEq(uint256(c.pendingChallenges), _pendingFor(id), "pending counter");
        }
        for (uint256 i = 0; i < handler.challengeCountTracked(); ++i) {
            Challenge memory ch = registry.getChallenge(handler.challengeIds(i));
            if (ch.status == ChallengeStatus.Pending) expected += ch.bond;
        }
        assertEq(registry.lockedEscrow(), expected, "escrow composition");
    }

    /// Token vault: balance matches buckets, and each judge's locked stake equals one judgeTokenStake per open
    /// claim on which the judge still has a committed or revealed vote.
    function invariant_tokenVault() public view {
        assertEq(token.balanceOf(address(staking)), staking.totalFree() + staking.totalLocked(), "vault balance");
        uint256 lockedSum;
        for (uint256 j = 0; j < handler.judgeCount(); ++j) {
            address judge = handler.judges(j);
            uint256 expected;
            for (uint256 i = 0; i < handler.claimCount(); ++i) {
                uint256 id = handler.claimIds(i);
                if (registry.getClaim(id).status != ClaimStatus.Open) continue;
                VoteState s = registry.getVote(id, judge).state;
                if (s == VoteState.Committed || s == VoteState.Revealed) expected += laneParams.judgeTokenStake;
            }
            assertEq(staking.lockedStake(judge), expected, "per-judge locked stake");
            lockedSum += staking.lockedStake(judge);
        }
        assertEq(lockedSum, staking.totalLocked(), "locked buckets");
    }

    /// No stuck funds: after any sequence of actions, everything can be settled and withdrawn.
    function afterInvariant() public {
        handler.drain();
        for (uint256 i = 0; i < handler.claimCount(); ++i) {
            assertTrue(registry.getClaim(handler.claimIds(i)).status != ClaimStatus.Open, "every claim settled");
        }
        assertEq(registry.lockedEscrow(), 0, "nothing locked");
        assertEq(registry.totalOwed(), 0, "nothing owed");
        assertEq(address(registry).balance, 0, "registry fully drained");
        assertEq(staking.totalLocked(), 0, "no token stake left at risk");
        assertEq(
            registry.totalDeposited(),
            registry.totalPayouts() + registry.totalSlashed() + registry.totalTreasury(),
            "conservation at rest"
        );
    }

    function _pendingFor(uint256 claimId) internal view returns (uint256 count) {
        for (uint256 i = 0; i < handler.challengeCountTracked(); ++i) {
            Challenge memory ch = registry.getChallenge(handler.challengeIds(i));
            if (ch.claimId == claimId && ch.status == ChallengeStatus.Pending) count++;
        }
    }
}
