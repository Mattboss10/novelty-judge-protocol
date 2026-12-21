// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

import {CorpusMerkle} from "./libraries/CorpusMerkle.sol";
import {
    BPS,
    ENTRY_FILE,
    ENTRY_TREE,
    Challenge,
    ChallengeKind,
    ChallengeStatus,
    Claim,
    ClaimStatus,
    CounterExample,
    RubricParams,
    SettlementInput,
    SettlementOutput
} from "./NoveltyTypes.sol";

/// @title PayoutMath
/// @notice Pure payout math of the escrow. It always returns a split that sums exactly to
///         `submitterStake + judgeFee`, and reverts otherwise.
///
/// Not upheld, quorum      submitter gets its stake back; the judge fee pays operator and protocol fees,
///                         then is split equally among revealed judges; the remainder (dust) goes to the treasury.
/// Not upheld, no quorum   submitter is refunded stake + fee (no judging service was delivered).
/// Upheld, quorum          operator/protocol fees as usual. Dissenting judges keep their share; approvers'
///                         shares, the rounding dust and the whole submitter stake are forfeited.
/// Upheld, no quorum       stake + fee are forfeited.
/// Forfeited value -> challengerRewardBps to the challenger, the rest to the treasury.
library PayoutMath {
    error InvalidSettlementInput();
    error SettlementNotConserved();

    function compute(SettlementInput memory s) internal pure returns (SettlementOutput memory o) {
        if (
            s.approvals > s.reveals || uint256(s.protocolFeeBps) + s.operatorFeeBps > BPS || s.challengerRewardBps > BPS
        ) revert InvalidSettlementInput();

        uint256 forfeited;
        if (s.quorum) {
            o.protocolFee = s.judgeFee * s.protocolFeeBps / BPS;
            o.operatorFee = s.judgeFee * s.operatorFeeBps / BPS;
            uint256 judgePot = s.judgeFee - o.protocolFee - o.operatorFee;
            if (s.reveals > 0) o.judgeShare = judgePot / s.reveals;
            o.paidJudges = s.upheld ? s.reveals - s.approvals : s.reveals;
            uint256 unpaid = judgePot - o.judgeShare * o.paidJudges;
            if (s.upheld) {
                forfeited = s.submitterStake + unpaid;
            } else {
                o.submitterRefund = s.submitterStake;
                o.dust = unpaid;
            }
        } else if (s.upheld) {
            forfeited = s.submitterStake + s.judgeFee;
        } else {
            o.submitterRefund = s.submitterStake + s.judgeFee;
        }
        if (forfeited > 0) {
            o.challengerReward = forfeited * s.challengerRewardBps / BPS;
            o.slashedToTreasury = forfeited - o.challengerReward;
        }

        uint256 total = o.submitterRefund + o.judgeShare * o.paidJudges + o.operatorFee + o.protocolFee + o.dust
            + o.challengerReward + o.slashedToTreasury;
        if (total != s.submitterStake + s.judgeFee) revert SettlementNotConserved();
    }
}

/// @title ChallengeEscrow
/// @notice ETH custody, optimistic prior-art challenges and conservation-checked settlement for the
///         Novelty Judge Protocol. It is abstract: NoveltyRegistry supplies claims, judging and the token side.
///
/// Conservation law, checked on every settlement and asserted by the invariant suite:
///     totalDeposited == lockedEscrow + totalPayouts + totalSlashed + totalTreasury
/// Every released wei is classified exactly once, by the reason it left escrow:
///   Payout   - returned to its depositor or earned for work (stake/bond refunds, judge fees, operator fee)
///   Slashed  - forfeited by its depositor as a penalty (paid on to a challenger, a griefed submitter or
///              the treasury)
///   Treasury - protocol income that is not a penalty (protocol fee, rounding dust, swept surplus)
/// Released value is credited to `owed` and leaves only through pull-based `withdraw`. A recipient that
/// reverts therefore cannot block settlement for anyone else, and
///     address(this).balance == lockedEscrow + totalOwed   (+ force-fed ETH, which sweepSurplus recovers)
abstract contract ChallengeEscrow {
    enum Flow {
        Payout,
        Slashed,
        Treasury
    }

    // ------------------------------------------------------------------------------------------ errors
    error ClaimNotOpen(uint256 claimId);
    error NotInChallengeWindow(uint256 claimId);
    error WrongPayment(uint256 expected, uint256 got);
    error InvalidEntryKind(uint8 kind);
    error InvalidCounterExample();
    error NoArbiter();
    error OutOfSnapshotDisallowed();
    error MissingEvidence();
    error ChallengeNotPending(uint256 challengeId);
    error NotArbiter();
    error RulingWindowClosed(uint256 challengeId);
    error ChallengeStillLive(uint256 challengeId);
    error PrecommitMissingOrFresh();
    error NothingToWithdraw();
    error TransferFailed();
    error Reentrancy();
    error AccountingMismatch();

    // ------------------------------------------------------------------------------------------ events
    event Precommitted(address indexed sender, bytes32 indexed commitment, uint64 blockNumber);
    event ChallengeOpened(
        uint256 indexed challengeId,
        uint256 indexed claimId,
        address indexed challenger,
        ChallengeKind kind,
        uint8 entryKind,
        bytes32 entryPathHash,
        bytes32 entryDigest,
        bytes32 evidenceCid,
        uint256 bond,
        uint64 resolveBy
    );
    event ChallengeResolved(
        uint256 indexed challengeId, uint256 indexed claimId, ChallengeStatus status, bytes32 rulingCid
    );
    event Credited(address indexed account, uint256 amount, Flow flow);
    event Withdrawn(address indexed account, address indexed to, uint256 amount);
    event SurplusSwept(uint256 amount);

    // ------------------------------------------------------------------------------------------ constants
    bytes32 internal constant SUBMISSION_TAG = keccak256("NoveltyJudge.Submission.v1");
    bytes32 internal constant CHALLENGE_TAG = keccak256("NoveltyJudge.Challenge.v1");
    bytes32 internal constant VOTE_TAG = keccak256("NoveltyJudge.Vote.v1");
    /// @dev rulingCid recorded when the contract itself upholds an exact-duplicate challenge.
    bytes32 public constant MECHANICAL_RULING = keccak256("NoveltyJudge.MechanicalRuling.v1");

    // ------------------------------------------------------------------------------------------ ledger
    uint256 public totalDeposited;
    uint256 public lockedEscrow;
    uint256 public totalPayouts;
    uint256 public totalSlashed;
    uint256 public totalTreasury;
    uint256 public totalWithdrawn;
    uint256 public totalOwed;
    mapping(address account => uint256) public owed;

    // ------------------------------------------------------------------------------------------ shared storage
    mapping(uint256 claimId => Claim) internal _claims;
    mapping(bytes32 rubricHash => RubricParams) internal _rubrics;
    mapping(uint256 challengeId => Challenge) internal _challenges;
    uint256 public challengeCount;

    /// @notice Block at which a priority commitment was first recorded (anti-front-running).
    mapping(bytes32 commitment => uint64) public precommittedAt;

    uint256 private _reentrancyLock = 1;

    modifier nonReentrant() {
        if (_reentrancyLock != 1) revert Reentrancy();
        _reentrancyLock = 2;
        _;
        _reentrancyLock = 1;
    }

    // ------------------------------------------------------------------------------------------ hooks
    function _treasury() internal view virtual returns (address);

    /// @dev Settles a claim: final status, judge token flows and ETH distribution through `_distribute`.
    function _settleClaim(uint256 claimId, bool upheld, uint256 challengeId) internal virtual;

    // ================================================================================== priority commitments

    /// @notice Records a hiding commitment. Registration and challenges must consume a commitment made in an
    ///         earlier block, so copying a pending transaction from the mempool cannot steal priority:
    ///         the copier's commitment would land in the same block or later.
    /// @dev Idempotent: re-committing an existing hash keeps the earliest block.
    function precommit(bytes32 commitment) external {
        if (precommittedAt[commitment] == 0) precommittedAt[commitment] = uint64(block.number);
        emit Precommitted(msg.sender, commitment, precommittedAt[commitment]);
    }

    function _consumePrecommit(bytes32 commitment) internal {
        uint64 at = precommittedAt[commitment];
        if (at == 0 || at >= block.number) revert PrecommitMissingOrFresh();
        delete precommittedAt[commitment];
    }

    function _domain(bytes32 tag) internal view returns (bytes32) {
        return keccak256(abi.encode(tag, block.chainid, address(this)));
    }

    /// @notice Commitment a submitter must precommit before `register`.
    function submissionCommitment(address submitter, bytes32 submissionCid, bytes32 salt)
        public
        view
        returns (bytes32)
    {
        return keccak256(abi.encode(_domain(SUBMISSION_TAG), submitter, submissionCid, salt));
    }

    /// @notice Hash of the evidence a challenge commits to. Out-of-snapshot challenges use zero entry fields.
    function evidenceHash(uint8 entryKind, bytes32 entryPathHash, bytes32 entryDigest, bytes32 evidenceCid)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(entryKind, entryPathHash, entryDigest, evidenceCid));
    }

    /// @notice Commitment a challenger must precommit before opening a challenge.
    function challengeCommitment(
        address challenger,
        uint256 claimId,
        ChallengeKind kind,
        bytes32 evidenceHash_,
        bytes32 salt
    ) public view returns (bytes32) {
        return keccak256(abi.encode(_domain(CHALLENGE_TAG), challenger, claimId, kind, evidenceHash_, salt));
    }

    // ================================================================================== challenges

    /// @notice Challenge a claim with a corpus entry proven, on-chain, to be part of the claim's frozen
    ///         `corpusRoot`. If the entry's digest equals the claim's `submissionCid`, the challenge is an
    ///         exact duplicate and is upheld at once with no human in the loop. Otherwise the lane's arbiter
    ///         rules on it before its deadline.
    function challengeInSnapshot(uint256 claimId, CounterExample calldata ce, bytes32 salt)
        external
        payable
        returns (uint256 challengeId)
    {
        Claim storage c = _claimInChallengeWindow(claimId);
        RubricParams storage r = _rubrics[c.rubricHash];
        if (msg.value != r.challengeBond) revert WrongPayment(r.challengeBond, msg.value);
        if (ce.kind != ENTRY_FILE && ce.kind != ENTRY_TREE) revert InvalidEntryKind(ce.kind);
        _consumePrecommit(
            challengeCommitment(
                msg.sender,
                claimId,
                ChallengeKind.InSnapshot,
                evidenceHash(ce.kind, ce.pathHash, ce.digest, ce.evidenceCid),
                salt
            )
        );
        // Evidence first: the pointer must resolve inside the frozen snapshot or nothing happens.
        if (!CorpusMerkle.verify(c.corpusRoot, CorpusMerkle.leafHash(ce.kind, ce.pathHash, ce.digest), ce.proof)) {
            revert InvalidCounterExample();
        }
        bool exactDuplicate = ce.digest == c.submissionCid;
        if (!exactDuplicate && r.arbiter == address(0)) revert NoArbiter();

        Challenge storage ch;
        (challengeId, ch) = _openChallenge(c, claimId, r.challengeBond, r.resolutionBlocks, ChallengeKind.InSnapshot);
        ch.entryKind = ce.kind;
        ch.entryPathHash = ce.pathHash;
        ch.entryDigest = ce.digest;
        ch.evidenceCid = ce.evidenceCid;
        _emitOpened(challengeId, ch);

        if (exactDuplicate) _uphold(challengeId, ch, MECHANICAL_RULING);
    }

    /// @notice Argue prior art that is NOT in the frozen snapshot. Allowed only when the rubric's policy says
    ///         so, and always decided by the lane's arbiter: it is never mechanical.
    function challengeOutOfSnapshot(uint256 claimId, bytes32 evidenceCid, bytes32 salt)
        external
        payable
        returns (uint256 challengeId)
    {
        Claim storage c = _claimInChallengeWindow(claimId);
        RubricParams storage r = _rubrics[c.rubricHash];
        if (!r.allowOutOfSnapshot) revert OutOfSnapshotDisallowed();
        if (evidenceCid == bytes32(0)) revert MissingEvidence();
        if (msg.value != r.outOfSnapshotBond) revert WrongPayment(r.outOfSnapshotBond, msg.value);
        _consumePrecommit(
            challengeCommitment(
                msg.sender,
                claimId,
                ChallengeKind.OutOfSnapshot,
                evidenceHash(0, bytes32(0), bytes32(0), evidenceCid),
                salt
            )
        );
        Challenge storage ch;
        (challengeId, ch) =
            _openChallenge(c, claimId, r.outOfSnapshotBond, r.resolutionBlocks, ChallengeKind.OutOfSnapshot);
        ch.evidenceCid = evidenceCid;
        _emitOpened(challengeId, ch);
    }

    /// @notice Resolution hook: the lane's arbiter (a jury contract, a DAO, a zk verifier adapter, ...)
    ///         rules on one bonded challenge before its deadline. Nobody can touch a claim outside this path.
    function ruleOnChallenge(uint256 challengeId, bool upheld, bytes32 rulingCid) external {
        Challenge storage ch = _challenges[challengeId];
        if (ch.status != ChallengeStatus.Pending) revert ChallengeNotPending(challengeId);
        Claim storage c = _claims[ch.claimId];
        if (msg.sender != _rubrics[c.rubricHash].arbiter) revert NotArbiter();
        if (block.number >= ch.resolveBy) revert RulingWindowClosed(challengeId);

        if (c.status != ClaimStatus.Open) {
            _refund(challengeId, ch, rulingCid); // moot: another challenge already settled the claim
        } else if (upheld) {
            _uphold(challengeId, ch, rulingCid);
        } else {
            _closeChallenge(challengeId, ch, ChallengeStatus.Dismissed, rulingCid);
            // A frivolous challenge compensates the submitter it delayed.
            _releaseLocked(c.submitter, ch.bond, Flow.Slashed);
        }
    }

    /// @notice Anyone may refund a challenge that is moot (claim already settled) or whose arbiter missed the
    ///         deadline. Defined fallback: an unanswered challenge fails without penalty and the claim stands.
    function resolveStaleChallenge(uint256 challengeId) external {
        Challenge storage ch = _challenges[challengeId];
        if (ch.status != ChallengeStatus.Pending) revert ChallengeNotPending(challengeId);
        if (_claims[ch.claimId].status == ClaimStatus.Open && block.number < ch.resolveBy) {
            revert ChallengeStillLive(challengeId);
        }
        _refund(challengeId, ch, bytes32(0));
    }

    function _claimInChallengeWindow(uint256 claimId) private view returns (Claim storage c) {
        c = _claims[claimId];
        if (c.status != ClaimStatus.Open) revert ClaimNotOpen(claimId);
        if (block.number < c.revealEnd || block.number >= c.challengeEnd) revert NotInChallengeWindow(claimId);
    }

    function _openChallenge(Claim storage c, uint256 claimId, uint96 bond, uint32 resolutionBlocks, ChallengeKind kind)
        private
        returns (uint256 challengeId, Challenge storage ch)
    {
        challengeId = ++challengeCount;
        ch = _challenges[challengeId];
        // casting to 'uint64' is safe because claim ids are sequential and only open claims reach this point
        // forge-lint: disable-next-line(unsafe-typecast)
        ch.claimId = uint64(claimId);
        ch.challenger = msg.sender;
        ch.kind = kind;
        ch.status = ChallengeStatus.Pending;
        ch.openedAt = uint64(block.number);
        ch.resolveBy = uint64(block.number + resolutionBlocks);
        ch.bond = bond;
        c.pendingChallenges += 1;
        if (ch.resolveBy > c.latestResolveBy) c.latestResolveBy = ch.resolveBy;
        _depositLocked(bond);
    }

    function _emitOpened(uint256 challengeId, Challenge storage ch) private {
        emit ChallengeOpened(
            challengeId,
            ch.claimId,
            ch.challenger,
            ch.kind,
            ch.entryKind,
            ch.entryPathHash,
            ch.entryDigest,
            ch.evidenceCid,
            ch.bond,
            ch.resolveBy
        );
    }

    function _uphold(uint256 challengeId, Challenge storage ch, bytes32 rulingCid) private {
        _closeChallenge(challengeId, ch, ChallengeStatus.Upheld, rulingCid);
        _releaseLocked(ch.challenger, ch.bond, Flow.Payout);
        _settleClaim(ch.claimId, true, challengeId);
    }

    function _refund(uint256 challengeId, Challenge storage ch, bytes32 rulingCid) private {
        _closeChallenge(challengeId, ch, ChallengeStatus.Refunded, rulingCid);
        _releaseLocked(ch.challenger, ch.bond, Flow.Payout);
    }

    function _closeChallenge(uint256 challengeId, Challenge storage ch, ChallengeStatus status, bytes32 rulingCid)
        private
    {
        ch.status = status;
        ch.rulingCid = rulingCid;
        _claims[ch.claimId].pendingChallenges -= 1;
        emit ChallengeResolved(challengeId, ch.claimId, status, rulingCid);
    }

    // ================================================================================== settlement

    /// @dev Releases a claim's entire ETH pool according to `PayoutMath.compute`; reverts unless exactly the
    ///      pool left escrow. `paid` lists the judges entitled to `judgeShare`.
    function _distribute(uint256 claimId, SettlementInput memory s, address challenger, address[] memory paid)
        internal
        returns (SettlementOutput memory o)
    {
        Claim storage c = _claims[claimId];
        o = PayoutMath.compute(s);
        uint256 pool = c.pool;
        if (pool != s.submitterStake + s.judgeFee || paid.length != o.paidJudges) revert AccountingMismatch();
        if (o.challengerReward > 0 && challenger == address(0)) revert AccountingMismatch();

        uint256 lockedBefore = lockedEscrow;
        c.pool = 0;
        address treasury_ = _treasury();
        _releaseLocked(c.submitter, o.submitterRefund, Flow.Payout);
        _releaseLocked(_rubrics[c.rubricHash].operator, o.operatorFee, Flow.Payout);
        _releaseLocked(treasury_, o.protocolFee + o.dust, Flow.Treasury);
        _releaseLocked(challenger, o.challengerReward, Flow.Slashed);
        _releaseLocked(treasury_, o.slashedToTreasury, Flow.Slashed);
        for (uint256 i = 0; i < paid.length; ++i) {
            _releaseLocked(paid[i], o.judgeShare, Flow.Payout);
        }
        if (lockedBefore - lockedEscrow != pool) revert AccountingMismatch();
    }

    // ================================================================================== ledger primitives

    function _depositLocked(uint256 amount) internal {
        totalDeposited += amount;
        lockedEscrow += amount;
    }

    function _releaseLocked(address to, uint256 amount, Flow flow) internal {
        if (amount == 0) return;
        lockedEscrow -= amount;
        _credit(to, amount, flow);
    }

    function _credit(address to, uint256 amount, Flow flow) private {
        owed[to] += amount;
        totalOwed += amount;
        if (flow == Flow.Payout) totalPayouts += amount;
        else if (flow == Flow.Slashed) totalSlashed += amount;
        else totalTreasury += amount;
        emit Credited(to, amount, flow);
    }

    /// @notice Pull payment. Sends the caller's entire credited balance to `to`.
    function withdraw(address payable to) external nonReentrant returns (uint256 amount) {
        amount = owed[msg.sender];
        if (amount == 0) revert NothingToWithdraw();
        owed[msg.sender] = 0;
        totalOwed -= amount;
        totalWithdrawn += amount;
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert TransferFailed();
        emit Withdrawn(msg.sender, to, amount);
    }

    /// @notice ETH force-fed outside the protocol (e.g. SELFDESTRUCT, coinbase) would otherwise sit idle.
    ///         Anyone may book it as treasury income.
    function sweepSurplus() external returns (uint256 surplus) {
        uint256 accounted = lockedEscrow + totalOwed;
        if (address(this).balance <= accounted) return 0;
        surplus = address(this).balance - accounted;
        totalDeposited += surplus;
        _credit(_treasury(), surplus, Flow.Treasury);
        emit SurplusSwept(surplus);
    }

    // ================================================================================== views

    function getChallenge(uint256 challengeId) external view returns (Challenge memory) {
        return _challenges[challengeId];
    }
}
