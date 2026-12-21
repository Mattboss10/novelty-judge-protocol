# Tokenomics: NOVL

**Status: design proposal.** The contracts implement the mechanisms described here: the token, staking,
slashing, fees, governor and lanes. Every number below (supply, allocations, fee levels) is a placeholder
to be set with real data, legal advice and community input. Nothing here is investment, legal or tax advice.

## 1. What the protocol sells, and to whom

The product is a **credible, reproducible novelty verdict**: "this artifact cleared rubric R against corpus C
at block H, and survived a bonded prior-art challenge window". Buyers include:

- **Grant programs, hackathons, bounties and retro-funding rounds** that pay for originality and get gamed
  by near-duplicates;
- **Research and IP pipelines** (DeSci DAOs, university tech-transfer offices, IP-NFT platforms) that want a
  cheap, public prior-art screen before expensive human review;
- **Developer platforms and marketplaces** that want "is this a copy?" as an API, with an on-chain receipt.

Revenue comes from per-claim **judge fees** paid in ETH by submitters. Two cuts are taken from each fee: the
lane operator's fee and the protocol fee. Further revenue comes from **forfeited value** (submitter stakes,
lazy judges' shares, losing bonds), which pays challengers first and the treasury second.

## 2. Lessons from earlier designs

| Design | Mechanism | What we take | What we avoid |
|---|---|---|---|
| **Kleros (PNK)** | Jurors stake PNK, are drawn with probability proportional to stake, earn arbitration fees (in ETH), lose stake for incoherent votes; appeals escalate to larger juries | Work token: stake buys the *right to work* and is what's at risk; fees in a neutral asset | Pure coherence (Schelling) slashing punishes honest minorities; we slash on *evidence* (upheld challenges) and non-participation, not on disagreement |
| **UMA (optimistic oracle + DVM)** | Assertions pass unless disputed with a bond; disputes escalate to token-holder vote; security argued as cost-of-corruption > profit-from-corruption | Optimistic settlement + bonded disputes; explicit CoC > PfC budgeting | Every dispute going to the whole token-holder base; we keep disputes in the lane and evidence-first |
| **Augur (REP)** | Reporters stake on outcomes; fork as last resort; fees to REP holders | Bonds sized to the stakes being decided | Fork-based finality: too heavy for per-claim verdicts |
| **Chainlink staking** | Node operators stake LINK; alerting rewards for reporting downtime | "Watcher" rewards: our leak reports and challenges are paid from slashed value | Reward emissions decoupled from usage |
| **The Graph (GRT)** | Indexers stake, delegators back them, curators signal; query fees paid per use | `stakeFor`: institutions back their own panelists; per-use fees | Complex three-sided curation markets at launch |
| **Curve / Ocean (ve-locking)** | Lock tokens for voting weight and fee share | (Optional, later) time-weighted governance | Bribe markets and gauge wars around emissions |
| **API3** | Pooled staking insures data feeds; DAO governs | Treasury as an explicit insurance/backstop budget | — |
| **Numerai (NMR)** | Data scientists stake on their models; burned if wrong | Skin in the game on a *judgment* | Burning: we redirect forfeits to challengers who did the work |
| **Optimism RetroPGF** | Funding allocated after impact is visible | Natural customer: novelty screens for retro-funding rounds | — |
| **Molecule / VitaDAO / Story Protocol** | On-chain IP registration and licensing | Integration targets: a verdict can gate IP-NFT minting | Coupling our token to any single IP standard |
| **Reality.eth** | Escalating bonds, arbitrator fallback | Pluggable arbiter per lane; bonds per lane | Unbounded escalation games |

The consistent lesson: tokens that **secure work** (stake, slashing, rights to fees) hold up better than
tokens that are only a payment medium or rely on emissions. Fees in a neutral asset (ETH, stablecoins) keep
customer pricing sane.

## 3. Design

### 3.1 Roles

| Role | Puts at risk | Earns |
|---|---|---|
| Submitter | Stake `S` (ETH) | Verdict; `S` back unless overturned |
| Judge (panelist) | `judgeTokenStake` NOVL per claim, locked from commit to settlement | Equal share of the judge fee (ETH) |
| Challenger | Bond (ETH), higher for out-of-snapshot claims | Bond back + `challengerRewardBps` of forfeits when upheld |
| Lane operator (institution) | Reputation; runs the panel and the arbiter | `operatorFeeBps` of every judge fee in its lane |
| Corpus curator | Reputation | (Lane-level arrangement; future: curation fees) |
| NOVL holders / DAO | Protocol risk | Protocol fee, treasury share of forfeits, governance |

### 3.2 Fee flow (per claim, all ETH, from `PayoutMath`)

```
judge fee F ──┬─ operatorFeeBps  ─▶ lane operator
              ├─ protocolFeeBps  ─▶ treasury (DAO governor)        snapshotted at registration, cap 20%
              └─ remainder ──────▶ revealed judges, equal shares   (dust ─▶ treasury)

upheld challenge:  S + approving judges' shares ─▶ challengerRewardBps to challenger, rest to treasury
                   approving judges' NOVL stake  ─▶ slashed, challenger share / treasury
non-revealing judges' NOVL stake ─▶ slashed;   leaked vote ─▶ 50% to the reporter, rest to treasury
no quorum: submitter refunded S + F (no service delivered)
```

This answers the "lazy rubber-stamping" failure mode directly. Approving a copy costs the judge its fee
share **and** its token stake. Dissenting on a copy costs nothing.

### 3.3 Token

- **NOVL**: fixed supply, minted once (placeholder: 1,000,000,000). ERC20 + Permit + Votes, block-number
  clock. No mint function, no emissions in the base contract.
- **Utility**: (1) staking to judge; locked per claim and slashable; (2) governance of protocol parameters;
  (3) optionally, later: fee-share for stakers via governance-directed treasury distributions.
- **Security budget**: for a lane deciding claims worth up to `V` to an attacker, require
  `judgeTokenStake × panel majority × NOVL price > V` (cost of corruption > profit from corruption, as in UMA).
  Lanes with high-value claims should raise `judgeTokenStake` and `minReveals`. The registry lets each lane
  set both.

### 3.4 Placeholder allocation (to be decided)

| Bucket | Share | Notes |
|---|---|---|
| Community and ecosystem (judges, challengers, grants to lanes) | 40% | Distributed by governance over years, not emitted |
| DAO treasury | 20% | Insurance backstop, audits, arbiter-appeal fund |
| Core contributors | 20% | 1-year cliff, 4-year vesting |
| Early supporters | 15% | 1-year cliff, 2–3-year vesting |
| Liquidity / launch | 5% | |

Vesting contracts are not in this repo yet (OpenZeppelin `VestingWallet` fits).

### 3.5 Governance scope (deliberately small)

Governance **can**: set the protocol fee (≤ 20%, applies to claims registered afterwards); change the treasury;
endorse or un-endorse lanes (a signal for UIs); spend the treasury it holds; transfer governance (two-step).

Governance **cannot**: change any claim, vote, challenge or payout; seize stake; alter a lane's rubric; or
mint tokens. This is the "no silent overrides" invariant applied to governance itself, and it keeps
institutions willing to build on the protocol.

## 4. Open for developers and institutions

- **Permissionless lanes**: any institution registers its rubric (document hash + parameters), its arbiter, its
  corpus curator and its panel, and earns operator fees. Rubric hashes are derived from content, so they
  can't be squatted.
- **Fund your own panelists**: `JudgeStaking.stakeFor` lets an institution stake on behalf of its reviewers;
  the stake stays slashable.
- **Open corpora**: curators publish Merkle roots; the canonicalizer and manifest format are open and
  versioned; plug-in normalizers let domains (code ASTs, chemistry graphs, CAD) add structural matching.
- **Integrations**: `NoveltyLens` previews settlements; events carry every pointer (CIDs, proofs, rulings)
  for indexers.
- **License**: Apache-2.0. It is as permissive as MIT for builders and adds an explicit patent grant with
  patent-retaliation termination. Institutions working on inventions often require that before they
  contribute. It stays compatible with the MIT-licensed OpenZeppelin code it builds on. BUSL-style delayed
  licences were rejected because they would contradict "open".

## 5. Rollout

1. **Testnet, guarded launch**: protocol fee 0–2.5%, a few partner lanes, small stakes.
2. **Mainnet with partner lanes**: grant programs and hackathons (high volume, low value per claim).
3. **Open lanes**: endorsements by governance; arbiter appeals to a staked, randomly drawn jury.
4. **Structural matching**: zkVM/TEE-attested similarity checks make more challenges mechanical.

## 6. Risks and caveats

- **Regulatory**: a token with fee-share features may be treated as a security in some jurisdictions. Keep
  the utility (stake-to-work, governance) primary and get counsel before any distribution or fee switch.
- **Token price coupling**: if NOVL's price falls, the security budget falls with it. Lanes should size
  stakes in value terms and governance should monitor them.
- **Plutocracy**: token voting concentrates power. Governance scope is intentionally narrow and prospective.
- **Arbiter capture**: a lane's arbiter is trusted. Endorse only lanes with credible arbiters until appeals exist.
