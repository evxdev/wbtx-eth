// Package validator implements B7 (lite-validator): ARCHITECTURE.md B7,
// LITE-STANDALONE-BRIDGE-SPEC.md §7.8/§11.4. THE trust boundary
// (THREAT-MODEL-PREIMPL.md security thesis): "validators attest ONLY
// objective BTX-chain facts... and NOTHING Ethereum-side." This is made
// STRUCTURAL, not conventional (P0-12), by three independent mechanisms
// this package enforces:
//
//  1. Frozen leaf schema: the ONLY object Kinds this package will ever
//     process are canonical.KindDeposit/KindPayout (pkg/proof.LeafFor's
//     switch statement has no other case) — anything else is rejected
//     before any recomputation is attempted.
//  2. Independent recomputation: every object the aggregator claims is
//     re-derived FROM BTX RPC ONLY (never trusted at face value) and
//     compared field-by-field against the claim; the validator never
//     reads an Ethereum RPC to validate an object.
//  3. Anti-equivocation (internal/validator.EquivocationStore): a
//     validator physically cannot sign two different roots for the same
//     checkpoint height, regardless of how many times or in what order it
//     is asked.
package validator

import (
	"context"
	"encoding/hex"
	"fmt"
	"log"
	"strings"

	secp256k1 "github.com/decred/dcrd/dcrec/secp256k1/v4"
	"github.com/decred/dcrd/dcrec/secp256k1/v4/ecdsa"

	"github.com/evx/eth-wbtx-lite-bridge/internal/btxrpc"
	"github.com/evx/eth-wbtx-proof-producer/pkg/canonical"
	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
	"github.com/evx/eth-wbtx-proof-producer/pkg/proof"
)

// Config configures one Validator instance. One Validator is bound to
// exactly one (ValidatorSetID, ProofDomain) tuple for its whole lifetime
// (LITE-SPEC §7.8) — see EquivocationStore's doc comment for why that
// makes height-only equivocation keys sound.
type Config struct {
	Domain                 proof.ProofDomain
	EthereumChainID        uint64 // chainId in the EIP-712 domain (destination chain)
	LightClientAddress     [20]byte
	ValidatorSetID         uint64
	MinConfirmations       uint64 // BTX confirmations required before attesting a DEPOSIT
	PayoutMinConfirmations uint64 // BTX confirmations required before attesting a PAYOUT
}

// Validator independently verifies and signs checkpoints.
type Validator struct {
	btxRPC  *btxrpc.Client
	cfg     Config
	equiv   *EquivocationStore
	privKey *secp256k1.PrivateKey
	address string
	logger  *log.Logger
}

// New creates a Validator signing with privKey (raw 32-byte secp256k1
// private key).
func New(btxRPC *btxrpc.Client, cfg Config, equiv *EquivocationStore, privKey *secp256k1.PrivateKey, logger *log.Logger) *Validator {
	if logger == nil {
		logger = log.Default()
	}
	return &Validator{
		btxRPC:  btxRPC,
		cfg:     cfg,
		equiv:   equiv,
		privKey: privKey,
		address: AddressFromPubKey(privKey.PubKey()),
		logger:  logger,
	}
}

// Address returns this validator's Ethereum-style signing address
// (keccak256(uncompressed_pubkey[1:])[12:], matching go-ethereum's
// crypto.PubkeyToAddress).
func (v *Validator) Address() string { return v.address }

// AddressFromPubKey derives the 0x-prefixed lowercase Ethereum address for
// pub, mirroring services/evx-indexer/internal/api.AddressFromPubKey (the
// existing production convention this module reuses rather than
// reinventing).
func AddressFromPubKey(pub *secp256k1.PublicKey) string {
	uncompressed := pub.SerializeUncompressed() // 0x04 || X(32) || Y(32)
	h := leaf.Keccak256(uncompressed[1:])
	return "0x" + hex.EncodeToString(h[12:])
}

// ValidateAndSign is the LITE-SPEC §12.3 POST /v1/checkpoints/validate-and-
// sign handler's core logic: recompute the claimed root independently,
// independently re-verify every object against BTX RPC (frozen-leaf-schema
// + BTX-only recomputation), and — only if everything checks out AND
// signing this root does not conflict with anything already signed for
// this height — sign the EIP-712 checkpoint digest.
//
// approved=false (err=nil) means "validated and REJECTED" (a normal,
// expected outcome for a bad/tampered request — never treated as a system
// failure). err != nil means an operational failure (RPC unreachable,
// store corruption) the caller should alert on.
func (v *Validator) ValidateAndSign(ctx context.Context, height uint64, claimedRootHex string, objects []canonical.Object) (approved bool, signatureHex string, reason string, err error) {
	if len(objects) == 0 {
		return false, "", "empty object set", nil
	}
	for _, o := range objects {
		if o.Kind != canonical.KindDeposit && o.Kind != canonical.KindPayout {
			return false, "", fmt.Sprintf("frozen leaf schema violation: unknown kind %q", o.Kind), nil
		}
	}

	batch, err := proof.BuildBatch(height, objects, v.cfg.Domain)
	if err != nil {
		return false, "", fmt.Sprintf("BuildBatch failed: %v", err), nil
	}
	gotRootHex := "0x" + hex.EncodeToString(batch.Root[:])
	if !strings.EqualFold(gotRootHex, claimedRootHex) {
		return false, "", fmt.Sprintf("claimed root %s does not match independently recomputed root %s", claimedRootHex, gotRootHex), nil
	}

	for i, o := range objects {
		if err := v.independentlyVerify(ctx, o); err != nil {
			return false, "", fmt.Sprintf("object %d failed independent BTX verification: %v", i, err), nil
		}
	}

	alreadySigned, err := v.equiv.CheckAndRecord(height, gotRootHex)
	if err != nil {
		return false, "", "", err // equivocation refusal or store failure -- operational
	}
	_ = alreadySigned // deterministic signing makes this branch a no-op either way

	digest := CheckpointDigest(v.cfg.EthereumChainID, v.cfg.LightClientAddress, v.cfg.Domain.BtxChainID, v.cfg.ValidatorSetID, height, batch.Root)
	sig := signEthereum(v.privKey, digest)
	return true, sig, "", nil
}

// independentlyVerify re-derives obj FROM BTX RPC ONLY and rejects any
// discrepancy. It NEVER reads an Ethereum RPC (B-1's structural boundary).
func (v *Validator) independentlyVerify(ctx context.Context, obj canonical.Object) error {
	if err := obj.Validate(); err != nil {
		return fmt.Errorf("malformed object: %w", err)
	}
	txid := strings.TrimPrefix(strings.TrimPrefix(obj.Txid, "0x"), "0X")
	rawTx, err := v.btxRPC.GetRawTransaction(ctx, txid)
	if err != nil {
		return fmt.Errorf("getrawtransaction(%s): %w", txid, err)
	}

	switch obj.Kind {
	case canonical.KindDeposit:
		return v.verifyDeposit(ctx, obj, rawTx)
	case canonical.KindPayout:
		return v.verifyPayout(obj, rawTx)
	default:
		return fmt.Errorf("unreachable: frozen leaf schema already checked kind %q", obj.Kind)
	}
}

func (v *Validator) verifyDeposit(ctx context.Context, obj canonical.Object, rawTx *btxrpc.RawTransaction) error {
	if obj.SourceChainID != v.cfg.Domain.BtxChainID {
		return fmt.Errorf("sourceChainId %d does not match configured btxChainId %d", obj.SourceChainID, v.cfg.Domain.BtxChainID)
	}
	if uint64(rawTx.Confirmations) < v.cfg.MinConfirmations {
		return fmt.Errorf("confirmations %d below required %d", rawTx.Confirmations, v.cfg.MinConfirmations)
	}
	if int(obj.Vout) >= len(rawTx.Vout) {
		return fmt.Errorf("vout %d out of range (tx has %d outputs)", obj.Vout, len(rawTx.Vout))
	}

	memo, foundOpReturn, validMemo := btxrpc.ParseFirstDepositMemo(rawTx.Vout)
	if !foundOpReturn || !validMemo {
		return fmt.Errorf("no valid canonical deposit memo on this transaction")
	}
	if !strings.EqualFold(memo.EVXRecipient, obj.Recipient) {
		return fmt.Errorf("memo recipient %s does not match claimed recipient %s", memo.EVXRecipient, obj.Recipient)
	}
	if memo.AmountSats != obj.AmountSat {
		return fmt.Errorf("memo amount %d does not match claimed amountSat %d", memo.AmountSats, obj.AmountSat)
	}
	if memo.ChainID != v.cfg.Domain.DestinationChainID {
		return fmt.Errorf("memo destinationChainId %d does not match configured %d", memo.ChainID, v.cfg.Domain.DestinationChainID)
	}
	// Confirm the vout amount (independently, from the UTXO itself, not
	// only the memo) matches the claimed amount.
	amountSat := btxrpc.BTCToSatoshis(fmt.Sprintf("%.8f", rawTx.Vout[obj.Vout].Value))
	if amountSat != obj.AmountSat {
		return fmt.Errorf("vout[%d] amount %d does not match claimed amountSat %d", obj.Vout, amountSat, obj.AmountSat)
	}
	return nil
}

func (v *Validator) verifyPayout(obj canonical.Object, rawTx *btxrpc.RawTransaction) error {
	if uint64(rawTx.Confirmations) < v.cfg.PayoutMinConfirmations {
		return fmt.Errorf("confirmations %d below required %d", rawTx.Confirmations, v.cfg.PayoutMinConfirmations)
	}
	if int(obj.Vout) >= len(rawTx.Vout) {
		return fmt.Errorf("vout %d out of range (tx has %d outputs)", obj.Vout, len(rawTx.Vout))
	}
	vout := rawTx.Vout[obj.Vout]
	scriptHex := strings.ToLower(vout.ScriptPubKey.Hex)
	wantScriptHex := strings.ToLower(strings.TrimPrefix(obj.DestinationScriptPubKey, "0x"))
	if wantScriptHex == "" {
		return fmt.Errorf("object has no destinationScriptPubKey to verify against")
	}
	if scriptHex != wantScriptHex {
		return fmt.Errorf("vout[%d] script %s does not match claimed destination %s", obj.Vout, scriptHex, wantScriptHex)
	}
	amountSat := btxrpc.BTCToSatoshis(fmt.Sprintf("%.8f", vout.Value))
	if amountSat != obj.AmountSat {
		return fmt.Errorf("vout[%d] amount %d does not match claimed amountSat %d", obj.Vout, amountSat, obj.AmountSat)
	}
	return nil
}

// signEthereum signs digest with priv and returns the Ethereum-style
// [R(32) || S(32) || V(27/28)] hex signature, mirroring
// services/evx-indexer/internal/api.SignAuthSecp256k1's exact convention
// (decred's SignCompact recoveryCode is already 27+recid).
func signEthereum(priv *secp256k1.PrivateKey, digest [32]byte) string {
	c := ecdsa.SignCompact(priv, digest[:], false)
	eth := make([]byte, 65)
	copy(eth[0:32], c[1:33])
	copy(eth[32:64], c[33:65])
	eth[64] = c[0]
	return "0x" + hex.EncodeToString(eth)
}
