# Security policy

**Status: unaudited.** Do not deploy these contracts with real funds yet.

## Reporting a vulnerability

Please report vulnerabilities **privately** through GitHub: open the repository's **Security** tab and choose
**Report a vulnerability**. Do not open a public issue, pull request or discussion about it.

Please include:

- the affected contract or script and the commit hash;
- what an attacker can do (steal or lock funds, break conservation, overturn or force a verdict, censor
  challenges, skew canonicalization so different content gets the same digest, ...);
- a proof of concept, ideally a Foundry test or a pytest case.

We aim to acknowledge reports within 3 business days and to agree on a disclosure timeline with you.
Please give us reasonable time to fix the issue before disclosing it publicly.

## Scope

In scope: everything in `src/`, `script/` and `offchain/snapshot/canonicalize.py`.
Of particular interest: accounting conservation, reentrancy and pull payments, commit-reveal and precommit
front-running, Merkle proof forgery, slashing logic, governance overreach, and nondeterminism in the
canonicalizer.

Out of scope: test-only helpers in `test/`, placeholder parameters, and issues that require a lane's own
operator or arbiter to act against that lane (they are trusted by design; see the README's limitations).
