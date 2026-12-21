// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

import {TestBase} from "./TestBase.sol";
import {MerkleBuilder} from "./MerkleBuilder.sol";
import {NoveltyRegistry} from "../../src/NoveltyRegistry.sol";
import {NoveltyToken} from "../../src/token/NoveltyToken.sol";
import {JudgeStaking} from "../../src/token/JudgeStaking.sol";
import {NoveltyLens} from "../../src/periphery/NoveltyLens.sol";
import {CorpusMerkle} from "../../src/libraries/CorpusMerkle.sol";
import {ENTRY_FILE, ENTRY_TREE, ChallengeKind, Claim, CounterExample, RubricParams} from "../../src/NoveltyTypes.sol";

/// @dev Deploys the full protocol with a small Solidity-built corpus, a funded cast of actors, one lane
///      (rubric + panel) and helpers that drive the claim state machine.
abstract contract ProtocolFixture is TestBase {
    struct Entry {
        uint8 kind;
        bytes32 pathHash;
        bytes32 digest;
    }

    uint256 internal constant SUPPLY = 1_000_000_000e18;
    uint96 internal constant JUDGE_STAKE = 100e18;
    uint256 internal constant JUDGE_BALANCE = 1_000e18;
    uint16 internal constant PROTOCOL_FEE_BPS = 500;
    uint64 internal constant SNAPSHOT_BLOCK = 99;
    bytes32 internal constant RUBRIC_DOC = keccak256("rubric: software novelty v1");
    bytes32 internal constant MANIFEST_CID = keccak256("manifest");
    bytes32 internal constant NOVEL = keccak256("a genuinely new idea");

    NoveltyToken internal token;
    JudgeStaking internal staking;
    NoveltyRegistry internal registry;
    NoveltyLens internal lens;

    address internal gov;
    address internal treasury;
    address internal operator;
    address internal curator;
    address internal arbiter;
    address internal submitter;
    address internal challenger;
    address internal outsider;
    address[] internal judges;

    Entry[] internal entries;
    bytes32[] internal leaves;
    bytes32 internal corpusRoot;
    bytes32 internal rubricHash;
    RubricParams internal params;

    function setUp() public virtual {
        vm.roll(100);
        gov = makeAddr("gov");
        treasury = makeAddr("treasury");
        operator = makeAddr("operator");
        curator = makeAddr("curator");
        arbiter = makeAddr("arbiter");
        submitter = makeAddr("submitter");
        challenger = makeAddr("challenger");
        outsider = makeAddr("outsider");
        for (uint256 i = 0; i < 5; ++i) {
            judges.push(makeAddr(string.concat("judge", vm.toString(i))));
        }

        token = new NoveltyToken("Novelty Protocol Token", "NOVL", address(this), SUPPLY);
        staking = new JudgeStaking(token);
        registry = new NoveltyRegistry(gov, treasury, staking, PROTOCOL_FEE_BPS);
        staking.bindRegistry(address(registry));
        lens = new NoveltyLens();

        vm.deal(submitter, 100 ether);
        vm.deal(challenger, 100 ether);
        vm.deal(outsider, 100 ether);
        for (uint256 i = 0; i < judges.length; ++i) {
            _fundJudge(judges[i], JUDGE_BALANCE);
            vm.prank(operator);
            registry.setPanelist(judges[i], true);
        }

        _buildCorpus();
        vm.prank(curator);
        registry.publishCorpus(corpusRoot, SNAPSHOT_BLOCK, MANIFEST_CID);

        params = defaultParams();
        vm.prank(operator);
        rubricHash = registry.registerRubric(RUBRIC_DOC, params);
    }

    function defaultParams() internal view returns (RubricParams memory p) {
        p = RubricParams({
            operator: operator,
            arbiter: arbiter,
            corpusCurator: curator,
            threshold: 6_000,
            minReveals: 3,
            maxJudges: 5,
            challengerRewardBps: 5_000,
            operatorFeeBps: 1_000,
            allowOutOfSnapshot: true,
            commitBlocks: 10,
            revealBlocks: 10,
            challengeBlocks: 20,
            resolutionBlocks: 15,
            maxCorpusAge: 1_000,
            submitterStake: 1 ether,
            judgeFee: 0.3 ether,
            challengeBond: 0.2 ether,
            outOfSnapshotBond: 0.5 ether,
            judgeTokenStake: JUDGE_STAKE
        });
    }

    function _fundJudge(address judge, uint256 amount) internal {
        assertTrue(token.transfer(judge, amount), "transfer");
        vm.startPrank(judge);
        token.approve(address(staking), type(uint256).max);
        staking.stake(amount);
        vm.stopPrank();
    }

    /// Five entries (odd count exercises node promotion). entries[1] doubles as an "exact duplicate" submission.
    function _buildCorpus() internal {
        _addEntry(ENTRY_FILE, "papers/a.txt", keccak256("prior art A"));
        _addEntry(ENTRY_FILE, "papers/b.md", keccak256("prior art B"));
        _addEntry(ENTRY_TREE, "repos/x", keccak256("prior art repo X"));
        _addEntry(ENTRY_FILE, "notes/c.json", keccak256("prior art C"));
        _addEntry(ENTRY_FILE, "notes/d.txt", keccak256("prior art D"));
        corpusRoot = MerkleBuilder.root(leaves);
    }

    function _addEntry(uint8 kind, string memory path, bytes32 digest) internal {
        bytes32 pathHash = sha256(bytes(path));
        entries.push(Entry(kind, pathHash, digest));
        leaves.push(CorpusMerkle.leafHash(kind, pathHash, digest));
    }

    function _counterExample(uint256 index, bytes32 evidenceCid) internal view returns (CounterExample memory ce) {
        Entry memory e = entries[index];
        ce = CounterExample({
            kind: e.kind,
            pathHash: e.pathHash,
            digest: e.digest,
            proof: MerkleBuilder.proof(leaves, index),
            evidenceCid: evidenceCid
        });
    }

    // ------------------------------------------------------------------------------ claim lifecycle helpers

    function _register(address who, bytes32 cid) internal returns (uint256) {
        return _registerUnder(who, cid, rubricHash);
    }

    function _registerUnder(address who, bytes32 cid, bytes32 rubric) internal returns (uint256 claimId) {
        bytes32 salt = keccak256(abi.encode("submission-salt", who, cid));
        vm.prank(who);
        registry.precommit(registry.submissionCommitment(who, cid, salt));
        vm.roll(block.number + 1);
        RubricParams memory r = registry.getRubric(rubric);
        vm.prank(who);
        claimId = registry.register{value: uint256(r.submitterStake) + r.judgeFee}(corpusRoot, cid, rubric, salt);
    }

    function _voteSalt(uint256 claimId, address judge) internal pure returns (bytes32) {
        return keccak256(abi.encode("vote-salt", claimId, judge));
    }

    function _rationale(address judge) internal pure returns (bytes32) {
        return keccak256(abi.encode("rationale", judge));
    }

    function _commit(uint256 claimId, address judge, uint16 score) internal {
        bytes32 c = registry.voteCommitment(claimId, judge, score, _voteSalt(claimId, judge), _rationale(judge));
        vm.prank(judge);
        registry.commitVote(claimId, c);
    }

    function _reveal(uint256 claimId, address judge, uint16 score) internal {
        vm.prank(judge);
        registry.revealVote(claimId, score, _voteSalt(claimId, judge), _rationale(judge));
    }

    function _toReveal(uint256 claimId) internal {
        vm.roll(registry.getClaim(claimId).commitEnd);
    }

    function _toChallenge(uint256 claimId) internal {
        vm.roll(registry.getClaim(claimId).revealEnd);
    }

    function _toEnd(uint256 claimId) internal {
        vm.roll(registry.getClaim(claimId).challengeEnd);
    }

    /// Judges[i] commits scores[i]; only those with reveal[i] reveal. Ends at the start of the challenge window.
    function _judge(uint256 claimId, uint16[] memory scores, bool[] memory reveal) internal {
        for (uint256 i = 0; i < scores.length; ++i) {
            _commit(claimId, judges[i], scores[i]);
        }
        _toReveal(claimId);
        for (uint256 i = 0; i < scores.length; ++i) {
            if (reveal[i]) _reveal(claimId, judges[i], scores[i]);
        }
        _toChallenge(claimId);
    }

    function _judgeAll(uint256 claimId, uint16[] memory scores) internal {
        bool[] memory reveal = new bool[](scores.length);
        for (uint256 i = 0; i < scores.length; ++i) {
            reveal[i] = true;
        }
        _judge(claimId, scores, reveal);
    }

    function _scores3(uint16 a, uint16 b, uint16 c) internal pure returns (uint16[] memory s) {
        s = new uint16[](3);
        s[0] = a;
        s[1] = b;
        s[2] = c;
    }

    function _challengeInSnapshot(uint256 claimId, address who, uint256 entryIndex, bytes32 evidenceCid)
        internal
        returns (uint256 challengeId)
    {
        CounterExample memory ce = _counterExample(entryIndex, evidenceCid);
        bytes32 salt = keccak256(abi.encode("challenge-salt", who, claimId, entryIndex, evidenceCid));
        vm.prank(who);
        registry.precommit(
            registry.challengeCommitment(
                who,
                claimId,
                ChallengeKind.InSnapshot,
                registry.evidenceHash(ce.kind, ce.pathHash, ce.digest, ce.evidenceCid),
                salt
            )
        );
        vm.roll(block.number + 1);
        vm.prank(who);
        challengeId = registry.challengeInSnapshot{value: params.challengeBond}(claimId, ce, salt);
    }

    function _challengeOutOfSnapshot(uint256 claimId, address who, bytes32 evidenceCid)
        internal
        returns (uint256 challengeId)
    {
        bytes32 salt = keccak256(abi.encode("oos-salt", who, claimId, evidenceCid));
        vm.prank(who);
        registry.precommit(
            registry.challengeCommitment(
                who,
                claimId,
                ChallengeKind.OutOfSnapshot,
                registry.evidenceHash(0, bytes32(0), bytes32(0), evidenceCid),
                salt
            )
        );
        vm.roll(block.number + 1);
        vm.prank(who);
        challengeId = registry.challengeOutOfSnapshot{value: params.outOfSnapshotBond}(claimId, evidenceCid, salt);
    }

    // ------------------------------------------------------------------------------ accounting assertions

    function _assertConserved() internal view {
        uint256 released = registry.totalPayouts() + registry.totalSlashed() + registry.totalTreasury();
        assertEq(registry.totalDeposited(), registry.lockedEscrow() + released, "deposits == locked + released");
        assertEq(registry.totalOwed() + registry.totalWithdrawn(), released, "owed + withdrawn == released");
        assertEq(address(registry).balance, registry.lockedEscrow() + registry.totalOwed(), "balance == locked + owed");
        assertTrue(lens.isConserved(registry), "lens.isConserved");
        assertEq(token.balanceOf(address(staking)), staking.totalFree() + staking.totalLocked(), "token vault");
    }

    function _claim(uint256 claimId) internal view returns (Claim memory) {
        return registry.getClaim(claimId);
    }
}
