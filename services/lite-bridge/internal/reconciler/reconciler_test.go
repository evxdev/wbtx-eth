package reconciler

import (
	"context"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math/big"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	secp256k1 "github.com/decred/dcrd/dcrec/secp256k1/v4"

	"github.com/evx/eth-wbtx-lite-bridge/internal/btxrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/ethrpc"
	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
)

// fakeChain implements ethrpc.Client entirely in-memory (mirrors
// redeemwatcher's fakeEthRPC pattern), keyed by the FULL calldata (selector +
// args) per address so distinct arguments (e.g. custodyCommitment(NATIVE) vs
// custodyCommitment(ETH_WRAPPER)) can return distinct responses.
type fakeChain struct {
	height    uint64
	responses map[string]map[string][]byte // lower(to) -> hex(calldata) -> return bytes
	logs      []ethrpc.Log
	sendCount int
	failSend  bool
}

func newFakeChain(height uint64) *fakeChain {
	return &fakeChain{height: height, responses: make(map[string]map[string][]byte)}
}

func (f *fakeChain) set(to string, calldata []byte, ret []byte) {
	to = strings.ToLower(to)
	if f.responses[to] == nil {
		f.responses[to] = make(map[string][]byte)
	}
	f.responses[to][hex.EncodeToString(calldata)] = ret
}

func (f *fakeChain) BlockNumber(ctx context.Context) (uint64, error) { return f.height, nil }
func (f *fakeChain) ChainID(ctx context.Context) (uint64, error)     { return 1, nil }
func (f *fakeChain) Call(ctx context.Context, to string, data []byte) ([]byte, error) {
	perAddr, ok := f.responses[strings.ToLower(to)]
	if !ok {
		return nil, fmt.Errorf("fakeChain: no responses configured for address %s", to)
	}
	ret, ok := perAddr[hex.EncodeToString(data)]
	if !ok {
		return nil, fmt.Errorf("fakeChain: no response configured for calldata 0x%s at %s", hex.EncodeToString(data), to)
	}
	return ret, nil
}
func (f *fakeChain) SendTransaction(ctx context.Context, from, to string, data []byte) (string, error) {
	if f.failSend {
		return "", fmt.Errorf("fakeChain: simulated broadcast failure")
	}
	f.sendCount++
	return fmt.Sprintf("0xtx%d", f.sendCount), nil
}
func (f *fakeChain) TransactionReceipt(ctx context.Context, txHash string) (uint64, bool, error) {
	return 0, false, nil
}
func (f *fakeChain) GetLogs(ctx context.Context, filter ethrpc.LogFilter) ([]ethrpc.Log, error) {
	var out []ethrpc.Log
	for _, lg := range f.logs {
		if lg.BlockNumber >= filter.FromBlock && lg.BlockNumber <= filter.ToBlock {
			out = append(out, lg)
		}
	}
	return out, nil
}
func (f *fakeChain) GasPrice(ctx context.Context) (*big.Int, error) { return big.NewInt(0), nil }
func (f *fakeChain) EstimateGas(ctx context.Context, from, to string, data []byte) (uint64, error) {
	return 0, nil
}
func (f *fakeChain) NonceAt(ctx context.Context, addr string, pending bool) (uint64, error) {
	return 0, nil
}

// encodeDynamicBytesReturn builds the ABI encoding for a single `bytes`
// return value: [offset=0x20][length][data padded to 32].
func encodeDynamicBytesReturn(data []byte) []byte {
	out := make([]byte, 0, 64+((len(data)+31)/32)*32)
	var offsetWord [32]byte
	offsetWord[31] = 0x20
	out = append(out, offsetWord[:]...)
	var lenWord [32]byte
	binary.BigEndian.PutUint64(lenWord[24:], uint64(len(data)))
	out = append(out, lenWord[:]...)
	out = append(out, data...)
	if pad := ((len(data)+31)/32)*32 - len(data); pad > 0 {
		out = append(out, make([]byte, pad)...)
	}
	return out
}

func word256FromBigInt(v *big.Int) []byte {
	w := make([]byte, 32)
	b := v.Bytes()
	copy(w[32-len(b):], b)
	return w
}

// fakeBtxd serves scantxoutset over a fixed table of descriptor -> unspents.
func fakeBtxd(t *testing.T, unspentsByDescriptor map[string][]map[string]interface{}) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Method string        `json:"method"`
			Params []interface{} `json:"params"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		var result interface{}
		switch req.Method {
		case "scantxoutset":
			scanObjs, _ := req.Params[1].([]interface{})
			descMap, _ := scanObjs[0].(map[string]interface{})
			desc, _ := descMap["desc"].(string)
			unspents := unspentsByDescriptor[desc]
			result = map[string]interface{}{"success": true, "height": 100, "unspents": unspents}
		default:
			resp := map[string]interface{}{"error": map[string]interface{}{"code": -32601, "message": "not found"}}
			_ = json.NewEncoder(w).Encode(resp)
			return
		}
		raw, _ := json.Marshal(result)
		resp := map[string]interface{}{"result": json.RawMessage(raw)}
		w.Header().Set("content-type", "application/json")
		_ = json.NewEncoder(w).Encode(resp)
	}))
	t.Cleanup(srv.Close)
	return srv
}

func unspent(txid string, vout uint32, btc string) map[string]interface{} {
	return map[string]interface{}{"txid": txid, "vout": vout, "amount": json.Number(btc), "height": 100, "confirmations": 12}
}

// testRig bundles a fully-wired (mismatch-free, by default) Reconciler plus
// the knobs each test perturbs.
type testRig struct {
	evx, eth             *fakeChain
	vaultScript          []byte
	bridgeScript         []byte
	stakingRoot          [32]byte
	stakingScript        []byte
	ethWrapperVaultAddr  string
	nativeCommitment     [32]byte
	ethWrapperCommitment [32]byte
	unspentsByDescriptor map[string][]map[string]interface{}
}

const (
	censusAddr    = "0xCC00000000000000000000000000000000CC00"
	vaultMinter   = "0xAA00000000000000000000000000000000AA00"
	depositVerify = "0xBB00000000000000000000000000000000BB00"
	nativeVault   = "0xDD00000000000000000000000000000000DD00"
	reserveGate   = "0xEE00000000000000000000000000000000EE00"
	tokenAddr     = "0xFF00000000000000000000000000000000FF00"
)

func newTestRig(t *testing.T) *testRig {
	t.Helper()
	rig := &testRig{
		evx:                 newFakeChain(1000),
		eth:                 newFakeChain(2000),
		vaultScript:         mustHex("00141111111111111111111111111111111111111a"),
		bridgeScript:        mustHex("00142222222222222222222222222222222222222b"),
		ethWrapperVaultAddr: "bcrt1qethwrapper",
	}
	copy(rig.stakingRoot[:], mustHex("3333333333333333333333333333333333333333333333333333333333333c"))
	// Built from a HARDCODED 0x52 0x20 prefix -- NOT the package's own
	// p2mrPrefix var -- so this fixture genuinely proves the reconciler
	// scans the REAL native custody script (BTXTxParser.witnessProgram32 /
	// BTXAddressValidator DEST_P2MR both require scriptPubKey[0] == 0x52,
	// i.e. OP_2/witness v2 -- ground-truthed against btx addresstype.cpp:
	// 152-155/solver.cpp:171-173; NOT 0x51/witness v1, real BTX's classical
	// Schnorr Taproot/P2TR, a different output type). If p2mrPrefix
	// regressed to the wrong 0x51 (OP_1/witness v1), this fixture's
	// descriptor key would no longer match what the reconciler requests,
	// and TestReconcile_OK_NoViolations would fail closed
	// (scantxoutset(native/stakingRoot#0) not configured) rather than
	// silently scanning the wrong script.
	realNativeP2mrPrefix := []byte{0x52, 0x20}
	rig.stakingScript = append(append([]byte{}, realNativeP2mrPrefix...), rig.stakingRoot[:]...)

	// census.custodyCommitment(NATIVE / ETH_WRAPPER)
	rig.nativeCommitment = leaf.Keccak256([]byte("native-commitment-fixture"))
	rig.ethWrapperCommitment = leaf.Keccak256([]byte("eth-wrapper-commitment-fixture"))
	rig.evx.set(censusAddr, leaf.EncodeCall(custodyCommitmentSelector, []leaf.Arg{leaf.StaticBytes32(ProductNative)}), rig.nativeCommitment[:])
	rig.evx.set(censusAddr, leaf.EncodeCall(custodyCommitmentSelector, []leaf.Arg{leaf.StaticBytes32(ProductEthWrapper)}), rig.ethWrapperCommitment[:])

	// VaultBTXMinter.vaultScriptPubKey() / BTXDepositVerifier.btxBridgeScriptPubKey()
	rig.evx.set(vaultMinter, leaf.EncodeCall(vaultScriptPubKeySelector, nil), encodeDynamicBytesReturn(rig.vaultScript))
	rig.evx.set(depositVerify, leaf.EncodeCall(bridgeScriptPubKeySelector, nil), encodeDynamicBytesReturn(rig.bridgeScript))

	// NativeBTXVault.CommitmentRegistered log (topics[2] = stakingRoot).
	rig.evx.logs = []ethrpc.Log{
		{
			Address: nativeVault,
			Topics: []string{
				"0x" + hex.EncodeToString(commitmentRegisteredEventSig[:]),
				"0x" + strings.Repeat("11", 32), // commitmentId (unused)
				"0x" + hex.EncodeToString(rig.stakingRoot[:]),
				"0x" + strings.Repeat("00", 12) + "1234567890123456789012345678901234567890", // evxRecipient
			},
			BlockNumber: 500,
		},
	}

	// QuorumReserveGate.custodyCommitment() -- matches census by default.
	rig.eth.set(reserveGate, leaf.EncodeCall(gateCustodyCommitmentSel, nil), rig.ethWrapperCommitment[:])
	// EthereumWBTX.totalSupply() -- 0 wei by default (never a deficit unless a test raises it).
	rig.eth.set(tokenAddr, leaf.EncodeCall(totalSupplySelector, nil), word256FromBigInt(big.NewInt(0)))

	rig.unspentsByDescriptor = map[string][]map[string]interface{}{
		fmt.Sprintf("raw(%s)", hex.EncodeToString(rig.vaultScript)):   {unspent("nativevaulttx", 0, "1.0")},
		fmt.Sprintf("raw(%s)", hex.EncodeToString(rig.bridgeScript)):  {unspent("nativebridgetx", 0, "0.5")},
		fmt.Sprintf("raw(%s)", hex.EncodeToString(rig.stakingScript)): {unspent("nativestaketx", 0, "2.0")},
		fmt.Sprintf("addr(%s)", rig.ethWrapperVaultAddr):              {unspent("ethwrappertx", 0, "3.0")},
	}
	return rig
}

func mustHex(s string) []byte {
	b, err := hex.DecodeString(s)
	if err != nil {
		panic(err)
	}
	return b
}

func (rig *testRig) reconciler(t *testing.T) (*Reconciler, *httptest.Server) {
	t.Helper()
	btxSrv := fakeBtxd(t, rig.unspentsByDescriptor)
	btxRPC := btxrpc.New(btxSrv.URL, "", "")
	cfg := Config{
		Census:                  censusAddr,
		NativeBTXVault:          nativeVault,
		VaultBTXMinter:          vaultMinter,
		BTXDepositVerifier:      depositVerify,
		NativeBTXVaultFromBlock: 0,
		ReserveGate:             reserveGate,
		Token:                   tokenAddr,
		EthWrapperVaultAddress:  rig.ethWrapperVaultAddr,
		From:                    "0xHalter",
	}
	return New(rig.evx, rig.eth, btxRPC, cfg, nil, nil), btxSrv
}

func TestReconcile_OK_NoViolations(t *testing.T) {
	rig := newTestRig(t)
	rc, _ := rig.reconciler(t)

	report, err := rc.Reconcile(context.Background())
	if err != nil {
		t.Fatalf("Reconcile: %v", err)
	}
	if report.Verdict != VerdictOK {
		t.Fatalf("Verdict = %q, want OK; violations=%v", report.Verdict, report.Violations)
	}
	if report.Halted {
		t.Fatalf("a clean round must never halt")
	}
	if rig.eth.sendCount != 0 {
		t.Fatalf("a clean round must never send a transaction, sendCount=%d", rig.eth.sendCount)
	}
	if report.NativeScriptCount != 3 {
		t.Fatalf("NativeScriptCount = %d, want 3 (vault+bridge+1 staking root)", report.NativeScriptCount)
	}
	wantNativeSat := uint64(100_000_000 + 50_000_000 + 200_000_000) // 1.0 + 0.5 + 2.0 BTC in sats
	if report.NativeCustodySat != wantNativeSat {
		t.Fatalf("NativeCustodySat = %d, want %d", report.NativeCustodySat, wantNativeSat)
	}
	if report.EthWrapperCustodySat != 300_000_000 {
		t.Fatalf("EthWrapperCustodySat = %d, want 300000000", report.EthWrapperCustodySat)
	}
}

// Q3 debounce: a SINGLE round of PIN_MISMATCH is reported (so operators see
// it coming) but must NOT halt -- it may be a benign custody-rotation race
// where the census and the Ethereum-side pin transiently disagree for one
// round.
func TestReconcile_PinMismatch_SingleRound_DoesNotHalt(t *testing.T) {
	rig := newTestRig(t)
	wrongPin := leaf.Keccak256([]byte("a-completely-different-pin"))
	rig.eth.set(reserveGate, leaf.EncodeCall(gateCustodyCommitmentSel, nil), wrongPin[:])
	rc, _ := rig.reconciler(t)

	report, err := rc.Reconcile(context.Background())
	if err != nil {
		t.Fatalf("Reconcile: %v", err)
	}
	if report.Verdict != ViolationPinMismatch {
		t.Fatalf("Verdict = %q, want %s (still reported even though debounced)", report.Verdict, ViolationPinMismatch)
	}
	if report.Halted {
		t.Fatalf("a SINGLE round of PIN_MISMATCH must NOT halt (debounced)")
	}
	if rig.eth.sendCount != 0 {
		t.Fatalf("a debounced PIN_MISMATCH must never send a halt() transaction, sendCount=%d", rig.eth.sendCount)
	}
}

// A PIN_MISMATCH that PERSISTS for defaultPinMismatchDebounceRounds
// consecutive rounds is a genuine lying/stale pin, not a transient race --
// it must still halt.
func TestReconcile_PinMismatch_PersistsAcrossDebounceRounds_Halts(t *testing.T) {
	rig := newTestRig(t)
	wrongPin := leaf.Keccak256([]byte("a-completely-different-pin"))
	rig.eth.set(reserveGate, leaf.EncodeCall(gateCustodyCommitmentSel, nil), wrongPin[:])
	rc, _ := rig.reconciler(t)

	for round := 1; round < defaultPinMismatchDebounceRounds; round++ {
		report, err := rc.Reconcile(context.Background())
		if err != nil {
			t.Fatalf("Reconcile (round %d): %v", round, err)
		}
		if report.Halted {
			t.Fatalf("round %d must not halt yet (threshold is %d consecutive rounds)", round, defaultPinMismatchDebounceRounds)
		}
	}

	// The Nth consecutive round: the pin is STILL wrong -- halt now.
	report, err := rc.Reconcile(context.Background())
	if err != nil {
		t.Fatalf("Reconcile (final round): %v", err)
	}
	if report.Verdict != ViolationPinMismatch {
		t.Fatalf("Verdict = %q, want %s", report.Verdict, ViolationPinMismatch)
	}
	if !report.Halted {
		t.Fatalf("a PIN_MISMATCH persisting for %d consecutive rounds must halt", defaultPinMismatchDebounceRounds)
	}
	if rig.eth.sendCount != 1 {
		t.Fatalf("expected exactly one halt() transaction, got %d", rig.eth.sendCount)
	}
}

// If the mismatch RESOLVES (the Ethereum-side pin catches up) before the
// debounce threshold is reached, the round never halts at all.
func TestReconcile_PinMismatch_ResolvesBeforeThreshold_NeverHalts(t *testing.T) {
	rig := newTestRig(t)
	wrongPin := leaf.Keccak256([]byte("transient-mismatch"))
	rig.eth.set(reserveGate, leaf.EncodeCall(gateCustodyCommitmentSel, nil), wrongPin[:])
	rc, _ := rig.reconciler(t)

	report1, err := rc.Reconcile(context.Background())
	if err != nil {
		t.Fatalf("Reconcile (round 1): %v", err)
	}
	if report1.Halted {
		t.Fatalf("round 1 must not halt")
	}

	// The race resolves: the Ethereum-side pin catches up to the census.
	rig.eth.set(reserveGate, leaf.EncodeCall(gateCustodyCommitmentSel, nil), rig.ethWrapperCommitment[:])
	report2, err := rc.Reconcile(context.Background())
	if err != nil {
		t.Fatalf("Reconcile (round 2): %v", err)
	}
	if report2.Verdict != VerdictOK {
		t.Fatalf("Verdict = %q, want OK once the pin catches up", report2.Verdict)
	}
	if report2.Halted {
		t.Fatalf("a resolved PIN_MISMATCH must never halt")
	}
	if rig.eth.sendCount != 0 {
		t.Fatalf("a resolved PIN_MISMATCH must never send a halt() transaction, sendCount=%d", rig.eth.sendCount)
	}
}

func TestReconcile_DoublePledge_HaltsAndReports(t *testing.T) {
	rig := newTestRig(t)
	// The SAME (txid,vout) is now claimed under BOTH the native vault script
	// AND the eth-wrapper vault -- the exact double-pledge X-3 exists to catch.
	rig.unspentsByDescriptor[fmt.Sprintf("addr(%s)", rig.ethWrapperVaultAddr)] = []map[string]interface{}{
		unspent("nativevaulttx", 0, "1.0"), // same outpoint as the native vault script's UTXO
	}
	rc, _ := rig.reconciler(t)

	report, err := rc.Reconcile(context.Background())
	if err != nil {
		t.Fatalf("Reconcile: %v", err)
	}
	if !contains(report.Violations, ViolationDoublePledge) {
		t.Fatalf("Violations = %v, want to contain %s", report.Violations, ViolationDoublePledge)
	}
	if !report.Halted {
		t.Fatalf("a DOUBLE_PLEDGE must halt immediately (never debounced)")
	}
	if rig.eth.sendCount != 1 {
		t.Fatalf("expected exactly one halt() transaction, got %d", rig.eth.sendCount)
	}
}

// This is the P0's central regression test: a native Babylon STAKING ROOT
// (scanned via raw(0x5220 || root) -- the REAL native custody script; real
// BTX P2MR is witness v2, ground-truthed against btx addresstype.cpp:
// 152-155/solver.cpp:171-173) and an eth-wrapper UTXO sitting at the exact
// same (txid,vout) must be caught as a genuine DOUBLE_PLEDGE. Before THIS
// fix (docs/specs/pq-evx-btx-address-parity-SPEC.md), the reconciler scanned
// raw(0x5120 || root) -- real BTX's classical Schnorr Taproot/P2TR, a
// different output type no native staking UTXO ever actually sits at -- so
// nativeUTXOs never contained the staking root's real outpoint and this
// overlap silently went undetected. (The X-3 fix that preceded this one
// "corrected" this to 0x5120 based on a mistaken EVX-side assumption about
// which witness version is P2MR -- verified against synthetic fixtures, not
// real BTX consensus; this fix supersedes it.)
func TestReconcile_DoublePledge_NativeStakingRootVsEthWrapper_HaltsAndReports(t *testing.T) {
	rig := newTestRig(t)
	rig.unspentsByDescriptor[fmt.Sprintf("addr(%s)", rig.ethWrapperVaultAddr)] = []map[string]interface{}{
		unspent("nativestaketx", 0, "2.0"), // same outpoint as the native staking-root script's UTXO
	}
	rc, _ := rig.reconciler(t)

	report, err := rc.Reconcile(context.Background())
	if err != nil {
		t.Fatalf("Reconcile: %v", err)
	}
	if report.NativeScriptCount != 3 {
		t.Fatalf("NativeScriptCount = %d, want 3 (vault+bridge+1 staking root) -- sanity: the native staking script was actually scanned", report.NativeScriptCount)
	}
	if !contains(report.Violations, ViolationDoublePledge) {
		t.Fatalf("Violations = %v, want to contain %s (native staking root vs eth-wrapper overlap)", report.Violations, ViolationDoublePledge)
	}
	if !report.Halted {
		t.Fatalf("a DOUBLE_PLEDGE must halt immediately (never debounced)")
	}
	if rig.eth.sendCount != 1 {
		t.Fatalf("expected exactly one halt() transaction, got %d", rig.eth.sendCount)
	}
}

func TestReconcile_Deficit_HaltsAndReports(t *testing.T) {
	rig := newTestRig(t)
	// eth-wrapper supply (400_000_000 sat equivalent) EXCEEDS its custodied
	// 300_000_000 sat -- an undercollateralized wrapper.
	oversupplyWei := new(big.Int).Mul(big.NewInt(400_000_000), big.NewInt(SatScale))
	rig.eth.set(tokenAddr, leaf.EncodeCall(totalSupplySelector, nil), word256FromBigInt(oversupplyWei))
	rc, _ := rig.reconciler(t)

	report, err := rc.Reconcile(context.Background())
	if err != nil {
		t.Fatalf("Reconcile: %v", err)
	}
	if !contains(report.Violations, ViolationDeficit) {
		t.Fatalf("Violations = %v, want to contain %s", report.Violations, ViolationDeficit)
	}
	if !report.Halted {
		t.Fatalf("a DEFICIT must halt")
	}
}

// FAIL path: if the violation is real but the halt() broadcast itself fails
// (e.g. a down/misconfigured RPC endpoint), the caller must still learn the
// violation occurred -- never mask a genuine finding behind an unrelated
// transport error.
func TestReconcile_HaltTxFailureSurfacesTheViolation(t *testing.T) {
	rig := newTestRig(t)
	wrongPin := leaf.Keccak256([]byte("wrong"))
	rig.eth.set(reserveGate, leaf.EncodeCall(gateCustodyCommitmentSel, nil), wrongPin[:])
	rig.eth.failSend = true
	rc, _ := rig.reconciler(t)
	// This test is about the halt-tx-failure path, not the debounce itself --
	// force an immediate-halt threshold so a single round is deterministic.
	rc.cfg.PinMismatchDebounceRounds = 1

	report, err := rc.Reconcile(context.Background())
	if err == nil {
		t.Fatalf("expected an error surfacing the failed halt() broadcast")
	}
	if !strings.Contains(err.Error(), ViolationPinMismatch) {
		t.Fatalf("error = %v, must mention the violation (%s), not just the transport failure", err, ViolationPinMismatch)
	}
	if report.Halted {
		t.Fatalf("Halted must be false when the halt broadcast itself failed")
	}
	if rig.eth.sendCount != 0 {
		t.Fatalf("a failed send must not be counted as a successful halt")
	}
}

func TestSignAndVerifyReportSignature(t *testing.T) {
	rig := newTestRig(t)
	btxSrv := fakeBtxd(t, rig.unspentsByDescriptor)
	defer btxSrv.Close()
	btxRPC := btxrpc.New(btxSrv.URL, "", "")

	privKey, err := secp256k1.GeneratePrivateKey()
	if err != nil {
		t.Fatalf("GeneratePrivateKey: %v", err)
	}
	cfg := Config{
		Census: censusAddr, NativeBTXVault: nativeVault, VaultBTXMinter: vaultMinter,
		BTXDepositVerifier: depositVerify, ReserveGate: reserveGate, Token: tokenAddr,
		EthWrapperVaultAddress: rig.ethWrapperVaultAddr, From: "0xHalter",
	}
	rc := New(rig.evx, rig.eth, btxRPC, cfg, privKey, nil)

	report, err := rc.Reconcile(context.Background())
	if err != nil {
		t.Fatalf("Reconcile: %v", err)
	}
	if report.Signature == "" || report.SignerAddress == "" {
		t.Fatalf("expected a signed report")
	}
	ok, err := VerifyReportSignature(report)
	if err != nil {
		t.Fatalf("VerifyReportSignature: %v", err)
	}
	if !ok {
		t.Fatalf("VerifyReportSignature: expected true for an untampered report")
	}

	// FAIL: tampering with ANY field must invalidate the signature.
	tampered := report
	tampered.NativeCustodySat += 1
	ok, err = VerifyReportSignature(tampered)
	if err != nil {
		t.Fatalf("VerifyReportSignature(tampered): %v", err)
	}
	if ok {
		t.Fatalf("VerifyReportSignature: a tampered report must NOT verify")
	}
}

func TestVerifyReportSignature_RejectsUnsignedReport(t *testing.T) {
	_, err := VerifyReportSignature(RoundReport{Verdict: VerdictOK})
	if err == nil {
		t.Fatalf("expected an error for an unsigned report")
	}
}

func contains(ss []string, want string) bool {
	for _, s := range ss {
		if s == want {
			return true
		}
	}
	return false
}
