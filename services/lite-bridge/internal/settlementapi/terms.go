// Package settlementapi implements the v1 (non-BTX-origin) part of B12:
// an unsigned-terms builder + allowlist check + EIP-712 typed-data payload
// for WBTXSettlement's upfront-funded and EIP-2612-permit modes, plus an
// agreement status endpoint. It deliberately builds NOTHING for BTX-origin
// funding (deposit-instruction settlement-TARGET / creditBtxOriginFunding)
// -- that is v2, deferred (WBTXSettlement.sol has no BTX-origin entrypoint
// at all in the merged v1 contract).
package settlementapi

import (
	"encoding/hex"
	"fmt"
	"math/big"
	"strings"

	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
)

// AgreementTerms mirrors IWBTXSettlement.AgreementTerms exactly (field
// order matters -- both agreementId and the EIP-712 struct hash are
// order-sensitive abi.encode calls over these exact fields).
type AgreementTerms struct {
	Maker                 string
	WbtxRecipient         string
	Counterparty          string // "" or the zero address = unrestricted filler
	CounterAsset          string // "" or the zero address = ETH
	CounterAssetRecipient string
	WbtxAmount            *big.Int
	CounterAmount         *big.Int
	Expiry                uint64
	Salt                  uint64
	MetadataHash          string // "0x"-prefixed 32-byte hex, or "" (zero hash)
}

// AGREEMENT_TYPEHASH, byte-identical to WBTXSettlement.sol's constant.
var AgreementTypeHash = leaf.Keccak256([]byte(
	"AgreementTerms(address maker,address wbtxRecipient,address counterparty,address counterAsset,address counterAssetRecipient,uint256 wbtxAmount,uint256 counterAmount,uint64 expiry,uint64 salt,bytes32 metadataHash)",
))

func parseAddr(s string) ([20]byte, error) {
	var out [20]byte
	if s == "" {
		return out, nil // zero address
	}
	b, err := hex.DecodeString(strings.TrimPrefix(strings.TrimPrefix(s, "0x"), "0X"))
	if err != nil || len(b) != 20 {
		return out, fmt.Errorf("settlementapi: invalid address %q", s)
	}
	copy(out[:], b)
	return out, nil
}

func parseBytes32(s string) ([32]byte, error) {
	var out [32]byte
	if s == "" {
		return out, nil
	}
	b, err := hex.DecodeString(strings.TrimPrefix(strings.TrimPrefix(s, "0x"), "0X"))
	if err != nil || len(b) != 32 {
		return out, fmt.Errorf("settlementapi: invalid bytes32 %q", s)
	}
	copy(out[:], b)
	return out, nil
}

func uint256Bytes(v *big.Int) []byte {
	if v == nil {
		return nil
	}
	return v.Bytes()
}

// termsHash reproduces WBTXSettlement._hashTerms(terms) exactly:
// keccak256(abi.encode(AGREEMENT_TYPEHASH, maker, wbtxRecipient,
// counterparty, counterAsset, counterAssetRecipient, wbtxAmount,
// counterAmount, expiry, salt, metadataHash)).
func termsHash(t AgreementTerms) ([32]byte, error) {
	maker, err := parseAddr(t.Maker)
	if err != nil {
		return [32]byte{}, err
	}
	wbtxRecipient, err := parseAddr(t.WbtxRecipient)
	if err != nil {
		return [32]byte{}, err
	}
	counterparty, err := parseAddr(t.Counterparty)
	if err != nil {
		return [32]byte{}, err
	}
	counterAsset, err := parseAddr(t.CounterAsset)
	if err != nil {
		return [32]byte{}, err
	}
	counterAssetRecipient, err := parseAddr(t.CounterAssetRecipient)
	if err != nil {
		return [32]byte{}, err
	}
	metadataHash, err := parseBytes32(t.MetadataHash)
	if err != nil {
		return [32]byte{}, err
	}
	enc := leaf.EncodeTuple([]leaf.Arg{
		leaf.StaticBytes32(AgreementTypeHash),
		leaf.StaticAddress(maker),
		leaf.StaticAddress(wbtxRecipient),
		leaf.StaticAddress(counterparty),
		leaf.StaticAddress(counterAsset),
		leaf.StaticAddress(counterAssetRecipient),
		leaf.StaticUint256(uint256Bytes(t.WbtxAmount)),
		leaf.StaticUint256(uint256Bytes(t.CounterAmount)),
		leaf.StaticUint64(t.Expiry),
		leaf.StaticUint64(t.Salt),
		leaf.StaticBytes32(metadataHash),
	})
	return leaf.Keccak256(enc), nil
}

// ComputeAgreementID reproduces WBTXSettlement._computeId(terms) exactly:
// keccak256(abi.encode(block.chainid, address(this), maker, wbtxRecipient,
// counterparty, counterAsset, counterAssetRecipient, wbtxAmount,
// counterAmount, expiry, salt, metadataHash)).
func ComputeAgreementID(chainID uint64, settlementContract string, t AgreementTerms) ([32]byte, error) {
	contract, err := parseAddr(settlementContract)
	if err != nil {
		return [32]byte{}, err
	}
	maker, err := parseAddr(t.Maker)
	if err != nil {
		return [32]byte{}, err
	}
	wbtxRecipient, err := parseAddr(t.WbtxRecipient)
	if err != nil {
		return [32]byte{}, err
	}
	counterparty, err := parseAddr(t.Counterparty)
	if err != nil {
		return [32]byte{}, err
	}
	counterAsset, err := parseAddr(t.CounterAsset)
	if err != nil {
		return [32]byte{}, err
	}
	counterAssetRecipient, err := parseAddr(t.CounterAssetRecipient)
	if err != nil {
		return [32]byte{}, err
	}
	metadataHash, err := parseBytes32(t.MetadataHash)
	if err != nil {
		return [32]byte{}, err
	}
	enc := leaf.EncodeTuple([]leaf.Arg{
		leaf.StaticUint64(chainID), // block.chainid (uint256 on-chain; every real chain id fits uint64)
		leaf.StaticAddress(contract),
		leaf.StaticAddress(maker),
		leaf.StaticAddress(wbtxRecipient),
		leaf.StaticAddress(counterparty),
		leaf.StaticAddress(counterAsset),
		leaf.StaticAddress(counterAssetRecipient),
		leaf.StaticUint256(uint256Bytes(t.WbtxAmount)),
		leaf.StaticUint256(uint256Bytes(t.CounterAmount)),
		leaf.StaticUint64(t.Expiry),
		leaf.StaticUint64(t.Salt),
		leaf.StaticBytes32(metadataHash),
	})
	return leaf.Keccak256(enc), nil
}

var eip712DomainTypeHash = leaf.Keccak256([]byte("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"))
var settlementNameHash = leaf.Keccak256([]byte("WBTXSettlement"))
var settlementVersionHash = leaf.Keccak256([]byte("1"))

// DomainSeparator reproduces WBTXSettlement's EIP-712 domain separator
// (EIP712("WBTXSettlement", "1")).
func DomainSeparator(chainID uint64, settlementContract string) ([32]byte, error) {
	contract, err := parseAddr(settlementContract)
	if err != nil {
		return [32]byte{}, err
	}
	enc := leaf.EncodeTuple([]leaf.Arg{
		leaf.StaticBytes32(eip712DomainTypeHash),
		leaf.StaticBytes32(settlementNameHash),
		leaf.StaticBytes32(settlementVersionHash),
		leaf.StaticUint64(chainID),
		leaf.StaticAddress(contract),
	})
	return leaf.Keccak256(enc), nil
}

// AgreementDigest reproduces WBTXSettlement.agreementDigest(terms) --
// the EIP-712 digest the MAKER signs off-chain for fillWithPermit
// (`_hashTypedDataV4(_hashTerms(terms))` = keccak256("\x19\x01" ||
// domainSeparator || termsHash)).
func AgreementDigest(chainID uint64, settlementContract string, t AgreementTerms) ([32]byte, error) {
	ds, err := DomainSeparator(chainID, settlementContract)
	if err != nil {
		return [32]byte{}, err
	}
	th, err := termsHash(t)
	if err != nil {
		return [32]byte{}, err
	}
	return leaf.Keccak256([]byte{0x19, 0x01}, ds[:], th[:]), nil
}
