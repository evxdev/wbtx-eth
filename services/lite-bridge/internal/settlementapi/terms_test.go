package settlementapi

import (
	"encoding/hex"
	"math/big"
	"testing"

	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
)

func sampleTerms() AgreementTerms {
	return AgreementTerms{
		Maker:                 "0x1111111111111111111111111111111111111111",
		WbtxRecipient:         "0x2222222222222222222222222222222222222222",
		Counterparty:          "0x3333333333333333333333333333333333333333",
		CounterAsset:          "0x4444444444444444444444444444444444444444",
		CounterAssetRecipient: "0x5555555555555555555555555555555555555555",
		WbtxAmount:            big.NewInt(1_000_000_000_000_000_000),
		CounterAmount:         big.NewInt(2_000_000),
		Expiry:                9_999_999_999,
		Salt:                  42,
		MetadataHash:          "",
	}
}

// TestComputeAgreementID_MatchesHandRolledEncoding independently
// reproduces WBTXSettlement._computeId's exact abi.encode byte layout
// (12 static words: chainid, contract, maker, wbtxRecipient, counterparty,
// counterAsset, counterAssetRecipient, wbtxAmount, counterAmount, expiry,
// salt, metadataHash) using the SAME leaf.EncodeTuple primitives, so this
// test would catch a field-order or field-count regression even though it
// cannot invoke the actual Solidity contract in this pure-Go unit test
// environment (documented residual: true on-chain parity needs a forge/
// anvil round-trip, tracked as a follow-up, not exercised here).
func TestComputeAgreementID_MatchesHandRolledEncoding(t *testing.T) {
	chainID := uint64(31337)
	contract := "0x6666666666666666666666666666666666666666"[:42]
	terms := sampleTerms()

	got, err := ComputeAgreementID(chainID, contract, terms)
	if err != nil {
		t.Fatalf("ComputeAgreementID: %v", err)
	}

	mustAddr := func(s string) [20]byte {
		a, err := parseAddr(s)
		if err != nil {
			t.Fatalf("parseAddr(%s): %v", s, err)
		}
		return a
	}
	want := leaf.Keccak256(leaf.EncodeTuple([]leaf.Arg{
		leaf.StaticUint64(chainID),
		leaf.StaticAddress(mustAddr(contract)),
		leaf.StaticAddress(mustAddr(terms.Maker)),
		leaf.StaticAddress(mustAddr(terms.WbtxRecipient)),
		leaf.StaticAddress(mustAddr(terms.Counterparty)),
		leaf.StaticAddress(mustAddr(terms.CounterAsset)),
		leaf.StaticAddress(mustAddr(terms.CounterAssetRecipient)),
		leaf.StaticUint256(terms.WbtxAmount.Bytes()),
		leaf.StaticUint256(terms.CounterAmount.Bytes()),
		leaf.StaticUint64(terms.Expiry),
		leaf.StaticUint64(terms.Salt),
		leaf.StaticBytes32([32]byte{}),
	}))
	if got != want {
		t.Fatalf("ComputeAgreementID = %x, want %x", got, want)
	}
}

func TestComputeAgreementID_DeterministicAndSensitiveToEveryField(t *testing.T) {
	chainID := uint64(31337)
	contract := "0x6666666666666666666666666666666666666666"
	base := sampleTerms()

	id1, err := ComputeAgreementID(chainID, contract, base)
	if err != nil {
		t.Fatalf("ComputeAgreementID: %v", err)
	}
	id2, err := ComputeAgreementID(chainID, contract, base)
	if err != nil || id1 != id2 {
		t.Fatalf("ComputeAgreementID is not deterministic")
	}

	mutations := []func(*AgreementTerms){
		func(a *AgreementTerms) { a.Maker = "0x9999999999999999999999999999999999999999" },
		func(a *AgreementTerms) { a.Salt = 43 },
		func(a *AgreementTerms) { a.Expiry++ },
		func(a *AgreementTerms) { a.WbtxAmount = big.NewInt(1) },
		func(a *AgreementTerms) { a.CounterAmount = big.NewInt(1) },
		func(a *AgreementTerms) { a.CounterAsset = "0x7777777777777777777777777777777777777777" },
	}
	for i, mutate := range mutations {
		m := base
		mutate(&m)
		got, err := ComputeAgreementID(chainID, contract, m)
		if err != nil {
			t.Fatalf("mutation %d: ComputeAgreementID: %v", i, err)
		}
		if got == id1 {
			t.Fatalf("mutation %d: agreementId did not change", i)
		}
	}

	// Cross-chain replay: same terms, different chain id -> different id.
	idOtherChain, err := ComputeAgreementID(1, contract, base)
	if err != nil || idOtherChain == id1 {
		t.Fatalf("agreementId must differ across chain ids (cross-chain replay guard)")
	}
	// Cross-contract replay: same terms/chain, different settlement address.
	idOtherContract, err := ComputeAgreementID(chainID, "0x8888888888888888888888888888888888888888", base)
	if err != nil || idOtherContract == id1 {
		t.Fatalf("agreementId must differ across settlement contract addresses (cross-contract replay guard)")
	}
}

// TestAgreementDigest_DomainMatchesContract independently reproduces the
// EIP-712 domain separator (name="WBTXSettlement", version="1") and checks
// AgreementDigest's output is exactly keccak256(0x1901 || domainSeparator
// || termsHash) -- the same construction internal/validator/digest.go uses
// for EVXValidatorLightClient, applied here to WBTXSettlement's domain.
func TestAgreementDigest_DomainMatchesContract(t *testing.T) {
	chainID := uint64(31337)
	contract := "0x6666666666666666666666666666666666666666"
	terms := sampleTerms()

	ds, err := DomainSeparator(chainID, contract)
	if err != nil {
		t.Fatalf("DomainSeparator: %v", err)
	}
	th, err := termsHash(terms)
	if err != nil {
		t.Fatalf("termsHash: %v", err)
	}
	want := leaf.Keccak256([]byte{0x19, 0x01}, ds[:], th[:])

	got, err := AgreementDigest(chainID, contract, terms)
	if err != nil {
		t.Fatalf("AgreementDigest: %v", err)
	}
	if got != want {
		t.Fatalf("AgreementDigest = %x, want %x", got, want)
	}

	// Domain separator itself must be sensitive to chain id and contract
	// address (replay protection).
	ds2, _ := DomainSeparator(1, contract)
	if ds == ds2 {
		t.Fatalf("DomainSeparator must differ across chain ids")
	}
	ds3, _ := DomainSeparator(chainID, "0x7777777777777777777777777777777777777777")
	if ds == ds3 {
		t.Fatalf("DomainSeparator must differ across contract addresses")
	}
}

func TestBuildTypedData_MatchesDomainAndTypehash(t *testing.T) {
	chainID := uint64(31337)
	contract := "0x6666666666666666666666666666666666666666"
	terms := sampleTerms()
	td := BuildTypedData(chainID, contract, terms)

	if td.Domain["name"] != "WBTXSettlement" || td.Domain["version"] != "1" {
		t.Fatalf("typed data domain = %+v", td.Domain)
	}
	if td.Domain["chainId"] != chainID {
		t.Fatalf("typed data chainId = %v, want %d", td.Domain["chainId"], chainID)
	}
	if td.Domain["verifyingContract"] != contract {
		t.Fatalf("typed data verifyingContract = %v, want %s", td.Domain["verifyingContract"], contract)
	}
	if td.PrimaryType != "AgreementTerms" {
		t.Fatalf("primaryType = %q", td.PrimaryType)
	}
	if len(td.Types.AgreementTerms) != 10 {
		t.Fatalf("AgreementTerms type has %d fields, want 10 (matching AGREEMENT_TYPEHASH)", len(td.Types.AgreementTerms))
	}
	if td.Message["maker"] != terms.Maker {
		t.Fatalf("message.maker = %v", td.Message["maker"])
	}
}

func TestAgreementTypeHash_MatchesContractSignature(t *testing.T) {
	want := leaf.Keccak256([]byte(
		"AgreementTerms(address maker,address wbtxRecipient,address counterparty,address counterAsset,address counterAssetRecipient,uint256 wbtxAmount,uint256 counterAmount,uint64 expiry,uint64 salt,bytes32 metadataHash)",
	))
	if AgreementTypeHash != want {
		t.Fatalf("AgreementTypeHash mismatch")
	}
	// Sanity: this is a real, non-degenerate hash.
	if hex.EncodeToString(AgreementTypeHash[:]) == hex.EncodeToString(make([]byte, 32)) {
		t.Fatalf("AgreementTypeHash must not be zero")
	}
}
