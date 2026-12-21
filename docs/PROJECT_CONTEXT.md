# Project Context: Deterministic Novelty-Judging Protocol

## 1. Vision & Problem Statement
We are building a **deterministic judging protocol for real-world novelty**.

In traditional blockchain oracle pipelines, transport and basic aggregation (e.g., liquid price feeds) are commoditized. The hardest unsolved problem sits at the **epistemic boundary**: converting messy, subjective, or off-chain real-world claims (*"Is this genuinely new?"*) into bounded, reproducible, and slashable on-chain state transitions.

Because blockchains cannot natively verify real-world meaning, this protocol does **not** pretend subjectivity doesn't exist. Instead, it enforces determinism over:
1. The **frozen input and prior-art corpus**
2. The **canonical judging rubric**
3. The **dispute, evidence, and payout state machine**

## 2. Core Mental Model
We decompose "novelty" into two separate layers:
- **Prior-Art Non-Existence (Mechanizable):** Does this exact structure, AST, graph, document, or normalized representation appear in the frozen corpus snapshot before block height $H$?
- **Non-Obviousness / Value (Subjective, Bounded):** Given a verifiable diff against the closest prior art, does the submission clear the threshold defined in the hashed rubric?

**Key asymmetry:** Proving *existence* of prior art via a counter-example is vastly cheaper than proving global *non-existence*. Therefore, the protocol uses **optimistic settlement backed by evidence-first prior-art challenges** rather than forcing on-chain judges to search the entire universe up front.

## 3. Protocol Lifecycle (State Machine)
1. **Register:** A submitter creates a claim bound to `(corpusRoot, submissionCid, rubricHash, snapshotBlock)` and posts the required stake.
2. **Commit Phase (Blind Judging):** Judges commit `keccak256(score, salt, rationaleHash)` without seeing peer votes.
3. **Reveal Phase:** Judges reveal `score`, `salt`, and `rationaleHash`. Late reveals or mismatched salts revert.
4. **Optimistic Challenge Window:** Before finalization, any challenger can post a bond and submit a structured prior-art counter-example (pointer + diff referencing the frozen corpus).
5. **Resolution:**
   - *Unchallenged or invalid challenge:* Submission finalizes; deterministic payouts execute.
   - *Valid challenge:* Submission is rejected; challenger recovers bond plus a reward from slashed submitter/negligent-judge stakes.
6. **Finalize & Payout:** On-chain math distributes funds strictly conserving total value.

## 4. Non-Negotiable Invariants
- **Frozen State Binding:** Every judgment and challenge binds strictly to `(corpusRoot, submissionCid, rubricHash, snapshotBlock)`. No moving targets.
- **No Unbounded Wall-Clock / External Calls:** Smart contracts must rely only on block numbers/timestamps passed through deterministic state transitions—no external RPC assumptions.
- **Accounting Conservation:** At all times, `totalDeposits == totalPayouts + totalSlashed + totalTreasury + lockedEscrow`. No funds may be permanently stuck.
- **Evidence-First Overrides:** No silent admin overrides. overturning an approved submission requires a bonded counter-example or defined fallback jury state.
- **Deterministic Off-Chain Prep:** Any off-chain canonicalization or Merkle-manifest script must produce identical hashes across runs (sorted keys, pinned schemas, normalized whitespace/encodings).

## 5. Key Failure Modes to Design Against
- **Near-Duplicate Gaming (Goodhart's Law):** Slightly mutating a submission to evade exact hashes. Design canonicalization hooks so structural normalization (e.g., ASTs, sorted JSON, canonical graphs) can plug in later.
- **Lazy Rubber-Stamping / Rational Apathy:** Judges approving everything to collect fees. Judge rewards must remain slashable/at-risk if an approved submission is overturned by a valid prior-art challenge.
- **Commit–Reveal Front-Running / Griefing:** Prevent copying votes in the commit phase and ensure revealing is incentivized (unrevealed commits forfeit stake).
- **Out-of-Snapshot Prior Art:** Clearly separate *in-snapshot* prior art (mechanically verifiable against `corpusRoot`) from *out-of-snapshot* prior art (requires an explicit governance/jury policy decision).

## 6. Two Target Domains (Keep Interfaces Extensible)
- **Digital / Formalizable Novelty** (code, math, proofs, algorithms, CAD): Future integration with zkVM / TEE verifiers to prove similarity checks or test-harness execution off-chain.
- **Open-Ended Real-World Novelty** (physical inventions, research, processes): Relies on optimistic prior-art challenges plus tiered, randomly drawn human juries adjudicating only the contested diff.

## 7. Initial Milestone Scope (MVP)
Build the minimal, testable core first:
- `src/NoveltyRegistry.sol`: Submission registration, frozen tuple binding, commit-reveal judge voting.
- `src/ChallengeEscrow.sol`: Challenge bonds, challenge window, counter-example event emission, resolution hook, and conservation-checked payout/slashing logic.
- `offchain/snapshot/canonicalize.py`: Deterministic directory canonicalization and Merkle/CID manifest builder.
- `test/`: Foundry unit and invariant tests covering replay/front-running on reveals, bond griefing, invalid counter-examples, and strict accounting conservation.