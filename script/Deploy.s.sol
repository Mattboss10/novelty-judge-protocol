// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {NoveltyRegistry} from "../src/NoveltyRegistry.sol";
import {NoveltyToken} from "../src/token/NoveltyToken.sol";
import {JudgeStaking} from "../src/token/JudgeStaking.sol";
import {NoveltyGovernor} from "../src/governance/NoveltyGovernor.sol";
import {NoveltyLens} from "../src/periphery/NoveltyLens.sol";

/// @dev The cheatcodes this script uses (the repo vendors no forge-std; signatures match forge-std's Vm).
interface VmScript {
    function startBroadcast() external;
    function stopBroadcast() external;
    function envOr(string calldata name, uint256 defaultValue) external view returns (uint256);
    function envOr(string calldata name, address defaultValue) external view returns (address);
}

/// @title Deploy
/// @notice Deploys the whole protocol and wires it to token governance:
///         token -> governor -> staking -> registry (governance and treasury = governor) -> bindRegistry -> lens.
///
///   forge script script/Deploy.s.sol                                              # dry run, in memory
///   forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast --account deployer
///
/// Every parameter has a default and an environment override. Block-based values assume ~12 s blocks.
///   NOVL_SUPPLY                fixed token supply, minted once            1,000,000,000e18
///   NOVL_HOLDER                receives the whole supply                  the broadcaster
///   GOV_VOTING_DELAY_BLOCKS    blocks before voting opens                 7,200   (~1 day)
///   GOV_VOTING_PERIOD_BLOCKS   blocks voting stays open                   50,400  (~1 week)
///   GOV_PROPOSAL_THRESHOLD     votes needed to propose                    0.1% of supply
///   GOV_QUORUM_PERCENT         quorum, percent of past total supply       4
///   PROTOCOL_FEE_BPS           protocol fee on judge fees (cap 2000)      250
contract Deploy {
    /// @dev Marks this contract as a script for forge.
    bool public constant IS_SCRIPT = true;

    VmScript internal constant vm = VmScript(address(uint160(uint256(keccak256("hevm cheat code")))));

    struct Deployment {
        NoveltyToken token;
        NoveltyGovernor governor;
        JudgeStaking staking;
        NoveltyRegistry registry;
        NoveltyLens lens;
    }

    function run() external returns (Deployment memory d) {
        uint256 supply = vm.envOr("NOVL_SUPPLY", uint256(1_000_000_000e18));
        address holder = vm.envOr("NOVL_HOLDER", msg.sender);
        uint48 votingDelay = SafeCast.toUint48(vm.envOr("GOV_VOTING_DELAY_BLOCKS", uint256(7_200)));
        uint32 votingPeriod = SafeCast.toUint32(vm.envOr("GOV_VOTING_PERIOD_BLOCKS", uint256(50_400)));
        uint256 proposalThreshold = vm.envOr("GOV_PROPOSAL_THRESHOLD", supply / 1_000);
        uint256 quorumPercent = vm.envOr("GOV_QUORUM_PERCENT", uint256(4));
        uint16 protocolFeeBps = SafeCast.toUint16(vm.envOr("PROTOCOL_FEE_BPS", uint256(250)));

        vm.startBroadcast();
        d.token = new NoveltyToken("Novelty Protocol Token", "NOVL", holder, supply);
        d.governor = new NoveltyGovernor(d.token, votingDelay, votingPeriod, proposalThreshold, quorumPercent);
        d.staking = new JudgeStaking(d.token);
        // Token holders govern the registry through the governor, which also receives the protocol fee.
        d.registry = new NoveltyRegistry(address(d.governor), address(d.governor), d.staking, protocolFeeBps);
        d.staking.bindRegistry(address(d.registry));
        d.lens = new NoveltyLens();
        vm.stopBroadcast();
    }
}
