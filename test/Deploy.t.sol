// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

import {TestBase} from "./utils/TestBase.sol";
import {Deploy} from "../script/Deploy.s.sol";

/// @notice The deploy script wires every contract to every other and hands control to token governance.
contract DeployTest is TestBase {
    function test_deployScript_wiresTheProtocolToGovernance() public {
        vm.roll(10);
        Deploy.Deployment memory d = new Deploy().run();
        address governor = address(d.governor);

        assertEq(d.token.totalSupply(), 1_000_000_000e18, "fixed supply");
        assertEq(d.token.balanceOf(address(this)), d.token.totalSupply(), "default holder is the caller");
        assertEq(address(d.governor.token()), address(d.token), "governor counts NOVL votes");
        assertEq(d.governor.votingDelay(), 7_200, "voting delay");
        assertEq(d.governor.votingPeriod(), 50_400, "voting period");
        assertEq(d.governor.proposalThreshold(), 1_000_000e18, "0.1% to propose");
        assertEq(d.governor.quorumNumerator(), 4, "4% quorum");
        assertEq(keccak256(bytes(d.governor.CLOCK_MODE())), keccak256("mode=blocknumber&from=default"), "block clock");

        assertEq(address(d.staking.token()), address(d.token), "judges stake NOVL");
        assertEq(d.staking.registry(), address(d.registry), "staking bound to the registry");
        assertEq(address(d.registry.staking()), address(d.staking), "registry locks stake in staking");
        assertEq(d.registry.governance(), governor, "governor governs the registry");
        assertEq(d.registry.treasury(), governor, "protocol fees accrue to the governor");
        assertEq(d.registry.protocolFeeBps(), 250, "launch protocol fee");
        assertTrue(address(d.lens).code.length > 0, "lens deployed");
    }
}
