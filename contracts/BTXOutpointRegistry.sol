// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AccessControlDefaultAdminRules} from "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";

/// @title BTXOutpointRegistry
/// @notice Shared replay set for Ethereum wBTX source mints and BTX payout
///         fulfillment records.
contract BTXOutpointRegistry is AccessControlDefaultAdminRules {
    bytes32 public constant CLAIMER_ROLE = keccak256("CLAIMER_ROLE");

    enum SourceState {
        None,
        Reserved,
        Consumed
    }

    mapping(bytes32 => SourceState) public state;
    mapping(bytes32 => address) public reservedBy;

    event Reserved(bytes32 indexed key, address indexed claimer);
    event Released(bytes32 indexed key, address indexed claimer);
    event Claimed(bytes32 indexed key, address indexed claimer);

    error AlreadyReserved();
    error AlreadyConsumed();
    error NotReservedByCaller();

    constructor(address admin, uint48 adminDelay) AccessControlDefaultAdminRules(adminDelay, admin) {}

    function mintKey(uint64 sourceChainId, bytes32 txid, uint32 vout, bytes32)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode("EVX_ETH_WBTX_MINT", sourceChainId, txid, vout));
    }

    function payoutKey(uint64 sourceChainId, bytes32 txid, uint32 vout) public pure returns (bytes32) {
        return keccak256(abi.encode("EVX_ETH_WBTX_PAYOUT", sourceChainId, txid, vout));
    }

    /// @notice Mint-side replay key for source objects that are not BTX
    ///         outpoints (i.e. not addressable as `(txid, vout)`).
    /// @dev This is the generic counterpart to {mintKey}. Replay protection
    ///      must stay global across proof-mode migrations and verifier
    ///      rotation, so the key is derived from the source object identity
    ///      ONLY (`sourceChainId`, `sourceObjectHash`) — never from the proof
    ///      mode or the verifier that produced the proof. A deployment must
    ///      never grant {CLAIMER_ROLE} to two bridges that share the same
    ///      supply domain, since either bridge could then reserve/consume the
    ///      other's source-object keys.
    function mintObjectKey(uint64 sourceChainId, bytes32 sourceObjectHash) public pure returns (bytes32) {
        return keccak256(abi.encode("EVX_ETH_WBTX_MINT_OBJ", sourceChainId, sourceObjectHash));
    }

    /// @notice Payout-side replay key for source objects that are not BTX
    ///         outpoints. See {mintObjectKey} for the replay-safety rationale.
    function payoutObjectKey(uint64 sourceChainId, bytes32 sourceObjectHash) public pure returns (bytes32) {
        return keccak256(abi.encode("EVX_ETH_WBTX_PAYOUT_OBJ", sourceChainId, sourceObjectHash));
    }

    function reserveMint(uint64 sourceChainId, bytes32 txid, uint32 vout, bytes32 proofMode)
        external
        onlyRole(CLAIMER_ROLE)
        returns (bytes32 key)
    {
        key = mintKey(sourceChainId, txid, vout, proofMode);
        _reserve(key);
    }

    function releaseMint(uint64 sourceChainId, bytes32 txid, uint32 vout, bytes32 proofMode)
        external
        onlyRole(CLAIMER_ROLE)
        returns (bytes32 key)
    {
        key = mintKey(sourceChainId, txid, vout, proofMode);
        _release(key);
    }

    function consumeMint(uint64 sourceChainId, bytes32 txid, uint32 vout, bytes32 proofMode)
        external
        onlyRole(CLAIMER_ROLE)
        returns (bytes32 key)
    {
        key = mintKey(sourceChainId, txid, vout, proofMode);
        _consume(key);
    }

    function claimPayout(uint64 sourceChainId, bytes32 txid, uint32 vout)
        external
        onlyRole(CLAIMER_ROLE)
        returns (bytes32 key)
    {
        key = payoutKey(sourceChainId, txid, vout);
        _consume(key);
    }

    /// @notice Generic source-object lane: reserve a mint slot for a proof
    ///         mode whose source is not a BTX outpoint. See {mintObjectKey}.
    function reserveMintObject(uint64 sourceChainId, bytes32 sourceObjectHash)
        external
        onlyRole(CLAIMER_ROLE)
        returns (bytes32 key)
    {
        key = mintObjectKey(sourceChainId, sourceObjectHash);
        _reserve(key);
    }

    /// @notice Generic source-object lane: release a previously reserved mint
    ///         slot. Only the reserving claimer may release it.
    function releaseMintObject(uint64 sourceChainId, bytes32 sourceObjectHash)
        external
        onlyRole(CLAIMER_ROLE)
        returns (bytes32 key)
    {
        key = mintObjectKey(sourceChainId, sourceObjectHash);
        _release(key);
    }

    /// @notice Generic source-object lane: consume (finalize) a mint slot,
    ///         either directly or after a prior reservation by the caller.
    function consumeMintObject(uint64 sourceChainId, bytes32 sourceObjectHash)
        external
        onlyRole(CLAIMER_ROLE)
        returns (bytes32 key)
    {
        key = mintObjectKey(sourceChainId, sourceObjectHash);
        _consume(key);
    }

    /// @notice Generic source-object lane: claim (consume) the payout record
    ///         for a proof mode whose source is not a BTX outpoint.
    function claimPayoutObject(uint64 sourceChainId, bytes32 sourceObjectHash)
        external
        onlyRole(CLAIMER_ROLE)
        returns (bytes32 key)
    {
        key = payoutObjectKey(sourceChainId, sourceObjectHash);
        _consume(key);
    }

    function _reserve(bytes32 key) private {
        SourceState s = state[key];
        if (s == SourceState.Reserved) revert AlreadyReserved();
        if (s == SourceState.Consumed) revert AlreadyConsumed();
        state[key] = SourceState.Reserved;
        reservedBy[key] = msg.sender;
        emit Reserved(key, msg.sender);
    }

    function _release(bytes32 key) private {
        if (state[key] != SourceState.Reserved || reservedBy[key] != msg.sender) revert NotReservedByCaller();
        delete reservedBy[key];
        state[key] = SourceState.None;
        emit Released(key, msg.sender);
    }

    function _consume(bytes32 key) private {
        SourceState s = state[key];
        if (s == SourceState.Consumed) revert AlreadyConsumed();
        if (s == SourceState.Reserved && reservedBy[key] != msg.sender) revert NotReservedByCaller();
        delete reservedBy[key];
        state[key] = SourceState.Consumed;
        emit Claimed(key, msg.sender);
    }
}
