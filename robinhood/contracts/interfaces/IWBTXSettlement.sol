// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IWBTXSettlement
/// @notice External surface of `WBTXSettlement` (SETTLEMENT-CONTRACT-SPEC.md +
///         docs/specs/wbtx-robinhood-lite-settlement/ARCHITECTURE.md §2). Kept minimal/read-and-call
///         oriented so scripts/backends can depend on this instead of the concrete contract.
interface IWBTXSettlement {
    enum AgreementStatus {
        None,
        // Created is RESERVED for v2 BTX-origin funding (create-then-credit). It is
        // UNREACHABLE in v1 — no entrypoint ever writes it — but the enum value is kept so a
        // future v2 can add the BTX-origin path without shifting the ordinals of the statuses
        // below (which downstream indexers key on).
        Created,
        Funded,
        Filled,
        Cancelled,
        Refunded
    }

    /// @notice Full agreement terms as agreed offchain / hashed for EIP-712 and `agreementId`.
    ///         `wbtxAmount`/`counterAmount` are uint256 at the call boundary but MUST fit
    ///         uint128 (checked, `AmountOverflow` otherwise) before being packed into storage.
    struct AgreementTerms {
        address maker;
        address wbtxRecipient;
        address counterparty;
        address counterAsset;
        address counterAssetRecipient;
        uint256 wbtxAmount;
        uint256 counterAmount;
        uint64 expiry;
        uint64 salt;
        bytes32 metadataHash;
    }

    function createAgreement(AgreementTerms calldata terms) external returns (bytes32 agreementId);

    function fillAgreement(bytes32 agreementId, uint256 counterAmount) external payable;

    function fillWithPermit(
        AgreementTerms calldata terms,
        bytes calldata makerSignature,
        uint256 counterAmount,
        uint256 permitDeadline,
        uint8 permitV,
        bytes32 permitR,
        bytes32 permitS
    ) external payable returns (bytes32 agreementId);

    function cancelAgreement(bytes32 agreementId) external;

    function refundAgreement(bytes32 agreementId) external;
}
