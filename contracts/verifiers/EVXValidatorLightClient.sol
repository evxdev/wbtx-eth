// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AccessControlDefaultAdminRules} from "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

/// @title EVXValidatorLightClient
/// @notice Ethereum-side light client for the bonded EVX validator set. Ethereum
///         cannot cheaply verify BTX proof-of-work directly: BTX PoW difficulty
///         applies to `matmul_digest` (btx pow.cpp `CheckMatMulProofOfWork_Phase1`),
///         and that digest is only bound to real work by the Freivalds /
///         product-committed check over the C' matrix payload — O(n^2) field ops
///         plus MB-scale payloads per header, gas-infeasible on Ethereum L1 (EVX
///         verifies it natively via the 0x0106 precompile). A header-only relay
///         would let an attacker fabricate `matmul_digest <= target` for free.
///         Instead, Ethereum tracks the bonded EVX validator set (>=2/3 quorum,
///         IBC-style chained rotation) and trusts quorum-signed checkpoint roots
///         over deposit/payout inclusion.
contract EVXValidatorLightClient is EIP712, AccessControlDefaultAdminRules {
    using ECDSA for bytes32;

    bytes32 public constant CHECKPOINT_TYPEHASH =
        keccak256("EVXCheckpoint(uint64 evxChainId,uint64 setId,uint64 height,bytes32 commitmentRoot)");
    bytes32 public constant ROTATE_TYPEHASH = keccak256(
        "EVXValidatorRotation(uint64 evxChainId,uint64 oldSetId,uint64 newSetId,bytes32 newValidatorsHash,uint256 newQuorumSetSize)"
    );

    uint64 public immutable evxChainId;
    uint64 public setId;
    uint64 public minSigners;
    uint64 public latestHeight;
    uint256 public quorum;

    address[] private _validators;
    mapping(address => bool) public isValidator;

    mapping(uint64 => bytes32) private _checkpointRoots;
    mapping(uint64 => uint64) private _checkpointSubmittedAt;

    event CheckpointSubmitted(uint64 indexed height, bytes32 commitmentRoot, uint64 setId);
    event ValidatorsRotated(uint64 indexed newSetId, address[] newValidators, uint256 quorum);

    error NotOrdered();
    error StaleCheckpoint();
    error ZeroCommitmentRoot();
    error QuorumNotMet();
    error BadSetId();
    error TooFewValidators();
    error ZeroMinSigners();
    error UnknownCheckpoint();

    constructor(
        address admin,
        uint48 adminDelay,
        uint64 evxChainId_,
        uint64 initialSetId,
        address[] memory validators_,
        uint64 minSigners_
    ) EIP712("EVXValidatorLightClient", "1") AccessControlDefaultAdminRules(adminDelay, admin) {
        if (minSigners_ == 0) revert ZeroMinSigners();
        evxChainId = evxChainId_;
        setId = initialSetId;
        minSigners = minSigners_;
        _installValidatorSet(validators_);
    }

    /// @notice Permissionless: submits a quorum-signed checkpoint for `height`.
    ///         Monotonic — a checkpoint at or below `latestHeight` is rejected so
    ///         a stale/rolled-back checkpoint can never shadow a newer one.
    function submitCheckpoint(uint64 height, bytes32 commitmentRoot, bytes[] calldata sigs) external {
        if (height <= latestHeight) revert StaleCheckpoint();
        if (commitmentRoot == bytes32(0)) revert ZeroCommitmentRoot();

        bytes32 digest = checkpointDigest(height, commitmentRoot);
        _checkQuorum(digest, sigs);

        _checkpointRoots[height] = commitmentRoot;
        // Checkpoint acceptance time is intentionally wall-clock bounded (age gate).
        // forge-lint: disable-next-line(block-timestamp)
        _checkpointSubmittedAt[height] = uint64(block.timestamp);
        latestHeight = height;
        emit CheckpointSubmitted(height, commitmentRoot, setId);
    }

    /// @notice Permissionless: rotates to `newSetId`, authorized by a quorum of the
    ///         CURRENT (old) validator set — chained, IBC-style rotation.
    function rotateValidators(uint64 newSetId, address[] calldata newValidators, bytes[] calldata sigs) external {
        if (newSetId != setId + 1) revert BadSetId();

        bytes32 digest = rotationDigest(newSetId, newValidators);
        _checkQuorum(digest, sigs);

        _installValidatorSet(newValidators);
        setId = newSetId;
        emit ValidatorsRotated(newSetId, newValidators, quorum);
    }

    /// @notice Timelocked admin recovery lane for when the bonded set cannot
    ///         reach quorum (e.g. permanent liveness fault on the EVX side).
    function emergencyRotate(uint64 newSetId, address[] calldata newValidators)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        if (newSetId <= setId) revert BadSetId();
        _installValidatorSet(newValidators);
        setId = newSetId;
        emit ValidatorsRotated(newSetId, newValidators, quorum);
    }

    /// @notice EIP-712 digest a checkpoint signer must sign. Exposed (mirroring
    ///         the bridge's own `mintDigest`/`redeemFulfillmentDigest` pattern) so
    ///         off-chain signers/callers never need to duplicate domain-separator
    ///         construction.
    function checkpointDigest(uint64 height, bytes32 commitmentRoot) public view returns (bytes32) {
        return _hashTypedDataV4(keccak256(abi.encode(CHECKPOINT_TYPEHASH, evxChainId, setId, height, commitmentRoot)));
    }

    /// @notice EIP-712 digest a rotation signer must sign, over the CURRENT setId.
    function rotationDigest(uint64 newSetId, address[] calldata newValidators) public view returns (bytes32) {
        bytes32 newValidatorsHash = keccak256(abi.encodePacked(newValidators));
        return _hashTypedDataV4(
            keccak256(
                abi.encode(ROTATE_TYPEHASH, evxChainId, setId, newSetId, newValidatorsHash, newValidators.length)
            )
        );
    }

    function validators() external view returns (address[] memory) {
        return _validators;
    }

    function checkpointRoot(uint64 height) external view returns (bytes32) {
        return _checkpointRoots[height];
    }

    function checkpointAge(uint64 height) public view returns (uint64) {
        bytes32 root = _checkpointRoots[height];
        if (root == bytes32(0)) revert UnknownCheckpoint();
        // Checkpoint freshness is intentionally wall-clock bounded.
        // forge-lint: disable-next-line(block-timestamp)
        return uint64(block.timestamp) - _checkpointSubmittedAt[height];
    }

    function _checkQuorum(bytes32 digest, bytes[] calldata sigs) private view {
        address last = address(0);
        uint256 valid;
        for (uint256 i = 0; i < sigs.length; i++) {
            address signer = digest.recover(sigs[i]);
            if (signer <= last) revert NotOrdered();
            last = signer;
            if (isValidator[signer]) valid++;
        }
        if (valid < quorum) revert QuorumNotMet();
    }

    function _installValidatorSet(address[] memory newValidators) private {
        if (newValidators.length < minSigners) revert TooFewValidators();
        address last = address(0);
        for (uint256 i = 0; i < newValidators.length; i++) {
            address v = newValidators[i];
            if (v <= last) revert NotOrdered();
            last = v;
        }

        for (uint256 i = 0; i < _validators.length; i++) {
            isValidator[_validators[i]] = false;
        }
        delete _validators;
        for (uint256 i = 0; i < newValidators.length; i++) {
            _validators.push(newValidators[i]);
            isValidator[newValidators[i]] = true;
        }
        quorum = (2 * newValidators.length) / 3 + 1;
    }
}
