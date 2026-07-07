// Package reconciler implements X-3's cross-chain reserve reconciler (docs/
// specs/wbtx-two-product-reserve-reconciliation-SPEC.md): the standing,
// stateless, replayable service that independently re-verifies the
// disjointness invariant WBTXCustodyCensus enforces on-chain, and — because
// the census itself makes cross-product SCRIPT collisions structurally
// impossible, but a governance/operational mistake could still point a
// product's live tooling at a script that was NEVER put through the census
// at all — the physical BTX UTXO-set overlap and per-product solvency,
// directly from the BTX chain.
//
// One reconciliation round:
//  1. Reads WBTXCustodyCensus.custodyCommitment(NATIVE) and (ETH_WRAPPER) on
//     the EVX chain.
//  2. Reads QuorumReserveGate.custodyCommitment() on Ethereum and asserts it
//     equals the census's ETH_WRAPPER commitment (PIN_MISMATCH otherwise).
//  3. Enumerates the REAL native custody scripts: VaultBTXMinter's
//     vaultScriptPubKey, BTXDepositVerifier's btxBridgeScriptPubKey, and
//     every Babylon staking root NativeBTXVault has ever registered
//     (NativeBTXVault.CommitmentRegistered logs — see the residual note on
//     Config.NativeBTXVaultFromBlock) plus the Ethereum-wrapper's one
//     configured vault script (resolved via BTX RPC, no wallet dependency).
//  4. scantxoutset's each script (raw(<hex>) descriptors for the
//     chain-derived native scripts, the configured addr(...) for the
//     Ethereum-wrapper vault) and asserts the two UTXO sets share no
//     (txid,vout) (DOUBLE_PLEDGE otherwise) and that each product's reported
//     supply does not exceed its custodied BTX (DEFICIT otherwise).
//  5. On ANY violation: halts QuorumReserveGate (mints stop) and returns a
//     signed (if a signing key is configured), replayable RoundReport.
//
// HONEST LIMIT (see the SPEC's "Honest limits" section): this is
// detect-and-halt, not on-chain-prevent — nothing FORCES this service to
// run; it must be operated as a standing, alerted service (see
// PRODUCTION-GO-LIVE-CHECKLIST.md).
package reconciler

import (
	"context"
	"encoding/hex"
	"fmt"
	"log"
	"math/big"
	"sort"
	"strings"
	"time"

	secp256k1 "github.com/decred/dcrd/dcrec/secp256k1/v4"
	"github.com/decred/dcrd/dcrec/secp256k1/v4/ecdsa"

	"github.com/evx/eth-wbtx-lite-bridge/internal/btxrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/ethrpc"
	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
)

// Product identifiers -- MUST match WBTXProductIds.NATIVE / ETH_WRAPPER
// (packages/contracts-bridge/src/WBTXProductIds.sol) exactly; see that
// library's doc comment on why the literal is duplicated rather than
// imported (a different chain/compilation unit).
var (
	ProductNative     = leaf.Keccak256([]byte("EVX:WBTX:NATIVE:v1"))
	ProductEthWrapper = leaf.Keccak256([]byte("EVX:WBTX:ETH_WRAPPER:v1"))
)

// p2mrPrefix is WBTXCustodyCensus.P2MR_PREFIX (0x52 0x20 -- OP_2 PUSH32,
// witness v2), used to reconstruct a Babylon staking root's full
// scriptPubKey. MUST match the REAL native custody scriptPubKey prefix
// (`BTXTxParser.witnessProgram32` / `BTXAddressValidator` DEST_P2MR both
// require `scriptPubKey[0] == 0x52`) -- NOT 0x51 (OP_1/witness v1), which
// real BTX solves as classical Schnorr P2TR (WitnessV1Taproot), a
// different output type the native custody path never produces (ground
// truth: btx addresstype.cpp:152-155/147-150, solver.cpp:171-173; see
// docs/specs/pq-evx-btx-address-parity-SPEC.md -- this supersedes the X-3
// value, which matched the wrong EVX-side assumption, not BTX consensus).
var p2mrPrefix = []byte{0x52, 0x20}

// commitmentRegisteredSig is the FULL keccak256 of NativeBTXVault's
// CommitmentRegistered event signature (topic0 -- unlike a function
// selector, a log topic is the untruncated 32-byte hash).
var commitmentRegisteredEventSig = leaf.Keccak256(
	[]byte("CommitmentRegistered(bytes32,bytes32,address,bytes32,uint32)"),
)

var (
	custodyCommitmentSelector  = leaf.Selector("custodyCommitment(bytes32)")
	gateCustodyCommitmentSel   = leaf.Selector("custodyCommitment()")
	vaultScriptPubKeySelector  = leaf.Selector("vaultScriptPubKey()")
	bridgeScriptPubKeySelector = leaf.Selector("btxBridgeScriptPubKey()")
	totalSupplySelector        = leaf.Selector("totalSupply()")
	haltSelector               = leaf.Selector("halt()")
)

// SatScale mirrors EthereumWBTX.SAT_SCALE / reservereporter.SatScale (1 BTX
// satoshi = 1e10 wBTX wei). Kept local (not imported) so this package has no
// dependency on reservereporter for one pinned constant.
const SatScale = 10_000_000_000

// Config configures one Reconciler round.
type Config struct {
	// EVX chain (WBTXCustodyCensus + the native custody surfaces).
	Census             string
	NativeBTXVault     string
	VaultBTXMinter     string
	BTXDepositVerifier string
	// NativeBTXVaultFromBlock is the eth_getLogs lower bound for enumerating
	// NativeBTXVault.CommitmentRegistered (Babylon staking roots). RESIDUAL:
	// this build rescans [FromBlock, latest] every round rather than
	// persisting a cursor (the other lite-bridge watchers persist a cursor
	// file; a production reconciler should too once staking-root volume
	// makes a full rescan too slow -- see the final report).
	NativeBTXVaultFromBlock uint64

	// Ethereum chain.
	ReserveGate string
	Token       string // EthereumWBTX (for totalSupply)

	// BTX chain: the Ethereum-wrapper's one configured custody vault
	// address (mirrors reservereporter.Config.VaultAddress -- the same
	// value SHOULD be configured in both places).
	EthWrapperVaultAddress string

	// From is the sender for QuorumReserveGate.halt() on a violation. Must
	// hold HALTER_ROLE (an operational prerequisite -- see the final report).
	From string

	// PinMismatchDebounceRounds is how many CONSECUTIVE rounds a PIN_MISMATCH
	// (Ethereum QuorumReserveGate.custodyCommitment() disagreeing with the
	// EVX census's ETH_WRAPPER commitment) must persist before halt() is
	// actually called (defaults to defaultPinMismatchDebounceRounds when <=
	// 0). This absorbs a benign custody-rotation race where the two sides
	// transiently disagree for a single round -- e.g. the census claims a
	// new script an instant before the Ethereum-side pin is updated to
	// match -- without halting mints; a genuine lying/stale pin persists
	// across rounds and still halts. DOUBLE_PLEDGE and DEFICIT are NEVER
	// debounced: those always halt on the very round they're detected.
	PinMismatchDebounceRounds int

	Now func() time.Time
}

// defaultPinMismatchDebounceRounds is used when Config.PinMismatchDebounceRounds
// is unset (<= 0).
const defaultPinMismatchDebounceRounds = 2

// Reconciler runs reconciliation rounds.
type Reconciler struct {
	evxRPC ethrpc.Client
	ethRPC ethrpc.Client
	btxRPC *btxrpc.Client
	cfg    Config
	signer *secp256k1.PrivateKey // optional; nil = unsigned reports
	logger *log.Logger

	// consecutivePinMismatch counts consecutive rounds (across calls to
	// Reconcile on this SAME Reconciler instance -- the daemon's main loop
	// reuses one instance across its whole lifetime) that observed a
	// PIN_MISMATCH; reset to 0 the instant a round's pin matches again.
	consecutivePinMismatch int
}

// New creates a Reconciler. signer may be nil (unsigned reports).
func New(evxRPC, ethRPC ethrpc.Client, btxRPC *btxrpc.Client, cfg Config, signer *secp256k1.PrivateKey, logger *log.Logger) *Reconciler {
	if logger == nil {
		logger = log.Default()
	}
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	return &Reconciler{evxRPC: evxRPC, ethRPC: ethRPC, btxRPC: btxRPC, cfg: cfg, signer: signer, logger: logger}
}

// UTXO is one unspent output, keyed by (txid, vout) for set-disjointness.
type UTXO struct {
	Txid   string
	Vout   uint32
	Sats   uint64
	Script string // which named script this UTXO was found under (audit trail)
}

func (u UTXO) key() string { return fmt.Sprintf("%s:%d", u.Txid, u.Vout) }

// RoundReport is X-3's replayable, (optionally) signed reconciliation
// record. Any party can recompute `hashReport` over the same fields and
// verify `Signature` against the reconciler's known signing address.
type RoundReport struct {
	Timestamp            int64    `json:"timestamp"`
	NativeCommitment     string   `json:"nativeCommitment"`     // census.custodyCommitment(NATIVE)
	EthWrapperCommitment string   `json:"ethWrapperCommitment"` // census.custodyCommitment(ETH_WRAPPER)
	EthereumPin          string   `json:"ethereumPin"`          // QuorumReserveGate.custodyCommitment()
	NativeCustodySat     uint64   `json:"nativeCustodySat"`
	EthWrapperCustodySat uint64   `json:"ethWrapperCustodySat"`
	EthWrapperSupplySat  uint64   `json:"ethWrapperSupplySat"`
	NativeScriptCount    int      `json:"nativeScriptCount"`
	Verdict              string   `json:"verdict"` // "OK" or the first violation code
	Violations           []string `json:"violations"`
	Halted               bool     `json:"halted"`
	SignerAddress        string   `json:"signerAddress,omitempty"`
	Signature            string   `json:"signature,omitempty"`
}

// Violation codes.
const (
	VerdictOK             = "OK"
	ViolationPinMismatch  = "PIN_MISMATCH"
	ViolationDoublePledge = "DOUBLE_PLEDGE"
	ViolationDeficit      = "DEFICIT"
)

// Reconcile runs one round.
func (rc *Reconciler) Reconcile(ctx context.Context) (RoundReport, error) {
	report := RoundReport{Timestamp: rc.cfg.Now().Unix()}
	var violations []string

	nativeCommitment, err := rc.readCommitment(ctx, rc.cfg.Census, ProductNative)
	if err != nil {
		return report, fmt.Errorf("reconciler: census.custodyCommitment(NATIVE): %w", err)
	}
	ethWrapperCommitment, err := rc.readCommitment(ctx, rc.cfg.Census, ProductEthWrapper)
	if err != nil {
		return report, fmt.Errorf("reconciler: census.custodyCommitment(ETH_WRAPPER): %w", err)
	}
	report.NativeCommitment = hexOf(nativeCommitment)
	report.EthWrapperCommitment = hexOf(ethWrapperCommitment)

	pinRet, err := rc.ethRPC.Call(ctx, rc.cfg.ReserveGate, leaf.EncodeCall(gateCustodyCommitmentSel, nil))
	if err != nil {
		return report, fmt.Errorf("reconciler: reserveGate.custodyCommitment(): %w", err)
	}
	var pin [32]byte
	copy(pin[:], pinRet)
	report.EthereumPin = hexOf(pin)

	pinMismatchNow := pin != ethWrapperCommitment
	if pinMismatchNow {
		rc.consecutivePinMismatch++
	} else {
		rc.consecutivePinMismatch = 0
	}
	debounceThreshold := rc.cfg.PinMismatchDebounceRounds
	if debounceThreshold <= 0 {
		debounceThreshold = defaultPinMismatchDebounceRounds
	}
	// Only a PIN_MISMATCH that has PERSISTED for `debounceThreshold`
	// consecutive rounds is allowed to trigger halt() below -- a single
	// (or under-threshold) transient disagreement is still reported (so
	// operators see it coming) but does not stop mints.
	pinMismatchHalts := pinMismatchNow && rc.consecutivePinMismatch >= debounceThreshold
	if pinMismatchNow {
		violations = append(violations, ViolationPinMismatch)
		rc.logger.Printf(
			"reconciler: %s: ethereum pin=%s census(ETH_WRAPPER)=%s (consecutive=%d/%d, halts=%v)",
			ViolationPinMismatch, hexOf(pin), hexOf(ethWrapperCommitment), rc.consecutivePinMismatch, debounceThreshold, pinMismatchHalts,
		)
	}

	nativeScripts, err := rc.nativeScripts(ctx)
	if err != nil {
		return report, fmt.Errorf("reconciler: enumerating native scripts: %w", err)
	}
	report.NativeScriptCount = len(nativeScripts)

	nativeUTXOs, nativeSat, err := rc.scanScripts(ctx, nativeScripts, "native")
	if err != nil {
		return report, fmt.Errorf("reconciler: scanning native scripts: %w", err)
	}
	report.NativeCustodySat = nativeSat

	ethWrapperUTXOs, ethWrapperSat, err := rc.scanEthWrapperVault(ctx)
	if err != nil {
		return report, fmt.Errorf("reconciler: scanning eth-wrapper vault: %w", err)
	}
	report.EthWrapperCustodySat = ethWrapperSat

	if overlap := disjoint(nativeUTXOs, ethWrapperUTXOs); len(overlap) > 0 {
		violations = append(violations, ViolationDoublePledge)
		rc.logger.Printf("reconciler: %s: %d UTXO(s) counted under BOTH products: %v", ViolationDoublePledge, len(overlap), overlap)
	}

	ethWrapperSupplySat, err := rc.ethWrapperSupplySat(ctx)
	if err != nil {
		return report, fmt.Errorf("reconciler: EthereumWBTX.totalSupply(): %w", err)
	}
	report.EthWrapperSupplySat = ethWrapperSupplySat
	if ethWrapperSupplySat > ethWrapperSat {
		violations = append(violations, ViolationDeficit)
		rc.logger.Printf("reconciler: %s (ETH_WRAPPER): supply=%d sat > custody=%d sat", ViolationDeficit, ethWrapperSupplySat, ethWrapperSat)
	}
	// NATIVE-side supply<=custody is intentionally NOT checked here: it is
	// ALREADY consensus-enforced on-chain (ProofOfReserves.attest reverts
	// Undercollateralized) with a stronger, block-bound guarantee than this
	// off-chain sampling could add; this reconciler's native-side value-add
	// is the disjointness/pin checks above, not re-deriving a check the
	// chain already performs authoritatively.

	report.Violations = violations
	if len(violations) == 0 {
		report.Verdict = VerdictOK
	} else {
		report.Verdict = violations[0]
	}

	// DOUBLE_PLEDGE and DEFICIT always halt immediately -- they are never
	// debounced. PIN_MISMATCH only halts once it has persisted for
	// `debounceThreshold` consecutive rounds (see pinMismatchHalts above).
	haltNow := false
	for _, v := range violations {
		switch v {
		case ViolationDoublePledge, ViolationDeficit:
			haltNow = true
		case ViolationPinMismatch:
			if pinMismatchHalts {
				haltNow = true
			}
		}
	}

	if haltNow {
		if err := rc.halt(ctx); err != nil {
			// The violation is real regardless of whether the halt tx itself
			// succeeded -- surface both, never mask the finding with a halt-tx error.
			return report, fmt.Errorf("reconciler: violations=%v; halt() FAILED: %w", violations, err)
		}
		report.Halted = true
	}

	rc.sign(&report)
	return report, nil
}

// readCommitment calls WBTXCustodyCensus.custodyCommitment(productId) on the
// EVX chain.
func (rc *Reconciler) readCommitment(ctx context.Context, census string, productID [32]byte) ([32]byte, error) {
	var out [32]byte
	ret, err := rc.evxRPC.Call(ctx, census, leaf.EncodeCall(custodyCommitmentSelector, []leaf.Arg{leaf.StaticBytes32(productID)}))
	if err != nil {
		return out, err
	}
	if len(ret) < 32 {
		return out, fmt.Errorf("short return (%d bytes)", len(ret))
	}
	copy(out[:], ret[:32])
	return out, nil
}

// nativeScripts enumerates every REAL native custody scriptPubKey: the
// well-known governance-set vault/bridge scripts plus every Babylon staking
// root ever registered (via CommitmentRegistered logs).
func (rc *Reconciler) nativeScripts(ctx context.Context) (map[string][]byte, error) {
	scripts := make(map[string][]byte) // name -> scriptPubKey bytes

	if rc.cfg.VaultBTXMinter != "" {
		ret, err := rc.evxRPC.Call(ctx, rc.cfg.VaultBTXMinter, leaf.EncodeCall(vaultScriptPubKeySelector, nil))
		if err != nil {
			return nil, fmt.Errorf("VaultBTXMinter.vaultScriptPubKey(): %w", err)
		}
		if script, ok := decodeSingleDynamicBytes(ret); ok && len(script) > 0 {
			scripts["vaultBTXMinter"] = script
		}
	}
	if rc.cfg.BTXDepositVerifier != "" {
		ret, err := rc.evxRPC.Call(ctx, rc.cfg.BTXDepositVerifier, leaf.EncodeCall(bridgeScriptPubKeySelector, nil))
		if err != nil {
			return nil, fmt.Errorf("BTXDepositVerifier.btxBridgeScriptPubKey(): %w", err)
		}
		if script, ok := decodeSingleDynamicBytes(ret); ok && len(script) > 0 {
			scripts["btxDepositVerifier"] = script
		}
	}

	if rc.cfg.NativeBTXVault != "" {
		toBlock, err := rc.evxRPC.BlockNumber(ctx)
		if err != nil {
			return nil, fmt.Errorf("evx BlockNumber(): %w", err)
		}
		logs, err := rc.evxRPC.GetLogs(ctx, ethrpc.LogFilter{
			Address:   rc.cfg.NativeBTXVault,
			Topics:    []string{"0x" + hex.EncodeToString(commitmentRegisteredEventSig[:])},
			FromBlock: rc.cfg.NativeBTXVaultFromBlock,
			ToBlock:   toBlock,
		})
		if err != nil {
			return nil, fmt.Errorf("NativeBTXVault CommitmentRegistered logs: %w", err)
		}
		for i, lg := range logs {
			if len(lg.Topics) < 3 {
				continue // malformed/foreign log; skip rather than fail the whole round
			}
			rootHex := lg.Topics[2]
			rootBytes, err := hex.DecodeString(trimHex(rootHex))
			if err != nil || len(rootBytes) != 32 {
				continue
			}
			script := append(append([]byte{}, p2mrPrefix...), rootBytes...)
			scripts[fmt.Sprintf("stakingRoot#%d", i)] = script
		}
	}

	return scripts, nil
}

// scanScripts scantxoutset's every named scriptPubKey via a raw(<hex>)
// descriptor and returns the union of UTXOs + total satoshis.
func (rc *Reconciler) scanScripts(ctx context.Context, scripts map[string][]byte, group string) ([]UTXO, uint64, error) {
	var utxos []UTXO
	var total uint64
	names := make([]string, 0, len(scripts))
	for name := range scripts {
		names = append(names, name)
	}
	sort.Strings(names) // deterministic scan order
	for _, name := range names {
		descriptor := fmt.Sprintf("raw(%s)", hex.EncodeToString(scripts[name]))
		scan, err := rc.btxRPC.ScanTxOutSet(ctx, descriptor)
		if err != nil {
			return nil, 0, fmt.Errorf("scantxoutset(%s/%s): %w", group, name, err)
		}
		for _, u := range scan.Unspents {
			sat := btxrpc.BTCToSatoshis(u.Amount.String())
			utxos = append(utxos, UTXO{Txid: u.TxID, Vout: u.Vout, Sats: sat, Script: name})
			total += sat
		}
	}
	return utxos, total, nil
}

func (rc *Reconciler) scanEthWrapperVault(ctx context.Context) ([]UTXO, uint64, error) {
	if rc.cfg.EthWrapperVaultAddress == "" {
		return nil, 0, fmt.Errorf("EthWrapperVaultAddress not configured")
	}
	scan, err := rc.btxRPC.ScanTxOutSet(ctx, fmt.Sprintf("addr(%s)", rc.cfg.EthWrapperVaultAddress))
	if err != nil {
		return nil, 0, err
	}
	var utxos []UTXO
	var total uint64
	for _, u := range scan.Unspents {
		sat := btxrpc.BTCToSatoshis(u.Amount.String())
		utxos = append(utxos, UTXO{Txid: u.TxID, Vout: u.Vout, Sats: sat, Script: "ethWrapperVault"})
		total += sat
	}
	return utxos, total, nil
}

func (rc *Reconciler) ethWrapperSupplySat(ctx context.Context) (uint64, error) {
	ret, err := rc.ethRPC.Call(ctx, rc.cfg.Token, leaf.EncodeCall(totalSupplySelector, nil))
	if err != nil {
		return 0, err
	}
	weiTotal := new(big.Int).SetBytes(ret)
	sat := new(big.Int).Quo(weiTotal, big.NewInt(SatScale))
	if !sat.IsUint64() {
		return 0, fmt.Errorf("totalSupply implausibly large: %s wei", weiTotal)
	}
	return sat.Uint64(), nil
}

// halt calls QuorumReserveGate.halt(). The caller (rc.cfg.From) must hold
// HALTER_ROLE.
func (rc *Reconciler) halt(ctx context.Context) error {
	calldata := leaf.EncodeCall(haltSelector, nil)
	txHash, err := rc.ethRPC.SendTransaction(ctx, rc.cfg.From, rc.cfg.ReserveGate, calldata)
	if err != nil {
		return err
	}
	rc.logger.Printf("reconciler: HALTED QuorumReserveGate (tx=%s)", txHash)
	return nil
}

// disjoint returns the (txid,vout) keys present in BOTH utxo sets.
func disjoint(a, b []UTXO) []string {
	seen := make(map[string]bool, len(a))
	for _, u := range a {
		seen[u.key()] = true
	}
	var overlap []string
	for _, u := range b {
		if seen[u.key()] {
			overlap = append(overlap, u.key())
		}
	}
	return overlap
}

// hashReport is the deterministic commitment RoundReport.Signature is over:
// keccak256 of the fixed-order concatenation of every field (never a
// map/JSON encoding, whose field order is not guaranteed stable across Go
// versions/encoders -- replay verification must not depend on that).
func hashReport(r RoundReport) [32]byte {
	buf := fmt.Sprintf(
		"%d|%s|%s|%s|%d|%d|%d|%d|%s|%v",
		r.Timestamp, r.NativeCommitment, r.EthWrapperCommitment, r.EthereumPin,
		r.NativeCustodySat, r.EthWrapperCustodySat, r.EthWrapperSupplySat, r.NativeScriptCount,
		r.Verdict, r.Violations,
	)
	return leaf.Keccak256([]byte(buf))
}

func (rc *Reconciler) sign(report *RoundReport) {
	if rc.signer == nil {
		return
	}
	digest := hashReport(*report)
	sig := ecdsa.SignCompact(rc.signer, digest[:], false)
	eth := make([]byte, 65)
	copy(eth[0:32], sig[1:33])
	copy(eth[32:64], sig[33:65])
	eth[64] = sig[0]
	report.Signature = "0x" + hex.EncodeToString(eth)
	pub := rc.signer.PubKey().SerializeUncompressed()
	addrHash := leaf.Keccak256(pub[1:])
	report.SignerAddress = "0x" + hex.EncodeToString(addrHash[12:])
}

// VerifyReportSignature independently recomputes hashReport and checks that
// recovering a signer from `sig` against it yields `expectedSignerAddress`
// -- the replay-verification counterpart to (*Reconciler).sign, usable by
// ANY party holding an exported RoundReport with no access to this package's
// internals.
func VerifyReportSignature(r RoundReport) (bool, error) {
	if r.Signature == "" || r.SignerAddress == "" {
		return false, fmt.Errorf("reconciler: report is unsigned")
	}
	sigBytes, err := hex.DecodeString(trimHex(r.Signature))
	if err != nil || len(sigBytes) != 65 {
		return false, fmt.Errorf("reconciler: malformed signature")
	}
	digest := hashReport(r)
	compact := make([]byte, 65)
	compact[0] = sigBytes[64]
	copy(compact[1:33], sigBytes[0:32])
	copy(compact[33:65], sigBytes[32:64])
	pub, _, err := ecdsa.RecoverCompact(compact, digest[:])
	if err != nil {
		return false, fmt.Errorf("reconciler: signature recovery failed: %w", err)
	}
	uncompressed := pub.SerializeUncompressed()
	addrHash := leaf.Keccak256(uncompressed[1:])
	recovered := "0x" + hex.EncodeToString(addrHash[12:])
	return strings.EqualFold(recovered, r.SignerAddress), nil
}

// decodeSingleDynamicBytes ABI-decodes a `bytes` return value: [offset(32)]
// [length(32) @ offset][data...], mirroring redeemwatcher's identical
// pattern for log data (a Call return has the same head/tail layout, just
// with no 4-byte selector prefix to skip).
func decodeSingleDynamicBytes(ret []byte) ([]byte, bool) {
	if len(ret) < 64 {
		return nil, false
	}
	offset := new(big.Int).SetBytes(ret[0:32])
	if !offset.IsUint64() || offset.Uint64() > uint64(len(ret)) {
		return nil, false
	}
	off := offset.Uint64()
	if off+32 > uint64(len(ret)) {
		return nil, false
	}
	length := new(big.Int).SetBytes(ret[off : off+32])
	if !length.IsUint64() {
		return nil, false
	}
	l := length.Uint64()
	start := off + 32
	if start+l > uint64(len(ret)) {
		return nil, false
	}
	return ret[start : start+l], true
}

func hexOf(b [32]byte) string { return "0x" + hex.EncodeToString(b[:]) }

func trimHex(s string) string {
	return strings.TrimPrefix(strings.TrimPrefix(s, "0x"), "0X")
}
