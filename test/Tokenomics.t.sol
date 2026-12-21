// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

import {ProtocolFixture} from "./utils/ProtocolFixture.sol";
import {JudgeStaking} from "../src/token/JudgeStaking.sol";
import {NoveltyGovernor} from "../src/governance/NoveltyGovernor.sol";
import {NoveltyRegistry} from "../src/NoveltyRegistry.sol";
import {ChallengeEscrow} from "../src/ChallengeEscrow.sol";
import {NoveltyToken} from "../src/token/NoveltyToken.sol";
import {ClaimStatus, RubricParams} from "../src/NoveltyTypes.sol";

contract TreasuryTopUp {
    constructor(address payable target) payable {
        selfdestruct(target);
    }
}

contract TokenomicsTest is ProtocolFixture {
    // ================================================================== token

    function test_token_fixedSupplyAndBlockClock() public view {
        assertEq(token.totalSupply(), SUPPLY, "fixed supply minted once");
        assertEq(uint256(token.clock()), block.number, "votes use block numbers, not timestamps");
        assertEq(keccak256(bytes(token.CLOCK_MODE())), keccak256("mode=blocknumber&from=default"), "clock mode");
    }

    function test_token_votesRequireDelegation() public {
        address holder = makeAddr("holder");
        assertTrue(token.transfer(holder, 1_000e18), "transfer");
        assertEq(token.getVotes(holder), 0, "no votes until delegated");
        vm.prank(holder);
        token.delegate(holder);
        assertEq(token.getVotes(holder), 1_000e18, "self-delegated");
    }

    // ================================================================== staking vault

    function test_staking_stakeForAndUnstake() public {
        address institution = makeAddr("institution");
        address judge = makeAddr("employeeJudge");
        assertTrue(token.transfer(institution, 500e18), "transfer");
        vm.startPrank(institution);
        token.approve(address(staking), 500e18);
        staking.stakeFor(judge, 500e18); // an institution funds its panelist
        vm.stopPrank();
        assertEq(staking.freeStake(judge), 500e18, "credited to the judge");

        vm.prank(judge);
        staking.unstake(200e18, judge);
        assertEq(token.balanceOf(judge), 200e18, "withdrawn");
        vm.prank(judge);
        vm.expectRevert(abi.encodeWithSelector(JudgeStaking.InsufficientFreeStake.selector, 300e18, 301e18));
        staking.unstake(301e18, judge);
    }

    function test_staking_lockedStakeCannotBeWithdrawn() public {
        uint256 id = _register(submitter, NOVEL);
        _commit(id, judges[0], 9_000);
        uint256 free = staking.freeStake(judges[0]);
        vm.prank(judges[0]);
        vm.expectRevert(abi.encodeWithSelector(JudgeStaking.InsufficientFreeStake.selector, free, free + 1));
        staking.unstake(free + 1, judges[0]); // the at-risk part is locked until settlement
    }

    function test_staking_onlyRegistryMovesLockedStake() public {
        vm.startPrank(outsider);
        vm.expectRevert(JudgeStaking.NotRegistry.selector);
        staking.lock(judges[0], 1);
        vm.expectRevert(JudgeStaking.NotRegistry.selector);
        staking.unlock(judges[0], 1);
        vm.expectRevert(JudgeStaking.NotRegistry.selector);
        staking.slash(judges[0], 1, outsider);
        vm.stopPrank();
    }

    function test_staking_bindRegistryOnce() public {
        JudgeStaking fresh = new JudgeStaking(token);
        vm.prank(outsider);
        vm.expectRevert(JudgeStaking.NotDeployer.selector);
        fresh.bindRegistry(outsider);
        fresh.bindRegistry(address(registry));
        vm.expectRevert(JudgeStaking.AlreadyBound.selector);
        fresh.bindRegistry(outsider);
    }

    // ================================================================== institutional lane

    /// An institution runs its own lane: its own rubric, panel and arbiter, and it earns the operator fee.
    /// The DAO only takes the capped protocol fee.
    function test_institutionalLane_endToEnd() public {
        address university = makeAddr("universityTTO");
        address expert = makeAddr("expertJudge");
        RubricParams memory p = defaultParams();
        p.operator = university;
        p.arbiter = university;
        p.minReveals = 1;
        p.maxJudges = 1;
        p.operatorFeeBps = 3_000;
        vm.prank(university);
        bytes32 lane = registry.registerRubric(keccak256("university biotech rubric v2"), p);
        vm.prank(university);
        registry.setPanelist(expert, true);
        assertTrue(token.transfer(university, JUDGE_STAKE), "transfer");
        vm.startPrank(university);
        token.approve(address(staking), JUDGE_STAKE);
        staking.stakeFor(expert, JUDGE_STAKE);
        vm.stopPrank();

        uint256 id = _registerUnder(submitter, keccak256("assay method"), lane);
        bytes32 salt = keccak256("expert salt");
        bytes32 commitment = registry.voteCommitment(id, expert, 8_000, salt, bytes32(0));
        vm.prank(expert);
        registry.commitVote(id, commitment);
        _toReveal(id);
        vm.prank(expert);
        registry.revealVote(id, 8_000, salt, bytes32(0));
        _toEnd(id);
        registry.finalize(id);

        assertEq(uint256(_claim(id).status), uint256(ClaimStatus.Accepted), "accepted in the institution's lane");
        assertEq(registry.owed(university), 0.09 ether, "operator fee: 30% of 0.3");
        assertEq(registry.owed(treasury), 0.015 ether, "protocol fee: 5% of 0.3");
        assertEq(registry.owed(expert), 0.195 ether, "judge pot");
        assertTrue(!registry.rubricEndorsed(lane), "the DAO never had to approve the lane");
        _assertConserved();
    }

    // ================================================================== governance end-to-end

    /// Token holders raise the protocol fee and pay treasury ETH out to a grants program, all via the Governor,
    /// which is both `governance` and `treasury` of a fresh DAO-run deployment.
    function test_governor_endToEnd() public {
        NoveltyGovernor governor = new NoveltyGovernor(token, 1, 50, 1_000_000e18, 4);
        JudgeStaking daoStaking = new JudgeStaking(token);
        NoveltyRegistry dao = new NoveltyRegistry(address(governor), address(governor), daoStaking, 500);
        daoStaking.bindRegistry(address(dao));
        new TreasuryTopUp{value: 2 ether}(payable(address(dao)));
        dao.sweepSurplus(); // books 2 ETH as treasury income owed to the governor

        token.delegate(address(this)); // the test contract holds the undistributed supply
        vm.roll(block.number + 1);

        address grants = makeAddr("grantsMultisig");
        address[] memory targets = new address[](2);
        uint256[] memory values = new uint256[](2);
        bytes[] memory calldatas = new bytes[](2);
        targets[0] = address(dao);
        calldatas[0] = abi.encodeCall(NoveltyRegistry.setProtocolFeeBps, (1_000));
        targets[1] = address(dao);
        calldatas[1] = abi.encodeCall(ChallengeEscrow.withdraw, (payable(grants)));
        string memory description = "NIP-1: protocol fee to 10%, fund grants";

        uint256 proposalId = governor.propose(targets, values, calldatas, description);
        vm.roll(block.number + governor.votingDelay() + 1);
        governor.castVote(proposalId, 1); // For
        vm.roll(block.number + governor.votingPeriod() + 1);
        governor.execute(targets, values, calldatas, keccak256(bytes(description)));

        assertEq(uint256(dao.protocolFeeBps()), 1_000, "fee changed by token vote");
        assertEq(grants.balance, 2 ether, "treasury paid out by token vote");
        vm.prank(outsider);
        vm.expectRevert(NoveltyRegistry.NotGovernance.selector);
        dao.setProtocolFeeBps(0);
    }

    function test_governor_cannotRuleOnChallengesItDoesNotArbitrate() public {
        // Even a fully-empowered governance address has no path to flip a claim: it is not the lane's arbiter
        // and there is no admin override function. See ChallengeEscrowTest for the arbiter-only checks.
        uint256 id = _register(submitter, NOVEL);
        _judgeAll(id, _scores3(9_000, 9_000, 9_000));
        _toEnd(id);
        vm.prank(gov);
        registry.finalize(id); // permissionless: anyone may finalize, the outcome is fixed by the rules
        assertEq(uint256(_claim(id).status), uint256(ClaimStatus.Accepted), "outcome independent of caller");
    }
}
