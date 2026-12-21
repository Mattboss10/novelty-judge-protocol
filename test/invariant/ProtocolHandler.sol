// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

import {TestBase} from "../utils/TestBase.sol";
import {MerkleBuilder} from "../utils/MerkleBuilder.sol";
import {NoveltyRegistry} from "../../src/NoveltyRegistry.sol";
import {JudgeStaking} from "../../src/token/JudgeStaking.sol";
import {
    MAX_SCORE,
    Challenge,
    ChallengeKind,
    ChallengeStatus,
    Claim,
    ClaimStatus,
    CounterExample,
    RubricParams,
    VoteState
} from "../../src/NoveltyTypes.sol";

contract ForceFeeder {
    constructor(address payable target) payable {
        selfdestruct(target);
    }
}

/// @dev Drives random but always-valid protocol actions. Every action checks its own preconditions, so the
///      suite can run with fail_on_revert = true: any revert is a real bug.
contract ProtocolHandler is TestBase {
    struct Corpus {
        uint8[] kinds;
        bytes32[] pathHashes;
        bytes32[] digests;
        bytes32[] leaves;
        bytes32 root;
    }

    NoveltyRegistry public immutable registry;
    JudgeStaking public immutable staking;
    bytes32 public immutable rubricHash;
    address public immutable arbiter;
    RubricParams internal p;
    Corpus internal corpus;

    address[] public judges;
    address[] public submitters;
    address[] public challengers;
    address[] public accounts; // every address that can ever be credited

    uint256[] public claimIds;
    uint256[] public challengeIds;
    mapping(uint256 claimId => mapping(address judge => uint16)) internal intendedScore;
    uint256 internal nonce;

    // ghosts
    uint256 public ghostDeposits; // ETH sent into the registry by protocol calls
    uint256 public ghostWithdrawn; // ETH paid out by withdraw()
    uint256 public ghostForced; // ETH force-fed via SELFDESTRUCT
    uint256 public ghostSwept; // surplus booked by sweepSurplus()
    mapping(bytes4 => uint256) public calls;

    constructor(
        NoveltyRegistry registry_,
        JudgeStaking staking_,
        bytes32 rubricHash_,
        Corpus memory corpus_,
        address[] memory judges_,
        address[] memory submitters_,
        address[] memory challengers_,
        address[] memory passiveAccounts
    ) {
        registry = registry_;
        staking = staking_;
        rubricHash = rubricHash_;
        p = registry_.getRubric(rubricHash_);
        arbiter = p.arbiter;
        corpus = corpus_;
        judges = judges_;
        submitters = submitters_;
        challengers = challengers_;
        for (uint256 i = 0; i < judges_.length; ++i) {
            accounts.push(judges_[i]);
        }
        for (uint256 i = 0; i < submitters_.length; ++i) {
            accounts.push(submitters_[i]);
        }
        for (uint256 i = 0; i < challengers_.length; ++i) {
            accounts.push(challengers_[i]);
        }
        for (uint256 i = 0; i < passiveAccounts.length; ++i) {
            accounts.push(passiveAccounts[i]);
        }
    }

    // ================================================================================ actions

    function register(uint256 actorSeed, uint256 cidSeed) external {
        calls[msg.sig]++;
        address who = submitters[actorSeed % submitters.length];
        // One in three submissions is plagiarised: an exact duplicate of a corpus entry.
        bytes32 cid = cidSeed % 3 == 0
            ? corpus.digests[cidSeed % corpus.digests.length]
            : keccak256(abi.encode("novel", cidSeed % 64));
        if (registry.reservedBy(cid) != 0) return;
        bytes32 salt = keccak256(abi.encode(nonce++));
        vm.prank(who);
        registry.precommit(registry.submissionCommitment(who, cid, salt));
        vm.roll(block.number + 1);
        uint256 value = uint256(p.submitterStake) + p.judgeFee;
        vm.deal(who, who.balance + value);
        vm.prank(who);
        claimIds.push(registry.register{value: value}(_root(), cid, rubricHash, salt));
        ghostDeposits += value;
    }

    function commit(uint256 claimSeed, uint256 judgeSeed, uint16 score) external {
        calls[msg.sig]++;
        (bool found, uint256 id) = _pickClaim(claimSeed, 0);
        if (!found) return;
        Claim memory c = registry.getClaim(id);
        if (c.panelSize >= p.maxJudges) return;
        address judge = judges[judgeSeed % judges.length];
        if (registry.getVote(id, judge).state != VoteState.None) return;
        if (staking.freeStake(judge) < p.judgeTokenStake) return;
        score = uint16(bound(score, 0, MAX_SCORE));
        intendedScore[id][judge] = score;
        bytes32 commitment = registry.voteCommitment(id, judge, score, _salt(id, judge), bytes32(uint256(score)));
        vm.prank(judge);
        registry.commitVote(id, commitment);
    }

    function reveal(uint256 claimSeed, uint256 judgeSeed) external {
        calls[msg.sig]++;
        (bool found, uint256 id) = _pickClaim(claimSeed, 1);
        if (!found) return;
        address judge = judges[judgeSeed % judges.length];
        if (registry.getVote(id, judge).state != VoteState.Committed) return;
        uint16 score = intendedScore[id][judge];
        vm.prank(judge);
        registry.revealVote(id, score, _salt(id, judge), bytes32(uint256(score)));
    }

    function reportLeak(uint256 claimSeed, uint256 judgeSeed, uint256 reporterSeed) external {
        calls[msg.sig]++;
        (bool found, uint256 id) = _pickClaim(claimSeed, 0);
        if (!found) return;
        address judge = judges[judgeSeed % judges.length];
        if (registry.getVote(id, judge).state != VoteState.Committed) return;
        uint16 score = intendedScore[id][judge];
        vm.prank(challengers[reporterSeed % challengers.length]);
        registry.reportLeakedVote(id, judge, score, _salt(id, judge), bytes32(uint256(score)));
    }

    function challengeInSnapshot(uint256 claimSeed, uint256 actorSeed, uint256 entrySeed, bool preferExact) external {
        calls[msg.sig]++;
        (bool found, uint256 id) = _pickClaim(claimSeed, 2);
        if (!found) return;
        bytes32 cid = registry.getClaim(id).submissionCid;
        uint256 index = entrySeed % corpus.digests.length;
        if (preferExact) {
            for (uint256 i = 0; i < corpus.digests.length; ++i) {
                if (corpus.digests[i] == cid) index = i;
            }
        }
        CounterExample memory ce = CounterExample({
            kind: corpus.kinds[index],
            pathHash: corpus.pathHashes[index],
            digest: corpus.digests[index],
            proof: MerkleBuilder.proof(corpus.leaves, index),
            evidenceCid: keccak256(abi.encode("evidence", nonce))
        });
        address who = challengers[actorSeed % challengers.length];
        bytes32 salt = keccak256(abi.encode(nonce++));
        vm.prank(who);
        registry.precommit(
            registry.challengeCommitment(
                who,
                id,
                ChallengeKind.InSnapshot,
                registry.evidenceHash(ce.kind, ce.pathHash, ce.digest, ce.evidenceCid),
                salt
            )
        );
        vm.roll(block.number + 1);
        vm.deal(who, who.balance + p.challengeBond);
        vm.prank(who);
        challengeIds.push(registry.challengeInSnapshot{value: p.challengeBond}(id, ce, salt));
        ghostDeposits += p.challengeBond;
    }

    function challengeOutOfSnapshot(uint256 claimSeed, uint256 actorSeed) external {
        calls[msg.sig]++;
        (bool found, uint256 id) = _pickClaim(claimSeed, 2);
        if (!found) return;
        address who = challengers[actorSeed % challengers.length];
        bytes32 evidence = keccak256(abi.encode("oos", nonce));
        bytes32 salt = keccak256(abi.encode(nonce++));
        vm.prank(who);
        registry.precommit(
            registry.challengeCommitment(
                who, id, ChallengeKind.OutOfSnapshot, registry.evidenceHash(0, bytes32(0), bytes32(0), evidence), salt
            )
        );
        vm.roll(block.number + 1);
        vm.deal(who, who.balance + p.outOfSnapshotBond);
        vm.prank(who);
        challengeIds.push(registry.challengeOutOfSnapshot{value: p.outOfSnapshotBond}(id, evidence, salt));
        ghostDeposits += p.outOfSnapshotBond;
    }

    function rule(uint256 challengeSeed, bool upheld) external {
        calls[msg.sig]++;
        (bool found, uint256 cid) = _pickChallenge(challengeSeed, true);
        if (!found) return;
        vm.prank(arbiter);
        registry.ruleOnChallenge(cid, upheld, keccak256(abi.encode("ruling", cid)));
    }

    function resolveStale(uint256 challengeSeed) external {
        calls[msg.sig]++;
        (bool found, uint256 cid) = _pickChallenge(challengeSeed, false);
        if (!found) return;
        registry.resolveStaleChallenge(cid);
    }

    function finalize(uint256 claimSeed) external {
        calls[msg.sig]++;
        (bool found, uint256 id) = _pickClaim(claimSeed, 3);
        if (!found) return;
        registry.finalize(id);
    }

    function withdraw(uint256 accountSeed) external {
        calls[msg.sig]++;
        address who = accounts[accountSeed % accounts.length];
        uint256 amount = registry.owed(who);
        if (amount == 0) return;
        vm.prank(who);
        registry.withdraw(payable(who));
        ghostWithdrawn += amount;
    }

    function advance(uint256 blocks) external {
        calls[msg.sig]++;
        vm.roll(block.number + bound(blocks, 1, 12));
    }

    function forceFeed(uint256 amount) external {
        calls[msg.sig]++;
        amount = bound(amount, 1, 5 ether);
        vm.deal(address(this), address(this).balance + amount);
        new ForceFeeder{value: amount}(payable(address(registry)));
        ghostForced += amount;
    }

    function sweep() external {
        calls[msg.sig]++;
        ghostSwept += registry.sweepSurplus();
    }

    function restake(uint256 judgeSeed, uint256 amount) external {
        calls[msg.sig]++;
        address judge = judges[judgeSeed % judges.length];
        uint256 free = staking.freeStake(judge);
        if (free == 0) return;
        amount = bound(amount, 1, free);
        vm.startPrank(judge);
        staking.unstake(amount, judge);
        staking.stake(amount);
        vm.stopPrank();
    }

    // ================================================================================ liveness drain

    /// Settles every claim and pays out every account, proving no value can get stuck.
    function drain() external {
        vm.roll(block.number + uint256(p.commitBlocks) + p.revealBlocks + p.challengeBlocks + p.resolutionBlocks + 2);
        for (uint256 i = 0; i < claimIds.length; ++i) {
            Claim memory c = registry.getClaim(claimIds[i]);
            if (c.status == ClaimStatus.Open) registry.finalize(claimIds[i]);
        }
        for (uint256 i = 0; i < challengeIds.length; ++i) {
            if (registry.getChallenge(challengeIds[i]).status == ChallengeStatus.Pending) {
                registry.resolveStaleChallenge(challengeIds[i]);
            }
        }
        ghostSwept += registry.sweepSurplus();
        for (uint256 i = 0; i < accounts.length; ++i) {
            uint256 amount = registry.owed(accounts[i]);
            if (amount == 0) continue;
            vm.prank(accounts[i]);
            registry.withdraw(payable(accounts[i]));
            ghostWithdrawn += amount;
        }
    }

    // ================================================================================ views for invariants

    function claimCount() external view returns (uint256) {
        return claimIds.length;
    }

    function challengeCountTracked() external view returns (uint256) {
        return challengeIds.length;
    }

    function accountCount() external view returns (uint256) {
        return accounts.length;
    }

    function judgeCount() external view returns (uint256) {
        return judges.length;
    }

    // ================================================================================ internals

    function _root() internal view returns (bytes32) {
        return corpus.root;
    }

    function _salt(uint256 id, address judge) internal pure returns (bytes32) {
        return keccak256(abi.encode("inv-vote", id, judge));
    }

    /// phase: 0 commit, 1 reveal, 2 challenge (with room for the precommit block), 3 finalizable
    function _pickClaim(uint256 seed, uint8 phase) internal view returns (bool, uint256) {
        uint256 n = claimIds.length;
        if (n == 0) return (false, 0);
        uint256 start = seed % n;
        for (uint256 k = 0; k < n; ++k) {
            uint256 id = claimIds[(start + k) % n];
            Claim memory c = registry.getClaim(id);
            if (c.status != ClaimStatus.Open) continue;
            uint256 b = block.number;
            if (phase == 0 && b < c.commitEnd) return (true, id);
            if (phase == 1 && b >= c.commitEnd && b < c.revealEnd) return (true, id);
            if (phase == 2 && b >= c.revealEnd && b + 1 < c.challengeEnd) return (true, id);
            if (phase == 3 && b >= c.challengeEnd && (c.pendingChallenges == 0 || b >= c.latestResolveBy)) {
                return (true, id);
            }
        }
        return (false, 0);
    }

    /// live: pending and still rulable by the arbiter; otherwise pending and stale (refundable by anyone)
    function _pickChallenge(uint256 seed, bool live) internal view returns (bool, uint256) {
        uint256 n = challengeIds.length;
        if (n == 0) return (false, 0);
        uint256 start = seed % n;
        for (uint256 k = 0; k < n; ++k) {
            uint256 cid = challengeIds[(start + k) % n];
            Challenge memory ch = registry.getChallenge(cid);
            if (ch.status != ChallengeStatus.Pending) continue;
            bool open = registry.getClaim(ch.claimId).status == ClaimStatus.Open;
            bool beforeDeadline = block.number < ch.resolveBy;
            if (live && beforeDeadline) return (true, cid);
            if (!live && (!open || !beforeDeadline)) return (true, cid);
        }
        return (false, 0);
    }

    receive() external payable {}
}
