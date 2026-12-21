// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

import {ProtocolFixture} from "./utils/ProtocolFixture.sol";
import {NoveltyRegistry} from "../src/NoveltyRegistry.sol";
import {ChallengeEscrow} from "../src/ChallengeEscrow.sol";
import {
    Challenge,
    ChallengeKind,
    ChallengeStatus,
    ClaimStatus,
    CounterExample,
    RubricParams,
    SettlementOutput
} from "../src/NoveltyTypes.sol";

contract ReentrantReceiver {
    NoveltyRegistry internal immutable registry;
    bool public reenter = true;

    constructor(NoveltyRegistry r) {
        registry = r;
    }

    function setReenter(bool v) external {
        reenter = v;
    }

    function pull() external {
        registry.withdraw(payable(address(this)));
    }

    receive() external payable {
        if (reenter) registry.withdraw(payable(address(this)));
    }
}

contract RevertingReceiver {
    receive() external payable {
        revert("no thanks");
    }
}

contract ForceSend {
    constructor(address payable target) payable {
        selfdestruct(target);
    }
}

contract ChallengeEscrowTest is ProtocolFixture {
    uint256 internal constant S = 1 ether;
    uint256 internal constant PF = 0.015 ether; // 5% of 0.3
    uint256 internal constant OF = 0.03 ether; // 10% of 0.3
    uint256 internal constant SHARE3 = 0.085 ether; // (0.3 - 0.015 - 0.03) / 3
    uint256 internal constant BOND = 0.2 ether;

    // ================================================================== outcome matrix (no challenge)

    function test_settle_accepted() public {
        uint256 id = _register(submitter, NOVEL);
        _judgeAll(id, _scores3(9_000, 8_000, 6_000));
        SettlementOutput memory preview = lens.previewFinalization(registry, id);
        _toEnd(id);
        registry.finalize(id);

        assertEq(uint256(_claim(id).status), uint256(ClaimStatus.Accepted), "accepted");
        assertEq(registry.owed(submitter), S, "stake back");
        for (uint256 i = 0; i < 3; ++i) {
            assertEq(registry.owed(judges[i]), SHARE3, "fee share");
            assertEq(staking.lockedStake(judges[i]), 0, "unlocked");
            assertEq(staking.freeStake(judges[i]), JUDGE_BALANCE, "tokens intact");
        }
        assertEq(registry.owed(operator), OF, "operator fee");
        assertEq(registry.owed(treasury), PF, "protocol fee");
        assertEq(preview.judgeShare, SHARE3, "lens preview matches");
        assertEq(registry.lockedEscrow(), 0, "nothing locked");
        _assertConserved();
    }

    function test_settle_rejectedStillPaysJudges() public {
        uint256 id = _register(submitter, NOVEL);
        _judgeAll(id, _scores3(1_000, 2_000, 9_000));
        _toEnd(id);
        registry.finalize(id);
        assertEq(uint256(_claim(id).status), uint256(ClaimStatus.Rejected), "rejected");
        assertEq(registry.owed(submitter), S, "an honest-but-rejected submitter keeps its stake");
        assertEq(registry.owed(judges[0]), SHARE3, "judges paid for work, regardless of side");
        assertEq(registry.owed(judges[2]), SHARE3, "judges paid for work, regardless of side");
        _assertConserved();
    }

    function test_settle_tieIsRejected() public {
        uint256 id = _register(submitter, NOVEL);
        uint16[] memory s = new uint16[](4);
        (s[0], s[1], s[2], s[3]) = (9_000, 9_000, 1_000, 1_000);
        _judgeAll(id, s);
        _toEnd(id);
        registry.finalize(id);
        assertEq(uint256(_claim(id).status), uint256(ClaimStatus.Rejected), "2 of 4 is not a strict majority");
    }

    function test_settle_voidWithoutQuorum_slashesNonRevealers() public {
        uint256 id = _register(submitter, NOVEL);
        uint16[] memory s = new uint16[](5);
        bool[] memory reveal = new bool[](5);
        for (uint256 i = 0; i < 5; ++i) {
            s[i] = 9_000;
            reveal[i] = i < 2; // only 2 of 5 reveal; quorum is 3
        }
        _judge(id, s, reveal);
        _toEnd(id);
        registry.finalize(id);

        assertEq(uint256(_claim(id).status), uint256(ClaimStatus.Void), "void");
        assertEq(registry.owed(submitter), S + params.judgeFee, "full refund: no service delivered");
        assertEq(registry.owed(judges[0]), 0, "no fee without quorum");
        assertEq(staking.freeStake(judges[0]), JUDGE_BALANCE, "revealer unlocked");
        assertEq(staking.freeStake(judges[4]), JUDGE_BALANCE - JUDGE_STAKE, "non-revealer forfeits");
        assertEq(staking.lockedStake(judges[4]), 0, "non-revealer slashed");
        assertEq(token.balanceOf(treasury), 3 * JUDGE_STAKE, "3 forfeited stakes to treasury");
        _assertConserved();
    }

    function test_settle_emptyPanelIsVoid() public {
        uint256 id = _register(submitter, NOVEL);
        _toEnd(id);
        registry.finalize(id);
        assertEq(uint256(_claim(id).status), uint256(ClaimStatus.Void), "void");
        assertEq(registry.owed(submitter), S + params.judgeFee, "refund");
        _assertConserved();
    }

    function test_settle_roundingDustGoesToTreasury() public {
        RubricParams memory p = defaultParams();
        p.judgeFee = 1 ether + 7; // not divisible
        p.minReveals = 3;
        vm.prank(operator);
        bytes32 odd = registry.registerRubric(keccak256("odd fee rubric"), p);
        uint256 id = _registerUnder(submitter, NOVEL, odd);
        _judgeAll(id, _scores3(9_000, 9_000, 9_000));
        _toEnd(id);
        registry.finalize(id);

        uint256 pf = p.judgeFee * PROTOCOL_FEE_BPS / 10_000;
        uint256 opFee = p.judgeFee * p.operatorFeeBps / 10_000;
        uint256 pot = p.judgeFee - pf - opFee;
        uint256 share = pot / 3;
        assertEq(registry.owed(judges[0]), share, "share");
        assertEq(registry.owed(treasury), pf + (pot - 3 * share), "protocol fee + dust");
        _assertConserved();
    }

    // ================================================================== prior-art challenges

    /// Exact duplicate: the submission IS a corpus entry. Upheld on-chain with no human involved; approvers who
    /// rubber-stamped it are slashed and the dissenter is paid.
    function test_challenge_exactDuplicateUpheldMechanically() public {
        bytes32 dup = entries[1].digest;
        uint256 id = _register(submitter, dup);
        _judgeAll(id, _scores3(9_000, 9_000, 1_000)); // two lazy approvals, one dissent

        uint256 cid = _challengeInSnapshot(id, challenger, 1, bytes32(0));

        Challenge memory ch = registry.getChallenge(cid);
        assertEq(uint256(ch.status), uint256(ChallengeStatus.Upheld), "upheld");
        assertEq(ch.rulingCid, registry.MECHANICAL_RULING(), "mechanical ruling");
        assertEq(uint256(_claim(id).status), uint256(ClaimStatus.Overturned), "overturned at once");

        uint256 forfeited = S + (0.255 ether - SHARE3); // stake + approvers' shares
        assertEq(registry.owed(challenger), BOND + forfeited / 2, "bond back + 50% of forfeited");
        assertEq(registry.owed(treasury), PF + forfeited / 2, "protocol fee + rest of forfeited");
        assertEq(registry.owed(submitter), 0, "plagiarist loses stake");
        assertEq(registry.owed(judges[0]), 0, "approver forfeits fee");
        assertEq(registry.owed(judges[2]), SHARE3, "dissenter keeps fee");
        assertEq(registry.owed(operator), OF, "operator fee");

        assertEq(token.balanceOf(challenger), JUDGE_STAKE, "50% of two slashed approver stakes");
        assertEq(token.balanceOf(treasury), JUDGE_STAKE, "other 50%");
        assertEq(staking.freeStake(judges[0]), JUDGE_BALANCE - JUDGE_STAKE, "approver slashed");
        assertEq(staking.freeStake(judges[2]), JUDGE_BALANCE, "dissenter unlocked");
        assertEq(registry.reservedBy(dup), 0, "reservation released");
        _assertConserved();
    }

    function test_challenge_treeEntryDuplicate() public {
        bytes32 dupTree = entries[2].digest; // a whole directory/repo already in the corpus
        uint256 id = _register(submitter, dupTree);
        _judgeAll(id, _scores3(9_000, 9_000, 9_000));
        _challengeInSnapshot(id, challenger, 2, bytes32(0));
        assertEq(uint256(_claim(id).status), uint256(ClaimStatus.Overturned), "overturned");
        _assertConserved();
    }

    function test_challenge_similarPriorArtUpheldByArbiter() public {
        uint256 id = _register(submitter, NOVEL);
        _judgeAll(id, _scores3(9_000, 9_000, 1_000));
        uint256 cid = _challengeInSnapshot(id, challenger, 0, keccak256("diff vs papers/a.txt"));
        assertEq(uint256(registry.getChallenge(cid).status), uint256(ChallengeStatus.Pending), "pending");
        assertEq(uint256(_claim(id).pendingChallenges), 1, "pending count");

        vm.prank(arbiter);
        registry.ruleOnChallenge(cid, true, keccak256("ruling"));
        assertEq(uint256(_claim(id).status), uint256(ClaimStatus.Overturned), "overturned");
        assertEq(uint256(_claim(id).pendingChallenges), 0, "pending cleared");
        uint256 forfeited = S + (0.255 ether - SHARE3);
        assertEq(registry.owed(challenger), BOND + forfeited / 2, "challenger reward");
        _assertConserved();
    }

    function test_challenge_dismissedBondCompensatesSubmitter() public {
        uint256 id = _register(submitter, NOVEL);
        _judgeAll(id, _scores3(9_000, 9_000, 9_000));
        uint256 cid = _challengeInSnapshot(id, outsider, 0, keccak256("weak argument"));
        vm.prank(arbiter);
        registry.ruleOnChallenge(cid, false, keccak256("dismissed"));
        assertEq(uint256(registry.getChallenge(cid).status), uint256(ChallengeStatus.Dismissed), "dismissed");
        assertEq(registry.owed(submitter), BOND, "griefed submitter compensated");
        assertEq(registry.totalSlashed(), BOND, "classified as slashed");

        _toEnd(id);
        registry.finalize(id);
        assertEq(uint256(_claim(id).status), uint256(ClaimStatus.Accepted), "claim stands");
        assertEq(registry.owed(submitter), BOND + S, "bond + stake");
        _assertConserved();
    }

    function test_challenge_outOfSnapshotRequiresPolicyAndArbiter() public {
        uint256 id = _register(submitter, NOVEL);
        _judgeAll(id, _scores3(9_000, 9_000, 9_000));
        uint256 cid = _challengeOutOfSnapshot(id, challenger, keccak256("1998 lab notebook scan"));
        Challenge memory ch = registry.getChallenge(cid);
        assertEq(uint256(ch.kind), uint256(ChallengeKind.OutOfSnapshot), "kind");
        assertEq(uint256(ch.bond), params.outOfSnapshotBond, "higher bond");
        vm.prank(arbiter);
        registry.ruleOnChallenge(cid, true, keccak256("jury: anticipated"));
        assertEq(uint256(_claim(id).status), uint256(ClaimStatus.Overturned), "overturned");
        _assertConserved();
    }

    function test_challenge_invalidCounterExamplesRevertWithoutSideEffects() public {
        uint256 id = _register(submitter, NOVEL);
        _judgeAll(id, _scores3(9_000, 9_000, 9_000));
        uint256 depositsBefore = registry.totalDeposited();

        CounterExample memory ce = _counterExample(0, keccak256("e"));
        ce.proof[0] = bytes32(uint256(ce.proof[0]) ^ 1); // corrupt the proof
        _expectChallengeRevert(id, ce, abi.encodeWithSelector(ChallengeEscrow.InvalidCounterExample.selector));

        ce = _counterExample(0, keccak256("e"));
        ce.digest = keccak256("not in the corpus"); // pointer to nothing
        _expectChallengeRevert(id, ce, abi.encodeWithSelector(ChallengeEscrow.InvalidCounterExample.selector));

        ce = _counterExample(0, keccak256("e"));
        ce.kind = 2; // right path & digest, wrong kind => different leaf
        _expectChallengeRevert(id, ce, abi.encodeWithSelector(ChallengeEscrow.InvalidCounterExample.selector));

        ce = _counterExample(0, keccak256("e"));
        ce.kind = 3;
        _expectChallengeRevert(id, ce, abi.encodeWithSelector(ChallengeEscrow.InvalidEntryKind.selector, uint8(3)));

        assertEq(registry.totalDeposited(), depositsBefore, "no bond taken");
        assertEq(registry.challengeCount(), 0, "no challenge recorded");
    }

    function _expectChallengeRevert(uint256 id, CounterExample memory ce, bytes memory err) internal {
        bytes32 salt = keccak256(abi.encode(ce.proof, ce.digest, ce.kind));
        vm.prank(challenger);
        registry.precommit(
            registry.challengeCommitment(
                challenger,
                id,
                ChallengeKind.InSnapshot,
                registry.evidenceHash(ce.kind, ce.pathHash, ce.digest, ce.evidenceCid),
                salt
            )
        );
        vm.roll(block.number + 1);
        vm.prank(challenger);
        vm.expectRevert(err);
        registry.challengeInSnapshot{value: BOND}(id, ce, salt);
    }

    function test_challenge_windowAndPaymentRules() public {
        uint256 id = _register(submitter, entries[1].digest);
        CounterExample memory ce = _counterExample(1, bytes32(0));
        bytes32 salt = keccak256("salt");
        vm.prank(challenger);
        registry.precommit(
            registry.challengeCommitment(
                challenger, id, ChallengeKind.InSnapshot, registry.evidenceHash(1, ce.pathHash, ce.digest, 0), salt
            )
        );
        vm.roll(block.number + 1);

        vm.startPrank(challenger);
        vm.expectRevert(abi.encodeWithSelector(ChallengeEscrow.NotInChallengeWindow.selector, id));
        registry.challengeInSnapshot{value: BOND}(id, ce, salt); // still in commit phase

        _toChallenge(id);
        vm.expectRevert(abi.encodeWithSelector(ChallengeEscrow.WrongPayment.selector, BOND, BOND - 1));
        registry.challengeInSnapshot{value: BOND - 1}(id, ce, salt);

        _toEnd(id);
        vm.expectRevert(abi.encodeWithSelector(ChallengeEscrow.NotInChallengeWindow.selector, id));
        registry.challengeInSnapshot{value: BOND}(id, ce, salt); // window closed at challengeEnd
        vm.stopPrank();

        registry.finalize(id);
        vm.prank(challenger);
        vm.expectRevert(abi.encodeWithSelector(ChallengeEscrow.ClaimNotOpen.selector, id));
        registry.challengeInSnapshot{value: BOND}(id, ce, salt);
    }

    function test_challenge_frontRunnerCannotStealReward() public {
        uint256 id = _register(submitter, entries[1].digest);
        _judgeAll(id, _scores3(9_000, 9_000, 9_000));
        CounterExample memory ce = _counterExample(1, bytes32(0));
        bytes32 salt = keccak256("honest");
        vm.prank(challenger);
        registry.precommit(
            registry.challengeCommitment(
                challenger, id, ChallengeKind.InSnapshot, registry.evidenceHash(1, ce.pathHash, ce.digest, 0), salt
            )
        );
        vm.roll(block.number + 1);

        // Copy the honest challenger's pending transaction verbatim.
        vm.prank(outsider);
        vm.expectRevert(ChallengeEscrow.PrecommitMissingOrFresh.selector);
        registry.challengeInSnapshot{value: BOND}(id, ce, salt);

        vm.prank(challenger);
        registry.challengeInSnapshot{value: BOND}(id, ce, salt);
        assertEq(uint256(_claim(id).status), uint256(ClaimStatus.Overturned), "honest challenger wins");
    }

    function test_mechanicalOnlyLane() public {
        RubricParams memory p = defaultParams();
        p.arbiter = address(0);
        p.allowOutOfSnapshot = false;
        vm.prank(operator);
        bytes32 mech = registry.registerRubric(keccak256("mechanical lane"), p);

        uint256 novel = _registerUnder(submitter, NOVEL, mech);
        _judgeAll(novel, _scores3(9_000, 9_000, 9_000));

        CounterExample memory ce = _counterExample(0, keccak256("similar"));
        bytes32 salt = keccak256("s");
        vm.prank(challenger);
        registry.precommit(
            registry.challengeCommitment(
                challenger,
                novel,
                ChallengeKind.InSnapshot,
                registry.evidenceHash(ce.kind, ce.pathHash, ce.digest, ce.evidenceCid),
                salt
            )
        );
        vm.roll(block.number + 1);
        vm.prank(challenger);
        vm.expectRevert(ChallengeEscrow.NoArbiter.selector);
        registry.challengeInSnapshot{value: BOND}(novel, ce, salt);

        vm.prank(challenger);
        vm.expectRevert(ChallengeEscrow.OutOfSnapshotDisallowed.selector);
        registry.challengeOutOfSnapshot{value: params.outOfSnapshotBond}(novel, keccak256("x"), salt);

        uint256 dup = _registerUnder(submitter, entries[3].digest, mech);
        _judgeAll(dup, _scores3(9_000, 9_000, 9_000));
        _challengeInSnapshot(dup, challenger, 3, bytes32(0)); // exact duplicates need no arbiter
        assertEq(uint256(_claim(dup).status), uint256(ClaimStatus.Overturned), "mechanical path works");
    }

    function test_onlyArbiterRulesAndOnlyBeforeDeadline() public {
        uint256 id = _register(submitter, NOVEL);
        _judgeAll(id, _scores3(9_000, 9_000, 9_000));
        uint256 cid = _challengeInSnapshot(id, challenger, 0, keccak256("e"));

        vm.prank(gov); // governance has no override power either
        vm.expectRevert(ChallengeEscrow.NotArbiter.selector);
        registry.ruleOnChallenge(cid, true, bytes32(0));

        vm.roll(registry.getChallenge(cid).resolveBy);
        vm.prank(arbiter);
        vm.expectRevert(abi.encodeWithSelector(ChallengeEscrow.RulingWindowClosed.selector, cid));
        registry.ruleOnChallenge(cid, true, bytes32(0));
    }

    // ================================================================== liveness & griefing

    /// Silent arbiter: the defined fallback is "challenge fails without penalty, claim stands".
    function test_expiredChallenge_refundedAndClaimFinalizes() public {
        uint256 id = _register(submitter, NOVEL);
        _judgeAll(id, _scores3(9_000, 9_000, 9_000));
        vm.roll(_claim(id).challengeEnd - 2); // helper precommits, then rolls one block
        uint256 cid = _challengeInSnapshot(id, challenger, 0, keccak256("e")); // opened at the last block

        vm.expectRevert(abi.encodeWithSelector(NoveltyRegistry.NotFinalizable.selector, id));
        registry.finalize(id); // window closed, but the challenge is still live

        vm.expectRevert(abi.encodeWithSelector(ChallengeEscrow.ChallengeStillLive.selector, cid));
        registry.resolveStaleChallenge(cid);

        vm.roll(registry.getChallenge(cid).resolveBy);
        registry.finalize(id); // allowed even with the stale challenge still pending
        assertEq(uint256(_claim(id).status), uint256(ClaimStatus.Accepted), "claim stands");

        vm.prank(outsider);
        registry.resolveStaleChallenge(cid);
        assertEq(uint256(registry.getChallenge(cid).status), uint256(ChallengeStatus.Refunded), "refunded");
        assertEq(registry.owed(challenger), BOND, "no-fault refund");
        _assertConserved();
    }

    /// Bond griefing: many frivolous challenges cannot block finalization beyond the bounded resolution window
    /// and, once dismissed, they pay the submitter they delayed. There is no challenge cap to squat on.
    function test_bondGriefing_isBoundedAndCompensated() public {
        uint256 id = _register(submitter, NOVEL);
        _judgeAll(id, _scores3(9_000, 9_000, 9_000));
        uint256 n = 12;
        uint256[] memory ids = new uint256[](n);
        for (uint256 i = 0; i < n; ++i) {
            ids[i] = _challengeInSnapshot(id, outsider, i % entries.length, keccak256(abi.encode("spam", i)));
        }
        assertEq(uint256(_claim(id).pendingChallenges), n, "all pending");
        for (uint256 i = 0; i < n / 2; ++i) {
            vm.prank(arbiter);
            registry.ruleOnChallenge(ids[i], false, bytes32(0));
        }
        assertEq(registry.owed(submitter), n * BOND / 2, "dismissed spam pays the submitter");

        uint64 deadline = _claim(id).latestResolveBy;
        assertLe(deadline, _claim(id).challengeEnd + params.resolutionBlocks, "delay is bounded");
        vm.roll(deadline);
        registry.finalize(id); // remaining six never answered: still finalizes
        for (uint256 i = n / 2; i < n; ++i) {
            registry.resolveStaleChallenge(ids[i]);
        }
        assertEq(uint256(_claim(id).pendingChallenges), 0, "all closed");
        _assertConserved();
    }

    function test_mootChallengesRefundedAfterUphold() public {
        uint256 id = _register(submitter, NOVEL);
        _judgeAll(id, _scores3(9_000, 9_000, 9_000));
        uint256 a = _challengeInSnapshot(id, challenger, 0, keccak256("a"));
        uint256 b = _challengeOutOfSnapshot(id, outsider, keccak256("b"));
        uint256 c = _challengeInSnapshot(id, outsider, 4, keccak256("c"));

        vm.prank(arbiter);
        registry.ruleOnChallenge(a, true, keccak256("upheld"));
        assertEq(uint256(_claim(id).status), uint256(ClaimStatus.Overturned), "overturned");

        registry.resolveStaleChallenge(b); // moot: anyone can refund immediately
        vm.prank(arbiter);
        registry.ruleOnChallenge(c, false, bytes32(0)); // a ruling on a moot challenge refunds, never slashes
        assertEq(uint256(registry.getChallenge(c).status), uint256(ChallengeStatus.Refunded), "moot refund");
        assertEq(registry.owed(outsider), params.outOfSnapshotBond + BOND, "both moot bonds back");
        _assertConserved();
    }

    function test_finalize_preconditions() public {
        uint256 id = _register(submitter, NOVEL);
        _judgeAll(id, _scores3(9_000, 9_000, 9_000));
        vm.expectRevert(abi.encodeWithSelector(NoveltyRegistry.NotFinalizable.selector, id));
        registry.finalize(id);
        _toEnd(id);
        registry.finalize(id);
        vm.expectRevert(abi.encodeWithSelector(NoveltyRegistry.NotFinalizable.selector, id));
        registry.finalize(id);
    }

    // ================================================================== pull payments

    function test_withdraw_pullPayment() public {
        uint256 id = _register(submitter, NOVEL);
        _judgeAll(id, _scores3(9_000, 9_000, 9_000));
        _toEnd(id);
        registry.finalize(id);
        uint256 before = submitter.balance;
        vm.prank(submitter);
        registry.withdraw(payable(submitter));
        assertEq(submitter.balance - before, S, "paid");
        assertEq(registry.owed(submitter), 0, "cleared");
        vm.prank(submitter);
        vm.expectRevert(ChallengeEscrow.NothingToWithdraw.selector);
        registry.withdraw(payable(submitter));
        _assertConserved();
    }

    function test_withdraw_reentrancyBlocked() public {
        ReentrantReceiver evil = new ReentrantReceiver(registry);
        vm.deal(address(evil), 10 ether);
        bytes32 dup = entries[1].digest;
        uint256 id = _register(submitter, dup);
        _judgeAll(id, _scores3(9_000, 9_000, 9_000));
        _challengeInSnapshot(id, address(evil), 1, bytes32(0)); // evil earns bond + reward
        uint256 credit = registry.owed(address(evil));
        assertGe(credit, BOND, "credited");

        vm.expectRevert(ChallengeEscrow.TransferFailed.selector); // inner re-entry reverts => whole call reverts
        evil.pull();
        assertEq(registry.owed(address(evil)), credit, "credit untouched");

        evil.setReenter(false);
        evil.pull();
        assertEq(registry.owed(address(evil)), 0, "withdrawn exactly once");
        _assertConserved();
    }

    function test_withdraw_revertingRecipientCannotBlockSettlement() public {
        RevertingReceiver sink = new RevertingReceiver();
        vm.deal(address(sink), 10 ether);
        bytes32 salt = keccak256("s");
        vm.prank(address(sink));
        registry.precommit(registry.submissionCommitment(address(sink), NOVEL, salt));
        vm.roll(block.number + 1);
        vm.prank(address(sink));
        uint256 id = registry.register{value: S + params.judgeFee}(corpusRoot, NOVEL, rubricHash, salt);
        _judgeAll(id, _scores3(9_000, 9_000, 9_000));
        _toEnd(id);
        registry.finalize(id); // settles although the submitter cannot receive ETH

        vm.prank(judges[0]);
        registry.withdraw(payable(judges[0])); // others are unaffected
        vm.prank(address(sink));
        vm.expectRevert(ChallengeEscrow.TransferFailed.selector);
        registry.withdraw(payable(address(sink)));
        vm.prank(address(sink));
        registry.withdraw(payable(outsider)); // ...and it can always redirect its own credit
        _assertConserved();
    }

    function test_forceFedEth_sweptToTreasury() public {
        uint256 id = _register(submitter, NOVEL);
        new ForceSend{value: 3 ether}(payable(address(registry)));
        assertEq(address(registry).balance, registry.lockedEscrow() + registry.totalOwed() + 3 ether, "surplus");
        assertEq(registry.sweepSurplus(), 3 ether, "swept");
        assertEq(registry.owed(treasury), 3 ether, "treasury credited");
        _assertConserved();
        _judgeAll(id, _scores3(9_000, 9_000, 9_000));
        _toEnd(id);
        registry.finalize(id);
        _assertConserved();
    }

    function test_plainEthTransfersRejected() public {
        vm.prank(outsider);
        (bool ok,) = address(registry).call{value: 1 ether}("");
        assertFalse(ok, "no receive/fallback");
    }

    // ================================================================== governance cannot move existing claims

    function test_governanceChangesAreProspective() public {
        uint256 id = _register(submitter, NOVEL);
        address newTreasury = makeAddr("newTreasury");
        vm.startPrank(gov);
        registry.setProtocolFeeBps(2_000);
        registry.setTreasury(newTreasury);
        registry.setRubricEndorsement(rubricHash, true);
        vm.stopPrank();

        _judgeAll(id, _scores3(9_000, 9_000, 9_000));
        _toEnd(id);
        registry.finalize(id);
        assertEq(registry.owed(newTreasury), PF, "fee rate frozen at registration (5%), not the new 20%");
        assertEq(registry.owed(judges[0]), SHARE3, "judges unaffected");

        uint256 id2 = _register(submitter, keccak256("after the change"));
        assertEq(uint256(_claim(id2).protocolFeeBps), 2_000, "new claims use the new fee");
    }

    function test_governanceCapsAndAccess() public {
        vm.prank(gov);
        vm.expectRevert(abi.encodeWithSelector(NoveltyRegistry.FeeTooHigh.selector, uint256(2_001), uint256(2_000)));
        registry.setProtocolFeeBps(2_001);
        vm.prank(outsider);
        vm.expectRevert(NoveltyRegistry.NotGovernance.selector);
        registry.setProtocolFeeBps(1);

        address next = makeAddr("nextGov");
        vm.prank(gov);
        registry.transferGovernance(next);
        vm.prank(outsider);
        vm.expectRevert(NoveltyRegistry.NotPendingGovernance.selector);
        registry.acceptGovernance();
        vm.prank(next);
        registry.acceptGovernance();
        assertEq(registry.governance(), next, "two-step transfer");
    }
}
