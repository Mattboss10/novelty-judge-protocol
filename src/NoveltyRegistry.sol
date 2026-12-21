// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

import {ChallengeEscrow} from "./ChallengeEscrow.sol";
import {IJudgeStaking} from "./interfaces/IJudgeStaking.sol";
import {
    BPS,
    LEAK_REPORTER_BPS,
    MAX_OPERATOR_FEE_BPS,
    MAX_PANEL,
    MAX_PROTOCOL_FEE_BPS,
    MAX_SCORE,
    Claim,
    ClaimStatus,
    Corpus,
    Phase,
    RubricParams,
    SettlementInput,
    Vote,
    VoteState
} from "./NoveltyTypes.sol";

/// @title NoveltyRegistry
/// @notice Deterministic judging of real-world novelty claims.
///
///  Lifecycle (all windows in blocks, derived from the registration block):
///    register -> commit (blind) -> reveal -> optimistic challenge window -> finalize
///
///  Openness model:
///    - Anyone can publish a corpus snapshot (as its curator) and register a rubric (as its operator).
///      A rubric hash commits to the rubric document AND its enforceable parameters, so a lane's rules
///      cannot be changed or squatted.
///    - Each operator curates its own judge panel. An institution can run a private lane; the DAO runs
///      endorsed public lanes. Judges must lock protocol tokens per claim (work-token model).
///    - Governance controls only prospective, capped knobs: the protocol fee (snapshotted per claim),
///      the treasury address and endorsement signals. No function can change an existing claim, vote,
///      challenge or balance: an approved claim is overturned only by a bonded challenge.
contract NoveltyRegistry is ChallengeEscrow {
    // ------------------------------------------------------------------------------------------ errors
    error NotGovernance();
    error NotPendingGovernance();
    error ZeroAddress();
    error FeeTooHigh(uint256 bps, uint256 max);
    error InvalidRubric(uint8 code);
    error RubricExists(bytes32 rubricHash);
    error UnknownRubric(bytes32 rubricHash);
    error RubricIsRetired(bytes32 rubricHash);
    error NotOperator();
    error InvalidCorpus();
    error CorpusExists();
    error UnknownCorpus();
    error CorpusIsRetired();
    error CorpusTooOld(uint256 age, uint256 maxAge);
    error InvalidSubmission();
    error SubmissionReserved(uint256 claimId);
    error NotInCommitPhase(uint256 claimId);
    error NotInRevealPhase(uint256 claimId);
    error NotPanelist();
    error SubmitterCannotJudge();
    error AlreadyCommitted();
    error PanelFull();
    error NotCommitted();
    error CommitmentMismatch();
    error ScoreOutOfRange(uint16 score);
    error NotFinalizable(uint256 claimId);

    // ------------------------------------------------------------------------------------------ events
    event GovernanceTransferStarted(address indexed current, address indexed pending);
    event GovernanceTransferred(address indexed previous, address indexed current);
    event ProtocolFeeSet(uint16 bps);
    event TreasurySet(address indexed treasury);
    event CorpusPublished(
        address indexed curator, bytes32 indexed corpusRoot, uint64 snapshotBlock, bytes32 manifestCid
    );
    event CorpusRetired(address indexed curator, bytes32 indexed corpusRoot);
    event RubricRegistered(
        bytes32 indexed rubricHash, address indexed operator, bytes32 documentDigest, RubricParams params
    );
    event RubricRetired(bytes32 indexed rubricHash);
    event RubricEndorsed(bytes32 indexed rubricHash, bool endorsed);
    event PanelistSet(address indexed operator, address indexed judge, bool allowed);
    event ClaimRegistered(
        uint256 indexed claimId,
        bytes32 indexed claimKey,
        address indexed submitter,
        bytes32 corpusRoot,
        bytes32 submissionCid,
        bytes32 rubricHash,
        uint64 snapshotBlock
    );
    event VoteCommitted(uint256 indexed claimId, address indexed judge, bytes32 commitment);
    event VoteRevealed(uint256 indexed claimId, address indexed judge, uint16 score, bytes32 rationaleHash);
    event VoteLeaked(uint256 indexed claimId, address indexed judge, address indexed reporter);
    event ClaimSettled(
        uint256 indexed claimId, ClaimStatus status, uint8 reveals, uint8 approvals, uint256 upheldChallengeId
    );

    // ------------------------------------------------------------------------------------------ constants
    bytes32 internal constant RUBRIC_TAG = keccak256("NoveltyJudge.Rubric.v1");

    // ------------------------------------------------------------------------------------------ storage
    IJudgeStaking public immutable staking;

    address public governance;
    address public pendingGovernance;
    address public treasury;
    uint16 public protocolFeeBps;

    mapping(address curator => mapping(bytes32 corpusRoot => Corpus)) internal _corpora;
    mapping(bytes32 rubricHash => bytes32 documentDigest) public rubricDocument;
    mapping(bytes32 rubricHash => bool) public rubricRetired;
    mapping(bytes32 rubricHash => bool) public rubricEndorsed;
    mapping(address operator => mapping(address judge => bool)) public isPanelist;

    uint256 public claimCount;
    /// @notice Live (open) or accepted claim holding a submission digest. Prevents parallel/duplicate claims.
    mapping(bytes32 submissionCid => uint256 claimId) public reservedBy;
    mapping(uint256 claimId => address[]) internal _panel;
    mapping(uint256 claimId => mapping(address judge => Vote)) internal _votes;

    modifier onlyGovernance() {
        if (msg.sender != governance) revert NotGovernance();
        _;
    }

    constructor(address governance_, address treasury_, IJudgeStaking staking_, uint16 protocolFeeBps_) {
        if (governance_ == address(0) || treasury_ == address(0) || address(staking_) == address(0)) {
            revert ZeroAddress();
        }
        if (protocolFeeBps_ > MAX_PROTOCOL_FEE_BPS) revert FeeTooHigh(protocolFeeBps_, MAX_PROTOCOL_FEE_BPS);
        governance = governance_;
        treasury = treasury_;
        staking = staking_;
        protocolFeeBps = protocolFeeBps_;
        emit GovernanceTransferred(address(0), governance_);
        emit TreasurySet(treasury_);
        emit ProtocolFeeSet(protocolFeeBps_);
    }

    // ================================================================================== governance (prospective only)

    function transferGovernance(address next) external onlyGovernance {
        pendingGovernance = next;
        emit GovernanceTransferStarted(governance, next);
    }

    function acceptGovernance() external {
        if (msg.sender != pendingGovernance) revert NotPendingGovernance();
        emit GovernanceTransferred(governance, msg.sender);
        governance = msg.sender;
        pendingGovernance = address(0);
    }

    /// @notice Applies to claims registered after this call; open claims keep their snapshotted fee.
    function setProtocolFeeBps(uint16 bps) external onlyGovernance {
        if (bps > MAX_PROTOCOL_FEE_BPS) revert FeeTooHigh(bps, MAX_PROTOCOL_FEE_BPS);
        protocolFeeBps = bps;
        emit ProtocolFeeSet(bps);
    }

    /// @notice Future treasury credits go to `next`; balances already owed stay with the old address.
    function setTreasury(address next) external onlyGovernance {
        if (next == address(0)) revert ZeroAddress();
        treasury = next;
        emit TreasurySet(next);
    }

    /// @notice Pure signal for integrators ("DAO-endorsed lane"). Changes no rule of any claim.
    function setRubricEndorsement(bytes32 rubricHash, bool endorsed) external onlyGovernance {
        if (_rubrics[rubricHash].operator == address(0)) revert UnknownRubric(rubricHash);
        rubricEndorsed[rubricHash] = endorsed;
        emit RubricEndorsed(rubricHash, endorsed);
    }

    // ================================================================================== corpora (permissionless)

    /// @notice Publish a frozen prior-art snapshot. Built off-chain by offchain/snapshot/canonicalize.py.
    function publishCorpus(bytes32 corpusRoot, uint64 snapshotBlock, bytes32 manifestCid) external {
        if (corpusRoot == bytes32(0) || snapshotBlock >= block.number) revert InvalidCorpus();
        Corpus storage k = _corpora[msg.sender][corpusRoot];
        if (k.publishedAt != 0) revert CorpusExists();
        k.manifestCid = manifestCid;
        k.snapshotBlock = snapshotBlock;
        k.publishedAt = uint64(block.number);
        emit CorpusPublished(msg.sender, corpusRoot, snapshotBlock, manifestCid);
    }

    /// @notice Stops a corpus from backing new claims. Claims already bound to it are unaffected.
    function retireCorpus(bytes32 corpusRoot) external {
        Corpus storage k = _corpora[msg.sender][corpusRoot];
        if (k.publishedAt == 0) revert UnknownCorpus();
        k.retired = true;
        emit CorpusRetired(msg.sender, corpusRoot);
    }

    // ================================================================================== rubrics / lanes (permissionless)

    /// @notice The canonical rubric hash: commits to the document digest and every enforceable parameter.
    function rubricHashOf(bytes32 documentDigest, RubricParams calldata p) public pure returns (bytes32) {
        return keccak256(abi.encode(RUBRIC_TAG, documentDigest, p));
    }

    function registerRubric(bytes32 documentDigest, RubricParams calldata p) external returns (bytes32 rubricHash) {
        if (p.operator != msg.sender) revert NotOperator();
        _validateRubric(p);
        rubricHash = rubricHashOf(documentDigest, p);
        if (_rubrics[rubricHash].operator != address(0)) revert RubricExists(rubricHash);
        _rubrics[rubricHash] = p;
        rubricDocument[rubricHash] = documentDigest;
        emit RubricRegistered(rubricHash, p.operator, documentDigest, _rubrics[rubricHash]);
    }

    function retireRubric(bytes32 rubricHash) external {
        if (_rubrics[rubricHash].operator != msg.sender) revert NotOperator();
        rubricRetired[rubricHash] = true;
        emit RubricRetired(rubricHash);
    }

    /// @notice Operators curate the judge panel shared by all of their rubrics.
    function setPanelist(address judge, bool allowed) external {
        if (judge == address(0)) revert ZeroAddress();
        isPanelist[msg.sender][judge] = allowed;
        emit PanelistSet(msg.sender, judge, allowed);
    }

    function _validateRubric(RubricParams calldata p) private pure {
        if (p.corpusCurator == address(0)) revert InvalidRubric(1);
        if (p.threshold > MAX_SCORE) revert InvalidRubric(2);
        if (p.minReveals == 0 || p.minReveals > p.maxJudges || p.maxJudges > MAX_PANEL) revert InvalidRubric(3);
        if (p.commitBlocks == 0 || p.revealBlocks == 0 || p.challengeBlocks == 0 || p.resolutionBlocks == 0) {
            revert InvalidRubric(4);
        }
        if (p.maxCorpusAge == 0) revert InvalidRubric(5);
        if (p.challengerRewardBps > BPS) revert InvalidRubric(6);
        if (p.operatorFeeBps > MAX_OPERATOR_FEE_BPS) revert InvalidRubric(7);
        if (p.allowOutOfSnapshot && p.arbiter == address(0)) revert InvalidRubric(8);
    }

    // ================================================================================== registration

    /// @notice Register a claim bound to the frozen tuple (corpusRoot, submissionCid, rubricHash, snapshotBlock).
    ///         `submissionCid` is the canonical digest from canonicalize.py. The caller must have precommitted
    ///         `submissionCommitment(msg.sender, submissionCid, salt)` in an earlier block.
    function register(bytes32 corpusRoot, bytes32 submissionCid, bytes32 rubricHash, bytes32 salt)
        external
        payable
        returns (uint256 claimId)
    {
        RubricParams storage r = _rubrics[rubricHash];
        if (r.operator == address(0)) revert UnknownRubric(rubricHash);
        if (rubricRetired[rubricHash]) revert RubricIsRetired(rubricHash);
        Corpus storage k = _corpora[r.corpusCurator][corpusRoot];
        if (k.publishedAt == 0) revert UnknownCorpus();
        if (k.retired) revert CorpusIsRetired();
        if (block.number - k.snapshotBlock > r.maxCorpusAge) {
            revert CorpusTooOld(block.number - k.snapshotBlock, r.maxCorpusAge);
        }
        if (submissionCid == bytes32(0)) revert InvalidSubmission();
        if (reservedBy[submissionCid] != 0) revert SubmissionReserved(reservedBy[submissionCid]);
        uint256 required = uint256(r.submitterStake) + r.judgeFee;
        if (msg.value != required) revert WrongPayment(required, msg.value);
        _consumePrecommit(submissionCommitment(msg.sender, submissionCid, salt));

        claimId = ++claimCount;
        reservedBy[submissionCid] = claimId;
        Claim storage c = _claims[claimId];
        c.corpusRoot = corpusRoot;
        c.submissionCid = submissionCid;
        c.rubricHash = rubricHash;
        c.submitter = msg.sender;
        c.snapshotBlock = k.snapshotBlock;
        c.status = ClaimStatus.Open;
        c.registeredAt = uint64(block.number);
        c.commitEnd = uint64(block.number) + r.commitBlocks;
        c.revealEnd = c.commitEnd + r.revealBlocks;
        c.challengeEnd = c.revealEnd + r.challengeBlocks;
        c.protocolFeeBps = protocolFeeBps;
        c.pool = uint128(msg.value);
        _depositLocked(msg.value);

        emit ClaimRegistered(
            claimId, claimKeyOf(claimId), msg.sender, corpusRoot, submissionCid, rubricHash, c.snapshotBlock
        );
    }

    // ================================================================================== commit-reveal judging

    /// @notice Hash of the frozen tuple a claim is bound to.
    function claimKeyOf(uint256 claimId) public view returns (bytes32) {
        Claim storage c = _claims[claimId];
        return keccak256(abi.encode(c.corpusRoot, c.submissionCid, c.rubricHash, c.snapshotBlock));
    }

    /// @notice A vote commitment is bound to chain, registry, claim, frozen tuple AND judge. Copying another
    ///         judge's commitment, or replaying a reveal on another claim, therefore cannot verify.
    function voteCommitment(uint256 claimId, address judge, uint16 score, bytes32 salt, bytes32 rationaleHash)
        public
        view
        returns (bytes32)
    {
        return keccak256(abi.encode(_domain(VOTE_TAG), claimId, claimKeyOf(claimId), judge, score, salt, rationaleHash));
    }

    function commitVote(uint256 claimId, bytes32 commitment) external {
        Claim storage c = _claims[claimId];
        if (c.status != ClaimStatus.Open || block.number >= c.commitEnd) revert NotInCommitPhase(claimId);
        RubricParams storage r = _rubrics[c.rubricHash];
        if (!isPanelist[r.operator][msg.sender]) revert NotPanelist();
        if (msg.sender == c.submitter) revert SubmitterCannotJudge();
        Vote storage v = _votes[claimId][msg.sender];
        if (v.state != VoteState.None) revert AlreadyCommitted();
        if (c.panelSize >= r.maxJudges) revert PanelFull();

        v.commitment = commitment;
        v.state = VoteState.Committed;
        c.panelSize += 1;
        _panel[claimId].push(msg.sender);
        if (r.judgeTokenStake > 0) staking.lock(msg.sender, r.judgeTokenStake);
        emit VoteCommitted(claimId, msg.sender, commitment);
    }

    /// @notice Reveal during [commitEnd, revealEnd). Late reveals and mismatched preimages revert; an
    ///         unrevealed commitment forfeits its token stake at settlement.
    function revealVote(uint256 claimId, uint16 score, bytes32 salt, bytes32 rationaleHash) external {
        Claim storage c = _claims[claimId];
        if (c.status != ClaimStatus.Open || block.number < c.commitEnd || block.number >= c.revealEnd) {
            revert NotInRevealPhase(claimId);
        }
        Vote storage v = _votes[claimId][msg.sender];
        if (v.state != VoteState.Committed) revert NotCommitted();
        if (score > MAX_SCORE) revert ScoreOutOfRange(score);
        if (voteCommitment(claimId, msg.sender, score, salt, rationaleHash) != v.commitment) {
            revert CommitmentMismatch();
        }
        v.state = VoteState.Revealed;
        v.score = score;
        v.rationaleHash = rationaleHash;
        c.reveals += 1;
        if (score >= _rubrics[c.rubricHash].threshold) c.approvals += 1;
        emit VoteRevealed(claimId, msg.sender, score, rationaleHash);
    }

    /// @notice Anyone who knows a judge's preimage during the commit phase can prove it. The vote is voided,
    ///         the judge's token stake is slashed, and the reporter earns LEAK_REPORTER_BPS of it. Sharing or
    ///         selling a vote off-chain therefore hands the buyer a way to slash the seller.
    function reportLeakedVote(uint256 claimId, address judge, uint16 score, bytes32 salt, bytes32 rationaleHash)
        external
    {
        Claim storage c = _claims[claimId];
        if (c.status != ClaimStatus.Open || block.number >= c.commitEnd) revert NotInCommitPhase(claimId);
        Vote storage v = _votes[claimId][judge];
        if (v.state != VoteState.Committed) revert NotCommitted();
        if (voteCommitment(claimId, judge, score, salt, rationaleHash) != v.commitment) revert CommitmentMismatch();
        v.state = VoteState.Leaked;
        _slashStake(judge, _rubrics[c.rubricHash].judgeTokenStake, msg.sender, LEAK_REPORTER_BPS);
        emit VoteLeaked(claimId, judge, msg.sender);
    }

    // ================================================================================== finalization

    /// @notice Permissionless. Callable once the challenge window has closed and every challenge is either
    ///         resolved or past its arbiter deadline. Liveness never depends on the number of challenges.
    function finalize(uint256 claimId) external {
        Claim storage c = _claims[claimId];
        if (
            c.status != ClaimStatus.Open || block.number < c.challengeEnd
                || (c.pendingChallenges != 0 && block.number < c.latestResolveBy)
        ) revert NotFinalizable(claimId);
        _settleClaim(claimId, false, 0);
    }

    function _settleClaim(uint256 claimId, bool upheld, uint256 challengeId) internal override {
        Claim storage c = _claims[claimId];
        RubricParams storage r = _rubrics[c.rubricHash];
        bool quorum = c.reveals >= r.minReveals;
        ClaimStatus status;
        if (upheld) status = ClaimStatus.Overturned;
        else if (!quorum) status = ClaimStatus.Void;
        else if (uint256(c.approvals) * 2 > c.reveals) status = ClaimStatus.Accepted;
        else status = ClaimStatus.Rejected;

        // Effects before any external call.
        c.status = status;
        if (status != ClaimStatus.Accepted && reservedBy[c.submissionCid] == claimId) {
            delete reservedBy[c.submissionCid];
        }

        address challenger = upheld ? _challenges[challengeId].challenger : address(0);
        address[] memory paid = _settlePanel(claimId, r, upheld, quorum, challenger);
        _distribute(
            claimId,
            SettlementInput({
                submitterStake: r.submitterStake,
                judgeFee: r.judgeFee,
                protocolFeeBps: c.protocolFeeBps,
                operatorFeeBps: r.operatorFeeBps,
                challengerRewardBps: r.challengerRewardBps,
                reveals: c.reveals,
                approvals: c.approvals,
                quorum: quorum,
                upheld: upheld
            }),
            challenger,
            paid
        );
        emit ClaimSettled(claimId, status, c.reveals, c.approvals, upheld ? challengeId : 0);
    }

    /// @dev Token side of settlement. Revealed judges get their stake back, unless a prior-art challenge was
    ///      upheld and they approved: then they are slashed like non-revealers (rubber-stamping is never free).
    ///      Returns the judges entitled to an ETH fee share.
    function _settlePanel(uint256 claimId, RubricParams storage r, bool upheld, bool quorum, address challenger)
        private
        returns (address[] memory paid)
    {
        address[] storage panel = _panel[claimId];
        uint256 n = panel.length;
        paid = new address[](n);
        uint256 k;
        for (uint256 i = 0; i < n; ++i) {
            address judge = panel[i];
            Vote storage v = _votes[claimId][judge];
            if (v.state == VoteState.Revealed && !(upheld && v.score >= r.threshold)) {
                if (r.judgeTokenStake > 0) staking.unlock(judge, r.judgeTokenStake);
                if (quorum) paid[k++] = judge;
            } else if (v.state != VoteState.Leaked) {
                // Unrevealed, or an approval falsified by verified prior art.
                _slashStake(judge, r.judgeTokenStake, challenger, r.challengerRewardBps);
            }
        }
        assembly ("memory-safe") {
            mstore(paid, k)
        }
    }

    function _slashStake(address judge, uint256 amount, address beneficiary, uint256 beneficiaryBps) private {
        if (amount == 0) return;
        uint256 toBeneficiary = beneficiary == address(0) ? 0 : amount * beneficiaryBps / BPS;
        if (toBeneficiary > 0) staking.slash(judge, toBeneficiary, beneficiary);
        if (amount > toBeneficiary) staking.slash(judge, amount - toBeneficiary, treasury);
    }

    function _treasury() internal view override returns (address) {
        return treasury;
    }

    // ================================================================================== views

    function getClaim(uint256 claimId) external view returns (Claim memory) {
        return _claims[claimId];
    }

    function getVote(uint256 claimId, address judge) external view returns (Vote memory) {
        return _votes[claimId][judge];
    }

    function getPanel(uint256 claimId) external view returns (address[] memory) {
        return _panel[claimId];
    }

    function getRubric(bytes32 rubricHash) external view returns (RubricParams memory) {
        return _rubrics[rubricHash];
    }

    function getCorpus(address curator, bytes32 corpusRoot) external view returns (Corpus memory) {
        return _corpora[curator][corpusRoot];
    }

    function phaseOf(uint256 claimId) external view returns (Phase) {
        Claim storage c = _claims[claimId];
        if (c.status == ClaimStatus.None) return Phase.None;
        if (c.status != ClaimStatus.Open) return Phase.Settled;
        if (block.number < c.commitEnd) return Phase.Commit;
        if (block.number < c.revealEnd) return Phase.Reveal;
        if (block.number < c.challengeEnd) return Phase.Challenge;
        return Phase.Finalizable;
    }
}
