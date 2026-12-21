// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

import {ProtocolFixture} from "./utils/ProtocolFixture.sol";
import {NoveltyRegistry} from "../src/NoveltyRegistry.sol";
import {ChallengeEscrow} from "../src/ChallengeEscrow.sol";
import {JudgeStaking} from "../src/token/JudgeStaking.sol";
import {MAX_SCORE, Claim, ClaimStatus, Phase, RubricParams, Vote, VoteState} from "../src/NoveltyTypes.sol";

contract NoveltyRegistryTest is ProtocolFixture {
    // ================================================================== registration & frozen binding

    function test_register_bindsFrozenTuple() public {
        uint256 id = _register(submitter, NOVEL);
        Claim memory c = _claim(id);
        assertEq(c.corpusRoot, corpusRoot, "corpusRoot");
        assertEq(c.submissionCid, NOVEL, "submissionCid");
        assertEq(c.rubricHash, rubricHash, "rubricHash");
        assertEq(uint256(c.snapshotBlock), SNAPSHOT_BLOCK, "snapshotBlock comes from the corpus, not the caller");
        assertEq(c.submitter, submitter, "submitter");
        assertEq(uint256(c.status), uint256(ClaimStatus.Open), "status");
        assertEq(uint256(c.commitEnd), block.number + params.commitBlocks, "commitEnd");
        assertEq(uint256(c.revealEnd), uint256(c.commitEnd) + params.revealBlocks, "revealEnd");
        assertEq(uint256(c.challengeEnd), uint256(c.revealEnd) + params.challengeBlocks, "challengeEnd");
        assertEq(uint256(c.protocolFeeBps), PROTOCOL_FEE_BPS, "fee snapshot");
        assertEq(uint256(c.pool), params.submitterStake + params.judgeFee, "pool");
        assertEq(registry.reservedBy(NOVEL), id, "reservation");
        assertEq(
            registry.claimKeyOf(id),
            keccak256(abi.encode(corpusRoot, NOVEL, rubricHash, uint64(SNAPSHOT_BLOCK))),
            "claimKey = hash of the frozen tuple"
        );
        _assertConserved();
    }

    function test_register_requiresPrecommitFromEarlierBlock() public {
        bytes32 salt = keccak256("s");
        uint256 value = params.submitterStake + params.judgeFee;

        vm.prank(submitter);
        vm.expectRevert(ChallengeEscrow.PrecommitMissingOrFresh.selector);
        registry.register{value: value}(corpusRoot, NOVEL, rubricHash, salt); // no precommit at all

        vm.prank(submitter);
        registry.precommit(registry.submissionCommitment(submitter, NOVEL, salt));
        vm.prank(submitter);
        vm.expectRevert(ChallengeEscrow.PrecommitMissingOrFresh.selector);
        registry.register{value: value}(corpusRoot, NOVEL, rubricHash, salt); // same block

        vm.roll(block.number + 1);
        vm.prank(submitter);
        registry.register{value: value}(corpusRoot, NOVEL, rubricHash, salt);
    }

    /// A mempool watcher copies the victim's register() calldata. It cannot succeed: the commitment binds
    /// msg.sender, and a commitment made after seeing the transaction lands too late.
    function test_register_frontRunnerCannotStealPriority() public {
        bytes32 salt = keccak256("victim salt");
        uint256 value = params.submitterStake + params.judgeFee;
        vm.prank(submitter);
        registry.precommit(registry.submissionCommitment(submitter, NOVEL, salt));
        vm.roll(block.number + 5);

        // Attacker replays the exact calldata.
        vm.prank(outsider);
        vm.expectRevert(ChallengeEscrow.PrecommitMissingOrFresh.selector);
        registry.register{value: value}(corpusRoot, NOVEL, rubricHash, salt);

        // Attacker commits in the same block it saw the transaction: still too fresh.
        vm.prank(outsider);
        registry.precommit(registry.submissionCommitment(outsider, NOVEL, salt));
        vm.prank(outsider);
        vm.expectRevert(ChallengeEscrow.PrecommitMissingOrFresh.selector);
        registry.register{value: value}(corpusRoot, NOVEL, rubricHash, salt);

        // Victim's transaction is mined; from now on the digest is reserved.
        vm.prank(submitter);
        uint256 id = registry.register{value: value}(corpusRoot, NOVEL, rubricHash, salt);
        vm.roll(block.number + 1);
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(NoveltyRegistry.SubmissionReserved.selector, id));
        registry.register{value: value}(corpusRoot, NOVEL, rubricHash, salt);
    }

    function test_register_validatesInputs() public {
        bytes32 salt = keccak256("s");
        uint256 value = params.submitterStake + params.judgeFee;
        vm.prank(submitter);
        registry.precommit(registry.submissionCommitment(submitter, NOVEL, salt));
        vm.roll(block.number + 1);

        vm.startPrank(submitter);
        vm.expectRevert(abi.encodeWithSelector(NoveltyRegistry.UnknownRubric.selector, bytes32(uint256(1))));
        registry.register{value: value}(corpusRoot, NOVEL, bytes32(uint256(1)), salt);

        vm.expectRevert(NoveltyRegistry.UnknownCorpus.selector);
        registry.register{value: value}(keccak256("unpublished root"), NOVEL, rubricHash, salt);

        vm.expectRevert(abi.encodeWithSelector(ChallengeEscrow.WrongPayment.selector, value, value - 1));
        registry.register{value: value - 1}(corpusRoot, NOVEL, rubricHash, salt);

        vm.expectRevert(NoveltyRegistry.InvalidSubmission.selector);
        registry.register{value: value}(corpusRoot, bytes32(0), rubricHash, salt);
        vm.stopPrank();
    }

    function test_register_corpusMustComeFromTheRubricsCurator() public {
        bytes32 otherRoot = keccak256("outsider corpus");
        vm.prank(outsider);
        registry.publishCorpus(otherRoot, SNAPSHOT_BLOCK, MANIFEST_CID); // published, but not by the lane's curator
        bytes32 salt = keccak256("s");
        vm.prank(submitter);
        registry.precommit(registry.submissionCommitment(submitter, NOVEL, salt));
        vm.roll(block.number + 1);
        vm.prank(submitter);
        vm.expectRevert(NoveltyRegistry.UnknownCorpus.selector);
        registry.register{value: params.submitterStake + params.judgeFee}(otherRoot, NOVEL, rubricHash, salt);
    }

    function test_register_rejectsStaleCorpus() public {
        vm.roll(uint256(SNAPSHOT_BLOCK) + params.maxCorpusAge - 1);
        _register(submitter, NOVEL); // helper rolls one block: registers exactly at the age limit, which is fine

        bytes32 cid = keccak256("later idea");
        bytes32 salt = keccak256("s2");
        vm.prank(submitter);
        registry.precommit(registry.submissionCommitment(submitter, cid, salt));
        vm.roll(block.number + 1);
        vm.prank(submitter);
        vm.expectRevert(
            abi.encodeWithSelector(
                NoveltyRegistry.CorpusTooOld.selector, block.number - SNAPSHOT_BLOCK, params.maxCorpusAge
            )
        );
        registry.register{value: params.submitterStake + params.judgeFee}(corpusRoot, cid, rubricHash, salt);
    }

    function test_retirement_isProspectiveOnly() public {
        uint256 id = _register(submitter, NOVEL);
        vm.prank(operator);
        registry.retireRubric(rubricHash);
        vm.prank(curator);
        registry.retireCorpus(corpusRoot);

        // The open claim keeps running on its frozen tuple...
        _judgeAll(id, _scores3(9_000, 9_000, 9_000));
        _toEnd(id);
        registry.finalize(id);
        assertEq(uint256(_claim(id).status), uint256(ClaimStatus.Accepted), "existing claim unaffected");

        // ...but no new claim can bind to the retired rubric.
        bytes32 cid = keccak256("new idea");
        bytes32 salt = keccak256("s");
        vm.prank(submitter);
        registry.precommit(registry.submissionCommitment(submitter, cid, salt));
        vm.roll(block.number + 1);
        vm.prank(submitter);
        vm.expectRevert(abi.encodeWithSelector(NoveltyRegistry.RubricIsRetired.selector, rubricHash));
        registry.register{value: params.submitterStake + params.judgeFee}(corpusRoot, cid, rubricHash, salt);
    }

    function test_reservation_releasedUnlessAccepted() public {
        uint256 id = _register(submitter, NOVEL);
        _judgeAll(id, _scores3(1_000, 2_000, 9_000)); // rejected
        _toEnd(id);
        registry.finalize(id);
        assertEq(uint256(_claim(id).status), uint256(ClaimStatus.Rejected), "rejected");
        assertEq(registry.reservedBy(NOVEL), 0, "released after rejection");

        uint256 id2 = _register(submitter, NOVEL); // may resubmit
        _judgeAll(id2, _scores3(9_000, 9_000, 1_000));
        _toEnd(id2);
        registry.finalize(id2);
        assertEq(uint256(_claim(id2).status), uint256(ClaimStatus.Accepted), "accepted");
        assertEq(registry.reservedBy(NOVEL), id2, "accepted claims keep the reservation forever");
    }

    // ================================================================== rubrics / lanes

    function test_rubricHash_commitsToParameters() public {
        RubricParams memory p = defaultParams();
        assertEq(registry.rubricHashOf(RUBRIC_DOC, p), rubricHash, "hash recomputes");
        p.threshold = 0; // a squatter wants a laxer lane under the same document
        bytes32 laxHash = registry.rubricHashOf(RUBRIC_DOC, p);
        assertNotEq(laxHash, rubricHash, "different parameters => different rubric hash");

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(NoveltyRegistry.RubricExists.selector, rubricHash));
        registry.registerRubric(RUBRIC_DOC, defaultParams());
    }

    function test_rubric_operatorMustBeCaller() public {
        vm.prank(outsider);
        vm.expectRevert(NoveltyRegistry.NotOperator.selector);
        registry.registerRubric(RUBRIC_DOC, defaultParams());
    }

    function test_rubric_validation() public {
        _expectInvalidRubric(1, _withCurator(address(0)));
        RubricParams memory p = defaultParams();
        p.threshold = MAX_SCORE + 1;
        _expectInvalidRubric(2, p);
        p = defaultParams();
        p.minReveals = 0;
        _expectInvalidRubric(3, p);
        p = defaultParams();
        p.minReveals = 6; // > maxJudges
        _expectInvalidRubric(3, p);
        p = defaultParams();
        p.maxJudges = 33;
        _expectInvalidRubric(3, p);
        p = defaultParams();
        p.revealBlocks = 0;
        _expectInvalidRubric(4, p);
        p = defaultParams();
        p.maxCorpusAge = 0;
        _expectInvalidRubric(5, p);
        p = defaultParams();
        p.challengerRewardBps = 10_001;
        _expectInvalidRubric(6, p);
        p = defaultParams();
        p.operatorFeeBps = 5_001;
        _expectInvalidRubric(7, p);
        p = defaultParams();
        p.arbiter = address(0); // out-of-snapshot allowed but nobody to decide it
        _expectInvalidRubric(8, p);
    }

    function _withCurator(address c) internal view returns (RubricParams memory p) {
        p = defaultParams();
        p.corpusCurator = c;
    }

    function _expectInvalidRubric(uint8 code, RubricParams memory p) internal {
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(NoveltyRegistry.InvalidRubric.selector, code));
        registry.registerRubric(RUBRIC_DOC, p);
    }

    // ================================================================== commit phase

    function test_commit_locksTokenStake() public {
        uint256 id = _register(submitter, NOVEL);
        _commit(id, judges[0], 7_000);
        assertEq(staking.lockedStake(judges[0]), JUDGE_STAKE, "locked");
        assertEq(staking.freeStake(judges[0]), JUDGE_BALANCE - JUDGE_STAKE, "free");
        assertEq(uint256(_claim(id).panelSize), 1, "panel size");
        assertEq(uint256(registry.getVote(id, judges[0]).state), uint256(VoteState.Committed), "state");
    }

    function test_commit_accessRules() public {
        uint256 id = _register(submitter, NOVEL);
        bytes32 c = keccak256("c");

        vm.prank(outsider);
        vm.expectRevert(NoveltyRegistry.NotPanelist.selector);
        registry.commitVote(id, c);

        vm.prank(operator);
        registry.setPanelist(submitter, true);
        vm.prank(submitter);
        vm.expectRevert(NoveltyRegistry.SubmitterCannotJudge.selector);
        registry.commitVote(id, c);

        vm.prank(judges[0]);
        registry.commitVote(id, c);
        vm.prank(judges[0]);
        vm.expectRevert(NoveltyRegistry.AlreadyCommitted.selector);
        registry.commitVote(id, c);
    }

    function test_commit_panelCap() public {
        uint256 id = _register(submitter, NOVEL);
        for (uint256 i = 0; i < 5; ++i) {
            _commit(id, judges[i], 7_000);
        }
        address extra = makeAddr("judge5");
        _fundJudge(extra, JUDGE_BALANCE);
        vm.prank(operator);
        registry.setPanelist(extra, true);
        vm.prank(extra);
        vm.expectRevert(NoveltyRegistry.PanelFull.selector);
        registry.commitVote(id, keccak256("c"));
    }

    function test_commit_requiresFreeTokenStake() public {
        uint256 id = _register(submitter, NOVEL);
        address poor = makeAddr("poorJudge");
        _fundJudge(poor, JUDGE_STAKE - 1);
        vm.prank(operator);
        registry.setPanelist(poor, true);
        vm.prank(poor);
        vm.expectRevert(
            abi.encodeWithSelector(JudgeStaking.InsufficientFreeStake.selector, JUDGE_STAKE - 1, JUDGE_STAKE)
        );
        registry.commitVote(id, keccak256("c"));
    }

    function test_commit_closedAtCommitEnd() public {
        uint256 id = _register(submitter, NOVEL);
        _toReveal(id);
        vm.prank(judges[0]);
        vm.expectRevert(abi.encodeWithSelector(NoveltyRegistry.NotInCommitPhase.selector, id));
        registry.commitVote(id, keccak256("c"));
    }

    // ================================================================== reveal phase

    function test_reveal_recordsVote() public {
        uint256 id = _register(submitter, NOVEL);
        _commit(id, judges[0], 7_000);
        _toReveal(id);
        _reveal(id, judges[0], 7_000);
        Vote memory v = registry.getVote(id, judges[0]);
        assertEq(uint256(v.state), uint256(VoteState.Revealed), "revealed");
        assertEq(uint256(v.score), 7_000, "score");
        assertEq(v.rationaleHash, _rationale(judges[0]), "rationale");
        assertEq(uint256(_claim(id).reveals), 1, "reveals");
        assertEq(uint256(_claim(id).approvals), 1, "7000 >= threshold 6000");
    }

    function test_reveal_tooEarly() public {
        uint256 id = _register(submitter, NOVEL);
        _commit(id, judges[0], 7_000);
        vm.prank(judges[0]);
        vm.expectRevert(abi.encodeWithSelector(NoveltyRegistry.NotInRevealPhase.selector, id));
        registry.revealVote(id, 7_000, _voteSalt(id, judges[0]), _rationale(judges[0]));
    }

    function test_reveal_lateRevealReverts() public {
        uint256 id = _register(submitter, NOVEL);
        _commit(id, judges[0], 7_000);
        vm.roll(_claim(id).revealEnd); // first block after the reveal window
        vm.prank(judges[0]);
        vm.expectRevert(abi.encodeWithSelector(NoveltyRegistry.NotInRevealPhase.selector, id));
        registry.revealVote(id, 7_000, _voteSalt(id, judges[0]), _rationale(judges[0]));
    }

    function test_reveal_lastBlockOfWindowWorks() public {
        uint256 id = _register(submitter, NOVEL);
        _commit(id, judges[0], 7_000);
        vm.roll(_claim(id).revealEnd - 1);
        _reveal(id, judges[0], 7_000);
    }

    function test_reveal_mismatchedPreimageReverts() public {
        uint256 id = _register(submitter, NOVEL);
        _commit(id, judges[0], 7_000);
        _toReveal(id);
        vm.startPrank(judges[0]);
        vm.expectRevert(NoveltyRegistry.CommitmentMismatch.selector);
        registry.revealVote(id, 7_000, keccak256("wrong salt"), _rationale(judges[0]));
        vm.expectRevert(NoveltyRegistry.CommitmentMismatch.selector);
        registry.revealVote(id, 7_001, _voteSalt(id, judges[0]), _rationale(judges[0]));
        vm.expectRevert(NoveltyRegistry.CommitmentMismatch.selector);
        registry.revealVote(id, 7_000, _voteSalt(id, judges[0]), keccak256("other rationale"));
        vm.stopPrank();
    }

    function test_reveal_scoreOutOfRange() public {
        uint256 id = _register(submitter, NOVEL);
        uint16 bad = MAX_SCORE + 1;
        _commit(id, judges[0], bad);
        _toReveal(id);
        vm.prank(judges[0]);
        vm.expectRevert(abi.encodeWithSelector(NoveltyRegistry.ScoreOutOfRange.selector, bad));
        registry.revealVote(id, bad, _voteSalt(id, judges[0]), _rationale(judges[0]));
    }

    function test_reveal_cannotRevealTwice() public {
        uint256 id = _register(submitter, NOVEL);
        _commit(id, judges[0], 7_000);
        _toReveal(id);
        _reveal(id, judges[0], 7_000);
        vm.prank(judges[0]);
        vm.expectRevert(NoveltyRegistry.NotCommitted.selector);
        registry.revealVote(id, 7_000, _voteSalt(id, judges[0]), _rationale(judges[0]));
    }

    /// Classic commit-reveal copying: judge1 commits judge0's commitment hash during the commit phase, then
    /// front-runs or copies judge0's reveal. The commitment binds the judge address, so this never verifies.
    function test_reveal_copiedCommitmentCannotBeRevealed() public {
        uint256 id = _register(submitter, NOVEL);
        _commit(id, judges[0], 9_000);
        bytes32 victimCommitment = registry.getVote(id, judges[0]).commitment;
        vm.prank(judges[1]);
        registry.commitVote(id, victimCommitment); // copy
        _toReveal(id);
        _reveal(id, judges[0], 9_000); // victim's preimage is now public
        vm.prank(judges[1]);
        vm.expectRevert(NoveltyRegistry.CommitmentMismatch.selector);
        registry.revealVote(id, 9_000, _voteSalt(id, judges[0]), _rationale(judges[0]));
    }

    /// A judge reusing a preimage across claims (or a third party replaying it) fails: claimId and the frozen
    /// tuple are part of the commitment.
    function test_reveal_replayAcrossClaimsFails() public {
        uint256 a = _register(submitter, NOVEL);
        uint256 b = _register(submitter, keccak256("second idea"));
        bytes32 salt = keccak256("reused");
        bytes32 commitA = registry.voteCommitment(a, judges[0], 8_000, salt, bytes32(0));
        vm.startPrank(judges[0]);
        registry.commitVote(a, commitA);
        registry.commitVote(b, commitA); // same bytes on another claim
        vm.stopPrank();
        vm.roll(_claim(b).commitEnd);
        vm.startPrank(judges[0]);
        registry.revealVote(a, 8_000, salt, bytes32(0));
        vm.expectRevert(NoveltyRegistry.CommitmentMismatch.selector);
        registry.revealVote(b, 8_000, salt, bytes32(0));
        vm.stopPrank();
    }

    function testFuzz_commitmentBindsEveryField(uint16 score, bytes32 salt, bytes32 rationale, uint8 field) public {
        uint256 id = _register(submitter, NOVEL);
        uint256 id2 = _register(submitter, keccak256("other"));
        bytes32 base = registry.voteCommitment(id, judges[0], score, salt, rationale);
        bytes32 mutated;
        field = uint8(bound(field, 0, 4));
        if (field == 0) mutated = registry.voteCommitment(id2, judges[0], score, salt, rationale);
        if (field == 1) mutated = registry.voteCommitment(id, judges[1], score, salt, rationale);
        if (field == 2) mutated = registry.voteCommitment(id, judges[0], score ^ 1, salt, rationale);
        if (field == 3) mutated = registry.voteCommitment(id, judges[0], score, salt ^ bytes32(uint256(1)), rationale);
        if (field == 4) {
            mutated = registry.voteCommitment(id, judges[0], score, salt, rationale ^ bytes32(uint256(1)));
        }
        assertNotEq(base, mutated, "every field is bound");
    }

    // ================================================================== leak slashing

    function test_leakedVote_slashesJudgeAndPaysReporter() public {
        uint256 id = _register(submitter, NOVEL);
        _commit(id, judges[0], 9_000);
        uint256 treasuryBefore = token.balanceOf(treasury);

        vm.prank(outsider); // e.g. a vote buyer who was handed the preimage
        registry.reportLeakedVote(id, judges[0], 9_000, _voteSalt(id, judges[0]), _rationale(judges[0]));

        assertEq(uint256(registry.getVote(id, judges[0]).state), uint256(VoteState.Leaked), "leaked");
        assertEq(staking.lockedStake(judges[0]), 0, "stake gone");
        assertEq(token.balanceOf(outsider), JUDGE_STAKE / 2, "reporter bounty");
        assertEq(token.balanceOf(treasury) - treasuryBefore, JUDGE_STAKE / 2, "treasury share");

        _toReveal(id);
        vm.prank(judges[0]);
        vm.expectRevert(NoveltyRegistry.NotCommitted.selector);
        registry.revealVote(id, 9_000, _voteSalt(id, judges[0]), _rationale(judges[0]));
    }

    function test_leakedVote_wrongPreimageOrAfterCommitPhaseReverts() public {
        uint256 id = _register(submitter, NOVEL);
        _commit(id, judges[0], 9_000);
        vm.prank(outsider);
        vm.expectRevert(NoveltyRegistry.CommitmentMismatch.selector);
        registry.reportLeakedVote(id, judges[0], 8_999, _voteSalt(id, judges[0]), _rationale(judges[0]));

        _toReveal(id); // preimages are public from here on: nothing to report
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(NoveltyRegistry.NotInCommitPhase.selector, id));
        registry.reportLeakedVote(id, judges[0], 9_000, _voteSalt(id, judges[0]), _rationale(judges[0]));
    }

    function test_leakedJudge_excludedFromSettlement() public {
        uint256 id = _register(submitter, NOVEL);
        for (uint256 i = 0; i < 4; ++i) {
            _commit(id, judges[i], 9_000);
        }
        vm.prank(outsider);
        registry.reportLeakedVote(id, judges[3], 9_000, _voteSalt(id, judges[3]), _rationale(judges[3]));
        _toReveal(id);
        for (uint256 i = 0; i < 3; ++i) {
            _reveal(id, judges[i], 9_000);
        }
        _toEnd(id);
        registry.finalize(id);
        assertEq(uint256(_claim(id).status), uint256(ClaimStatus.Accepted), "accepted");
        assertEq(registry.owed(judges[3]), 0, "leaked judge earns nothing");
        _assertConserved();
    }

    // ================================================================== phases & views

    function test_phaseTransitions() public {
        assertEq(uint256(registry.phaseOf(1)), uint256(Phase.None), "none");
        uint256 id = _register(submitter, NOVEL);
        assertEq(uint256(registry.phaseOf(id)), uint256(Phase.Commit), "commit");
        _toReveal(id);
        assertEq(uint256(registry.phaseOf(id)), uint256(Phase.Reveal), "reveal");
        _toChallenge(id);
        assertEq(uint256(registry.phaseOf(id)), uint256(Phase.Challenge), "challenge");
        _toEnd(id);
        assertEq(uint256(registry.phaseOf(id)), uint256(Phase.Finalizable), "finalizable");
        registry.finalize(id);
        assertEq(uint256(registry.phaseOf(id)), uint256(Phase.Settled), "settled");
    }

    /// The lower median is >= threshold exactly when a strict majority approves (the rule settlement uses).
    function testFuzz_medianAgreesWithMajorityRule(uint16[5] memory raw, uint8 n) public {
        n = uint8(bound(n, 1, 5));
        uint256 id = _register(submitter, NOVEL);
        uint16[] memory scores = new uint16[](n);
        uint256 approvals;
        for (uint256 i = 0; i < n; ++i) {
            scores[i] = uint16(bound(raw[i], 0, MAX_SCORE));
            if (scores[i] >= params.threshold) approvals++;
        }
        _judgeAll(id, scores);
        (uint16 median, uint256 count) = lens.lowerMedianScore(registry, id);
        assertEq(count, n, "count");
        assertEq(median >= params.threshold, approvals * 2 > n, "median rule == strict-majority rule");
    }
}
