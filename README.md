# Novelty Judge Protocol

> **Unaudited research code. Do not deploy with real funds.** Token parameters are placeholders.

[![CI](https://github.com/Mattboss10/novelty-judge-protocol/actions/workflows/ci.yml/badge.svg)](https://github.com/Mattboss10/novelty-judge-protocol/actions/workflows/ci.yml)

A deterministic judging protocol for real-world novelty. Blockchains cannot verify meaning, so the protocol
does not pretend subjectivity away. It makes everything around the subjective judgment deterministic:

1. **the frozen inputs**: a prior-art corpus committed as a Merkle root, the submission's canonical digest,
   and a hashed rubric, all bound to a block height;
2. **the judgment**: blind commit-reveal scoring by a staked panel against the rubric's threshold;
3. **the dispute**: optimistic, bonded, *evidence-first* prior-art challenges. An exact duplicate inside the
   snapshot is settled mechanically by a Merkle proof. Anything subtler goes to the lane's arbiter, and only
   with a verifiable pointer;
4. **the money**: settlement that provably conserves every wei.

Novelty is split into two layers. **Prior-art non-existence** can be mechanized: does this exact normalized
artifact already appear in the snapshot? **Non-obviousness** stays subjective but bounded: does the diff clear
the rubric? Proving that prior art *exists* is cheap with a counter-example; proving it does *not* exist is
impossible. So the protocol settles optimistically and lets challengers bring the evidence.

See [docs/PROJECT_CONTEXT.md](docs/PROJECT_CONTEXT.md) for the design brief and
[docs/TOKENOMICS.md](docs/TOKENOMICS.md) for the token, fees and governance.

## Lifecycle

```
precommit ─▶ register ─▶ commit votes ─▶ reveal votes ─▶ challenge window ─▶ finalize ─▶ withdraw
 (hash only,  (stake S +   (blind, token    (late reveals     (bonded pointer     (anyone;     (pull
  next block)  fee F, ETH)  stake locked)    and bad salts      into the frozen     conserved    payments)
                                             revert)            corpus)             payout)
```

| Step | What is enforced |
|---|---|
| Register | `(corpusRoot, submissionCid, rubricHash, snapshotBlock)` frozen forever; the corpus must be published by the rubric's curator, not retired, and no older than `maxCorpusAge`; the CID can't be reserved twice. |
| Precommit | Registrations and challenges are first committed as a hash bound to the sender, and the reveal must come in a **later block**. A mempool observer can't copy them. |
| Commit / reveal | The vote commitment binds the domain (chain id and contract), the claim, the frozen tuple, the judge, the score, the salt and the rationale hash. It can't be replayed on another claim or copied by another judge. Reveals outside `[commitEnd, revealEnd)` revert. |
| Leak slashing | Anyone who shows a judge's commitment opening during the commit phase slashes that judge's stake (50% to the reporter). This makes vote-selling and copying unenforceable. |
| Verdict | Quorum = `reveals >= minReveals`. Accepted iff a strict majority of revealed scores are `>= threshold` (equivalent to the lower median clearing it). No quorum → Void, and the submitter is refunded. |
| Challenge | **In-snapshot:** a Merkle proof of a `(kind, pathHash, digest)` leaf under the claim's own `corpusRoot`. If `digest == submissionCid` it is upheld on the spot, with no human involved. Otherwise the arbiter rules before `resolveBy`, or the challenge expires and the bond is refunded. **Out-of-snapshot:** only if the rubric allows it, with a higher bond, and always arbiter-ruled. |
| Settlement | `PayoutMath.compute` (pure, fuzzed) splits `S + F` exactly. On an upheld challenge, approving judges forfeit their fee share **and** token stake; dissenters keep theirs. Non-revealers are slashed. |

## Invariants and where they are tested

| Invariant | Enforcement | Tests |
|---|---|---|
| Frozen binding | `Claim` stores the tuple; votes and challenges hash `claimKey` | `NoveltyRegistry.t.sol` |
| No wall clock, no external RPC in `src/` | All windows are block numbers; the only external calls are the staking vault and `withdraw` | grep-able; see `CLAUDE.md` |
| Conservation: `totalDeposited == lockedEscrow + totalPayouts + totalSlashed + totalTreasury` | Checked inside every settlement; `AccountingMismatch` reverts | `invariant/ProtocolInvariant.t.sol` (5 invariants, ~6k random calls per run, zero reverts, final liveness drain) |
| No stuck funds | Pull-based `withdraw`; stale challenges expire; force-fed ETH is sweepable to the treasury | `ChallengeEscrow.t.sol`, `afterInvariant` |
| Evidence-first overrides | No admin path changes a claim; governance powers are prospective and capped | `ChallengeEscrow.t.sol` (governance section) |
| Deterministic off-chain prep | Pinned schema, profile and normalizer ids; golden files | `offchain/snapshot/test_canonicalize.py`, `CorpusVectors.t.sol` |

The context doc's `totalDeposits == totalPayouts + totalSlashed + totalTreasury + lockedEscrow` is exactly
the on-chain identity above. Released value is credited to `owed` and leaves only through `withdraw`, so the
contract also maintains `balance == lockedEscrow + totalOwed`.

## Layout

```
src/
  NoveltyRegistry.sol        corpora, rubric lanes, panels, registration, commit-reveal, verdicts
  ChallengeEscrow.sol        ETH ledger, challenges, conservation-checked settlement (+ library PayoutMath)
  NoveltyTypes.sol           shared structs, enums, constants
  libraries/CorpusMerkle.sol on-chain verifier for novelty-manifest/v1 roots
  token/NoveltyToken.sol     NOVL: fixed-supply ERC20 + Permit + Votes (block-number clock)
  token/JudgeStaking.sol     judge stake vault; only the registry can lock, unlock or slash
  governance/NoveltyGovernor.sol  OpenZeppelin Governor, block clock
  periphery/NoveltyLens.sol  read-only helpers (ledger, previews), split out for contract size
script/Deploy.s.sol          deploys and wires everything to governance
offchain/snapshot/
  canonicalize.py            corpus canonicalizer + Merkle/CID manifest builder (stdlib only)
  fixture_corpus.py          fixture spec; regenerates the golden files
  fixtures/manifest.json     golden manifest
test/                        Foundry unit, fuzz, invariant and cross-language tests
test/fixtures/corpus_vectors.json   Python-generated vectors read by CorpusVectors.t.sol
```

## Commands

```bash
npm install                                  # OpenZeppelin Contracts 5.6.1 into node_modules
```

```bash
forge test                                   # everything: unit, fuzz, invariant, cross-language
```

```bash
forge test --fuzz-seed 0x1234                # deterministic fuzz replay
```

```bash
forge test --match-contract Invariant        # stateful invariant suite
```

```bash
pytest offchain/snapshot                     # off-chain canonicalizer (Python >= 3.10, stdlib only)
```

```bash
forge script script/Deploy.s.sol             # dry-run deployment (env overrides are listed in the script)
```

### Off-chain canonicalizer

```bash
python offchain/snapshot/canonicalize.py manifest ./corpus -o manifest.json   # prints root + manifestCid
```

```bash
python offchain/snapshot/canonicalize.py digest ./my-submission               # submissionCid (file or dir)
```

```bash
python offchain/snapshot/canonicalize.py prove manifest.json papers/a.txt     # CounterExample + proof
```

```bash
python offchain/snapshot/canonicalize.py verify manifest.json --dir ./corpus
```

Every file passes through `json/v1` → `text/v1` → `raw/v1`. The first normalizer that accepts the
**content** wins (file extensions are ignored), so renaming a file doesn't dodge normalization. Line endings,
BOMs, trailing whitespace, Unicode composition, JSON key order, formatting and number spelling all collapse
to one digest. A directory's digest is the root of its own manifest. A copied repository therefore matches
the corpus `tree` entry wherever it sits, and the on-chain check `ce.digest == submissionCid` fires
mechanically. Structural normalizers (ASTs, canonical graphs) plug in with `--plugin` under new, versioned
profile ids. Output is byte-identical across processes, hash seeds, locales and Python versions (see the
module docstring for how Unicode normalization is pinned).

## Toolchain notes

- Solidity 0.8.30, EVM `cancun`, optimizer 200 runs, no via-IR. `NoveltyRegistry` is 23.1 KB of runtime code,
  under the 24 KB EIP-170 limit; read-only helpers live in `NoveltyLens` to keep that margin.
- No forge-std and no git submodules. `test/utils/TestBase.sol` vendors the cheatcode subset the suite uses,
  so `forge test` runs offline once `npm install` has run.
- `fs_permissions` allows reads from `./test/fixtures` only, for the golden vectors.

## Design decisions worth knowing

- **Precommit-then-act** for registration and challenges, rather than a commit-reveal protocol that needs a
  second user transaction later. The commitment binds the sender, and acting in the same block is refused.
- **Governor without a TimelockController.** OpenZeppelin's timelock uses timestamps, which would bring wall
  clock into `src/`. Governance powers here are all prospective and capped (fee ≤ 20%, snapshotted per claim
  at registration), so a delay adds little. A block-based timelock is an easy addition if wanted.
- **Lanes are permissionless.** Anyone can register a rubric (which names its operator, arbiter, corpus curator
  and every economic parameter), run a panel and earn an operator fee. Governance can only *endorse* lanes as a
  signal, or change the protocol fee for future claims.
- **ETH for fees and bonds, NOVL for judge stake.** Claim economics stay simple and conserved in one asset.
  The token carries the security role (slashable stake) and governance.

## Known limitations

- **Panels are operator-curated allowlists, not random draws.** Sortition (for example a VRF or RANDAO-based
  draw weighted by stake) is the natural next step for open-ended domains.
- **The arbiter is trusted** for non-mechanical challenges in its lane, and lanes choose their arbiter.
  Appeals to a larger staked jury are not built yet.
- **Exact duplicates only, mechanically.** Renaming one file inside a copied directory changes the tree digest.
  The renamed file still matches its corpus file entry, which is the evidence an arbiter sees, but that
  challenge is no longer automatic. Similarity proofs (zkVM/TEE) are future work.
- **Unicode:** characters assigned after Unicode 3.2 are left unnormalized by design (see `canonicalize.py`).
- **Content availability** is off-chain. The protocol binds content by hash. Curators and submitters must pin
  the canonical bytes (file CIDs are standard CIDv1 raw).
- Not audited. Parameters in tests and in the deploy script are placeholders.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for setup and the rules every change must keep. Report
vulnerabilities privately as described in [SECURITY.md](SECURITY.md).

## License

Apache-2.0 (see `LICENSE` and `NOTICE`). The explicit patent grant matters for a protocol about inventions:
contributors license any patents their contributions read on, and lose that license if they sue over the code.
