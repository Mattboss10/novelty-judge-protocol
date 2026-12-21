// SPDX-License-Identifier: Apache-2.0
pragma solidity 0.8.30;

/// @title CorpusMerkle
/// @notice On-chain verifier for `novelty-manifest/v1` corpus commitments built by
///         offchain/snapshot/canonicalize.py. SHA-256 throughout, so the off-chain builder needs only the
///         Python standard library and file digests double as CIDv1 (raw, sha2-256) multihash digests.
///
///   leaf = sha256(0x00 || kind:uint8 || pathHash:bytes32 || digest:bytes32)
///   node = sha256(0x01 || min(a, b) || max(a, b))   sorted pairs, so proofs carry no position bits
///   An odd node at the end of a level moves up unchanged. The empty tree's root is sha256("").
///
/// Leaves and nodes use different one-byte prefixes, so an internal node cannot be passed off as a
/// leaf (a second-preimage attack).
library CorpusMerkle {
    function leafHash(uint8 kind, bytes32 pathHash, bytes32 digest) internal pure returns (bytes32) {
        return sha256(abi.encodePacked(bytes1(0x00), kind, pathHash, digest));
    }

    function nodeHash(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? sha256(abi.encodePacked(bytes1(0x01), a, b)) : sha256(abi.encodePacked(bytes1(0x01), b, a));
    }

    function processProof(bytes32 leaf, bytes32[] memory proof) internal pure returns (bytes32 computed) {
        computed = leaf;
        for (uint256 i = 0; i < proof.length; ++i) {
            computed = nodeHash(computed, proof[i]);
        }
    }

    function verify(bytes32 root, bytes32 leaf, bytes32[] memory proof) internal pure returns (bool) {
        return processProof(leaf, proof) == root;
    }
}
