# Novelty Judge Protocol

## Commands
- Install deps (once): `npm install` (OpenZeppelin Contracts into node_modules; no forge-std, no submodules)
- Build & unit tests: `forge test`
- Deterministic fuzz replay: `forge test --fuzz-seed 0x1234`
- Gas & invariant check: `forge test --match-contract Invariant`
- Off-chain snapshot tests: `pytest offchain/snapshot`
- Regenerate golden files after an intended canonicalizer change: `python offchain/snapshot/fixture_corpus.py`
- Contract sizes (NoveltyRegistry must stay under 24,576 B): `forge build --sizes`

## Core Invariants
- Every judgment binds to a frozen `(corpusRoot, submissionCid, rubricHash, blockHeight)`.
- Commit-reveal judging must reject reveals after deadline or mismatched salts.
- Optimistic prior-art challenges require a bond and a verifiable counter-example pointer; no silent overrides.
- Payout math must be conserved across `stake + bonds == payouts + slashed + treasury` (no stuck funds).
  On-chain: `totalDeposited == lockedEscrow + totalPayouts + totalSlashed + totalTreasury`.

## Boundaries
- Do not add external RPC calls or wall-clock assumptions inside `src/*.sol` (no `block.timestamp`; windows are block numbers).
- Keep canonicalization logic deterministic across Python runs (sorted keys, pinned schemas).
  Never change the behaviour of an existing normalizer/profile id; add a new versioned id instead.
- The Merkle scheme in `offchain/snapshot/canonicalize.py` and `src/libraries/CorpusMerkle.sol` must change together;
  `test/CorpusVectors.t.sol` and the pytest golden tests catch drift.
- Governance powers stay prospective and capped; nothing may alter an existing claim, vote, challenge or payout.

## Layout
- `src/ChallengeEscrow.sol` (abstract, ETH ledger + challenges + `PayoutMath`) is inherited by `src/NoveltyRegistry.sol`.
- Token layer: `src/token/`, governor: `src/governance/`, read-only helpers: `src/periphery/NoveltyLens.sol`.
- Tests use the vendored `test/utils/TestBase.sol` (Vm cheatcode subset) and `test/utils/ProtocolFixture.sol`.

## Company lobby

This repository is part of Bitseek. Company-level facts (teams, products, every repository and
its daily status, decisions, reports) live in the private repository Mattboss10/bitseek-lobby.
Read it for questions about the company as a whole, and update it in the same session when a
company-level fact changes: a release, a price, a product's status, a new repository. If it is
not in your session, ask for it to be added.
