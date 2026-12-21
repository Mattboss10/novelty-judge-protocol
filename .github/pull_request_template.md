## What and why

<!-- What does this change, and why is it needed? Link the issue if there is one. -->

## Checklist

- [ ] Tests added or updated, and `forge test` and `pytest offchain/snapshot` pass
- [ ] `forge fmt --check` and `forge build --sizes` pass (NoveltyRegistry under 24,576 bytes)
- [ ] No `block.timestamp` or external RPC assumptions in `src/`
- [ ] Accounting conservation unaffected, or the invariant handler was extended to cover the change
- [ ] No change to the output of an existing normalizer or profile id (or golden files regenerated and explained)
