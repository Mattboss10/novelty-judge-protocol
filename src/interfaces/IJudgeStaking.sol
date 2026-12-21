// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

/// @notice The slice of the token staking vault that the registry relies on.
interface IJudgeStaking {
    /// @dev Moves `amount` of `judge`'s free stake into the locked (at-risk) bucket. Reverts if insufficient.
    function lock(address judge, uint256 amount) external;

    /// @dev Returns `amount` of `judge`'s locked stake to their free balance.
    function unlock(address judge, uint256 amount) external;

    /// @dev Removes `amount` of `judge`'s locked stake and transfers it to `to`.
    function slash(address judge, uint256 amount, address to) external;

    function freeStake(address judge) external view returns (uint256);

    function lockedStake(address judge) external view returns (uint256);
}
