// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

import {CorpusMerkle} from "../../src/libraries/CorpusMerkle.sol";

/// @dev Test-only Solidity port of the tree builder in offchain/snapshot/canonicalize.py
///      (sorted-pair nodes, odd node promoted). The golden-vector test checks it against the Python output.
library MerkleBuilder {
    function root(bytes32[] memory leaves) internal pure returns (bytes32) {
        if (leaves.length == 0) return sha256("");
        bytes32[] memory level = leaves;
        while (level.length > 1) {
            level = _next(level);
        }
        return level[0];
    }

    function proof(bytes32[] memory leaves, uint256 index) internal pure returns (bytes32[] memory p) {
        bytes32[] memory tmp = new bytes32[](256);
        uint256 len;
        bytes32[] memory level = leaves;
        while (level.length > 1) {
            uint256 sibling = index ^ 1;
            if (sibling < level.length) tmp[len++] = level[sibling];
            level = _next(level);
            index /= 2;
        }
        p = new bytes32[](len);
        for (uint256 i = 0; i < len; ++i) {
            p[i] = tmp[i];
        }
    }

    function _next(bytes32[] memory level) private pure returns (bytes32[] memory next) {
        uint256 n = level.length;
        next = new bytes32[]((n + 1) / 2);
        for (uint256 i = 0; i + 1 < n; i += 2) {
            next[i / 2] = CorpusMerkle.nodeHash(level[i], level[i + 1]);
        }
        if (n % 2 == 1) next[n / 2] = level[n - 1];
    }
}
