// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IJudgeStaking} from "../interfaces/IJudgeStaking.sol";

/// @title JudgeStaking
/// @notice Token vault for judges. Free stake can be withdrawn at any time. Locked stake is at risk on an open
///         claim and moves only when the registry unlocks or slashes it, so no unbonding delay is needed:
///         everything that can be slashed is already locked.
///
///         Token conservation: token.balanceOf(this) == totalFree + totalLocked (+ tokens sent directly)
contract JudgeStaking is IJudgeStaking {
    using SafeERC20 for IERC20;

    error NotRegistry();
    error NotDeployer();
    error AlreadyBound();
    error ZeroAddress();
    error ZeroAmount();
    error InsufficientFreeStake(uint256 available, uint256 needed);
    error InsufficientLockedStake(uint256 available, uint256 needed);

    event RegistryBound(address indexed registry);
    event Staked(address indexed judge, address indexed payer, uint256 amount);
    event Unstaked(address indexed judge, address indexed to, uint256 amount);
    event StakeLocked(address indexed judge, uint256 amount);
    event StakeUnlocked(address indexed judge, uint256 amount);
    event StakeSlashed(address indexed judge, address indexed to, uint256 amount);

    IERC20 public immutable token;
    address public immutable deployer;
    address public registry;

    mapping(address judge => uint256) public freeStake;
    mapping(address judge => uint256) public lockedStake;
    uint256 public totalFree;
    uint256 public totalLocked;
    uint256 public totalSlashed;

    constructor(IERC20 token_) {
        if (address(token_) == address(0)) revert ZeroAddress();
        token = token_;
        deployer = msg.sender;
    }

    /// @notice One-shot wiring (the registry's address is only known after it is deployed).
    function bindRegistry(address registry_) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (registry != address(0)) revert AlreadyBound();
        if (registry_ == address(0)) revert ZeroAddress();
        registry = registry_;
        emit RegistryBound(registry_);
    }

    modifier onlyRegistry() {
        if (msg.sender != registry) revert NotRegistry();
        _;
    }

    function stake(uint256 amount) external {
        stakeFor(msg.sender, amount);
    }

    /// @notice Lets an institution fund the stake of a judge on its panel. The stake belongs to `judge`.
    function stakeFor(address judge, uint256 amount) public {
        if (judge == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        freeStake[judge] += amount;
        totalFree += amount;
        token.safeTransferFrom(msg.sender, address(this), amount);
        emit Staked(judge, msg.sender, amount);
    }

    function unstake(uint256 amount, address to) external {
        if (to == address(0)) revert ZeroAddress();
        uint256 available = freeStake[msg.sender];
        if (available < amount) revert InsufficientFreeStake(available, amount);
        freeStake[msg.sender] = available - amount;
        totalFree -= amount;
        token.safeTransfer(to, amount);
        emit Unstaked(msg.sender, to, amount);
    }

    function lock(address judge, uint256 amount) external onlyRegistry {
        uint256 available = freeStake[judge];
        if (available < amount) revert InsufficientFreeStake(available, amount);
        freeStake[judge] = available - amount;
        lockedStake[judge] += amount;
        totalFree -= amount;
        totalLocked += amount;
        emit StakeLocked(judge, amount);
    }

    function unlock(address judge, uint256 amount) external onlyRegistry {
        uint256 locked = lockedStake[judge];
        if (locked < amount) revert InsufficientLockedStake(locked, amount);
        lockedStake[judge] = locked - amount;
        freeStake[judge] += amount;
        totalLocked -= amount;
        totalFree += amount;
        emit StakeUnlocked(judge, amount);
    }

    function slash(address judge, uint256 amount, address to) external onlyRegistry {
        if (amount == 0) return;
        if (to == address(0)) revert ZeroAddress();
        uint256 locked = lockedStake[judge];
        if (locked < amount) revert InsufficientLockedStake(locked, amount);
        lockedStake[judge] = locked - amount;
        totalLocked -= amount;
        totalSlashed += amount;
        token.safeTransfer(to, amount);
        emit StakeSlashed(judge, to, amount);
    }
}
