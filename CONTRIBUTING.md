# Contributing

Thanks for helping build the Novelty Judge Protocol. This project holds funds and produces verdicts people
rely on, so the bar is correctness first. Contributions are welcome under the [Apache-2.0](LICENSE) licence:
by opening a pull request you agree your contribution is licensed under it (section 5 of the licence).

## Setup

You need [Foundry](https://book.getfoundry.sh/getting-started/installation), Node.js (for OpenZeppelin) and
Python 3.10 or newer (standard library only; `pytest` for the tests).

```bash
npm install
```

```bash
forge test
```

```bash
pytest offchain/snapshot
```

The repo vendors a minimal cheatcode interface (`test/utils/TestBase.sol`) instead of forge-std, so there are
no git submodules.

## Before you open a pull request

All of these run in CI and must pass:

```bash
forge fmt --check && forge build --sizes && forge test && forge test --fuzz-seed 0x1234
```

```bash
pytest offchain/snapshot
```

- **Add tests with every change.** Bug fixes come with a test that fails without the fix. New state
  transitions need unit tests, and anything touching money needs the invariant suite to stay green
  (`forge test --match-contract Invariant`); extend `test/invariant/ProtocolHandler.sol` when you add an action.
- **Keep `NoveltyRegistry` under the 24,576-byte contract-size limit** (`forge build --sizes`). Read-only
  helpers belong in `src/periphery/NoveltyLens.sol`.
- **Keep pull requests focused.** One change per PR; explain the why, not just the what.

## Rules that are not negotiable

These are the protocol's invariants. A PR that breaks one will not be merged, however useful otherwise.

1. **No wall clock, no external RPC in `src/`.** Every window is a block number; never read `block.timestamp`.
2. **Frozen binding.** Every vote and challenge binds to `(corpusRoot, submissionCid, rubricHash, snapshotBlock)`.
3. **Conservation.** `totalDeposited == lockedEscrow + totalPayouts + totalSlashed + totalTreasury`, with no
   stuck funds. Value leaves only through pull-based `withdraw`.
4. **Evidence-first, no silent overrides.** Nothing (including governance) may change an existing claim,
   vote, challenge or payout. Governance powers stay prospective and capped.
5. **Deterministic off-chain prep.** Never change the output of an existing normalizer or profile id
   (`text/v1`, `json/v1`, `raw/v1`, `default/v1`). New behaviour gets a new versioned id. If you change
   canonicalization on purpose, regenerate the golden files with `python offchain/snapshot/fixture_corpus.py`
   and explain the change in the PR.
6. **The Merkle scheme changes on both sides at once.** `offchain/snapshot/canonicalize.py` and
   `src/libraries/CorpusMerkle.sol` must agree; `test/CorpusVectors.t.sol` checks the Python vectors on-chain.

## Good places to start

See *Known limitations* in the [README](README.md): random panel selection (sortition), appeals above a
lane's arbiter, structural normalizer plug-ins (code ASTs, chemistry graphs, CAD), vesting contracts for the
token allocation, and a block-based timelock for the governor.

## Security issues

Do **not** open public issues for vulnerabilities. Follow [SECURITY.md](SECURITY.md).
