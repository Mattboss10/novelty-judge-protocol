// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

// Shared constants, enums and structs for the Novelty Judge Protocol.
// Every duration is measured in blocks: nothing in src/ reads block.timestamp.

/// @dev Judges reveal an integer score in [0, MAX_SCORE] (basis-point scale).
uint16 constant MAX_SCORE = 10_000;
/// @dev Denominator for every *Bps parameter.
uint16 constant BPS = 10_000;
/// @dev Hard cap on panel size so settlement loops stay bounded.
uint8 constant MAX_PANEL = 32;
/// @dev Fee caps that neither governance nor lane operators can exceed.
uint16 constant MAX_PROTOCOL_FEE_BPS = 2_000;
uint16 constant MAX_OPERATOR_FEE_BPS = 5_000;
/// @dev Share of a leaked judge's slashed token stake paid to whoever proves the leak.
uint16 constant LEAK_REPORTER_BPS = 5_000;
/// @dev Corpus entry kinds. Must match offchain/snapshot/canonicalize.py.
uint8 constant ENTRY_FILE = 1;
uint8 constant ENTRY_TREE = 2;

enum ClaimStatus {
    None,
    Open, // commit -> reveal -> challenge window (derived from block numbers)
    Accepted, // quorum reached, strict majority approved, no prior-art challenge upheld
    Rejected, // quorum reached, no strict majority approved
    Void, // quorum not reached: stake and fee refunded
    Overturned // a bonded prior-art challenge was upheld
}

enum Phase {
    None,
    Commit,
    Reveal,
    Challenge,
    Finalizable, // challenge window closed; finalize() succeeds once pending challenges are ruled on or expired
    Settled
}

enum VoteState {
    None,
    Committed,
    Revealed,
    Leaked // preimage proven during the commit phase: stake slashed, vote void
}

enum ChallengeKind {
    InSnapshot, // pointer into the frozen corpus, Merkle-verified on-chain
    OutOfSnapshot // evidence outside the snapshot: only if the rubric's policy allows it, arbiter decides
}

enum ChallengeStatus {
    None,
    Pending,
    Upheld,
    Dismissed,
    Refunded // arbiter missed its deadline, or the claim was already settled (moot)
}

/// @notice Enforceable parameters of a rubric ("lane"). The rubric hash commits to these AND to the
///         rubric document digest, so nobody can register different parameters under the same hash.
struct RubricParams {
    address operator; // curates the judge panel, earns operatorFeeBps, may retire the rubric
    address arbiter; // rules on non-mechanical challenges; address(0) => mechanical-only lane
    address corpusCurator; // only corpora published by this curator can back claims under this rubric
    uint16 threshold; // a judge "approves" iff score >= threshold
    uint8 minReveals; // quorum of revealed votes (>= 1)
    uint8 maxJudges; // panel cap (minReveals <= maxJudges <= MAX_PANEL)
    uint16 challengerRewardBps; // share of forfeited value paid to an upheld challenger
    uint16 operatorFeeBps; // share of judgeFee paid to the operator
    bool allowOutOfSnapshot; // out-of-snapshot prior art is a policy decision, never a default
    uint32 commitBlocks;
    uint32 revealBlocks;
    uint32 challengeBlocks;
    uint32 resolutionBlocks; // arbiter deadline per challenge
    uint32 maxCorpusAge; // max blocks between corpus snapshot and claim registration
    uint96 submitterStake; // wei
    uint96 judgeFee; // wei, paid by the submitter, split among revealing judges
    uint96 challengeBond; // wei, in-snapshot challenges
    uint96 outOfSnapshotBond; // wei
    uint96 judgeTokenStake; // protocol tokens locked per judge per claim
}

struct Corpus {
    bytes32 manifestCid; // sha256 of the canonical novelty-manifest/v1 JSON
    uint64 snapshotBlock; // the snapshot covers prior art published before this block
    uint64 publishedAt;
    bool retired; // a retired corpus cannot back NEW claims; existing claims are unaffected
}

struct Claim {
    // ---- frozen tuple: never written after registration ----
    bytes32 corpusRoot;
    bytes32 submissionCid;
    bytes32 rubricHash;
    address submitter;
    uint64 snapshotBlock;
    // ---- lifecycle ----
    ClaimStatus status;
    uint8 panelSize; // judges that committed, including leaked ones
    uint8 reveals;
    uint8 approvals;
    uint64 registeredAt;
    uint64 commitEnd;
    uint64 revealEnd;
    uint64 challengeEnd;
    uint64 latestResolveBy; // max arbiter deadline over this claim's challenges
    uint32 pendingChallenges;
    uint16 protocolFeeBps; // snapshotted at registration: later governance changes never apply
    uint128 pool; // ETH escrowed for this claim (submitterStake + judgeFee) until settlement
}

struct Vote {
    bytes32 commitment;
    bytes32 rationaleHash;
    uint16 score;
    VoteState state;
}

struct Challenge {
    uint64 claimId;
    address challenger;
    ChallengeKind kind;
    ChallengeStatus status;
    uint8 entryKind;
    uint64 openedAt;
    uint64 resolveBy;
    uint128 bond;
    bytes32 entryPathHash;
    bytes32 entryDigest;
    bytes32 evidenceCid;
    bytes32 rulingCid;
}

/// @notice A structured prior-art pointer into the frozen corpus.
struct CounterExample {
    uint8 kind; // ENTRY_FILE or ENTRY_TREE
    bytes32 pathHash; // sha256(canonical path)
    bytes32 digest; // canonical content digest of the corpus entry
    bytes32[] proof; // sorted-pair SHA-256 Merkle proof against the claim's corpusRoot
    bytes32 evidenceCid; // off-chain diff / rationale for the arbiter (may be zero for exact duplicates)
}

struct SettlementInput {
    uint256 submitterStake;
    uint256 judgeFee;
    uint16 protocolFeeBps;
    uint16 operatorFeeBps;
    uint16 challengerRewardBps;
    uint8 reveals;
    uint8 approvals;
    bool quorum;
    bool upheld;
}

struct SettlementOutput {
    uint256 submitterRefund; // Payout -> submitter
    uint256 judgeShare; // Payout -> each paid judge
    uint256 paidJudges;
    uint256 operatorFee; // Payout -> rubric operator
    uint256 protocolFee; // Treasury
    uint256 dust; // Treasury (integer-division remainder)
    uint256 challengerReward; // Slashed -> upheld challenger
    uint256 slashedToTreasury; // Slashed -> treasury
}

struct Ledger {
    uint256 totalDeposited;
    uint256 lockedEscrow;
    uint256 totalPayouts;
    uint256 totalSlashed;
    uint256 totalTreasury;
    uint256 totalWithdrawn;
    uint256 totalOwed;
    uint256 balance;
}
