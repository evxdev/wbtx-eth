// Command lite-validator is B7 of the wBTX lite bridge backend
// (ARCHITECTURE.md B7, LITE-STANDALONE-BRIDGE-SPEC.md §7.8/§11.4) -- THE
// trust boundary: it independently recomputes every deposit/payout object
// FROM BTX RPC ONLY (never trusting the aggregator's claim) and signs a
// checkpoint root only if everything it can independently verify agrees,
// with a persist-before-sign anti-equivocation store making a conflicting
// signature for the same height structurally impossible.
package main

import (
	"encoding/hex"
	"flag"
	"fmt"
	"net/http"
	"os"
	"strings"
	"time"

	secp256k1 "github.com/decred/dcrd/dcrec/secp256k1/v4"

	"github.com/evx/eth-wbtx-lite-bridge/internal/btxrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/manifest"
	"github.com/evx/eth-wbtx-lite-bridge/internal/svc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/validator"
	"github.com/evx/eth-wbtx-proof-producer/pkg/proof"
)

func main() {
	manifestPath := flag.String("manifest", "", "path to the lite bridge deployment manifest (TOML)")
	manifestCodeHash := flag.String("manifest-codehash", "", "expected manifest codehash (0x-prefixed hex); refuses to start on mismatch (P0-15)")
	equivPath := flag.String("equivocation-store", "", "durable anti-equivocation store file path")
	keyFile := flag.String("key-file", "", "path to a file containing the validator's raw 32-byte secp256k1 private key, hex-encoded (LITE-SPEC §14.2: NOT for production -- swap for HSM/cloud KMS before mainnet)")
	listenAddr := flag.String("listen", "127.0.0.1:8095", "HTTP API listen address (/v1/checkpoints/validate-and-sign)")
	flag.Parse()

	if *manifestPath == "" || *manifestCodeHash == "" || *equivPath == "" || *keyFile == "" {
		fmt.Fprintln(os.Stderr, "lite-validator: --manifest, --manifest-codehash, --equivocation-store and --key-file are required")
		os.Exit(2)
	}

	m, err := manifest.LoadAndVerify(*manifestPath, *manifestCodeHash)
	if err != nil {
		fmt.Fprintln(os.Stderr, "lite-validator:", err)
		os.Exit(1)
	}
	logger := svc.NewLogger(m.Ops.LogFormat)
	metrics := svc.NewMetrics()

	keyHex, err := os.ReadFile(*keyFile)
	if err != nil {
		logger.Error("read key file", "error", err)
		os.Exit(1)
	}
	keyBytes, err := hex.DecodeString(strings.TrimSpace(string(keyHex)))
	if err != nil || len(keyBytes) != 32 {
		logger.Error("key file must contain exactly 64 hex chars (32 bytes)", "error", err)
		os.Exit(1)
	}
	priv := secp256k1.PrivKeyFromBytes(keyBytes)

	equiv, err := validator.NewEquivocationStore(*equivPath)
	if err != nil {
		// P0-13: refuse to start on a corrupt anti-equivocation store.
		logger.Error("anti-equivocation store", "error", err)
		os.Exit(1)
	}

	proofMode, err := decodeHex32(m.Bridge.ProofMode)
	if err != nil {
		logger.Error("parse manifest bridge.proof_mode", "error", err)
		os.Exit(1)
	}
	domain := proof.ProofDomain{
		BtxChainID:         m.Chains.BtxChainID,
		DestinationChainID: m.Chains.EthereumChainID,
		BridgeID:           bridgeIDToUint64(m.Bridge.BridgeID),
		BridgeAddress:      decodeAddress(m.Bridge.Bridge),
		TokenAddress:       decodeAddress(m.Bridge.Token),
		VerifierAddress:    decodeAddress(m.Bridge.EVXVerifier),
		ProofMode:          proofMode,
	}
	rpc := btxrpc.New(m.BTX.RPCURL, m.BTX.RPCUser, m.BTX.RPCPassword)

	cfg := validator.Config{
		Domain:                 domain,
		EthereumChainID:        m.Chains.EthereumChainID,
		LightClientAddress:     decodeAddress(m.Bridge.LightClient),
		ValidatorSetID:         m.Validators.ValidatorSetID,
		MinConfirmations:       m.BTX.MinConfirmations,
		PayoutMinConfirmations: m.BTX.PayoutMinConfirmations,
	}
	v := validator.New(rpc, cfg, equiv, priv, nil)

	if m.Ops.MetricsAddr != "" {
		srv := svc.NewServer(m.Ops.MetricsAddr, metrics, nil)
		go func() {
			if err := srv.ListenAndServe(); err != nil {
				logger.Error("metrics/healthz server exited", "error", err)
			}
		}()
	}

	logger.Info("lite-validator starting", "address", v.Address(), "manifestCodeHash", m.CodeHashHex())
	httpSrv := &http.Server{Addr: *listenAddr, Handler: validator.Handler(v), ReadHeaderTimeout: 5 * time.Second}
	if err := httpSrv.ListenAndServe(); err != nil {
		logger.Error("validator API server exited", "error", err)
		os.Exit(1)
	}
}

func decodeHex32(s string) ([32]byte, error) {
	var out [32]byte
	s = strings.TrimPrefix(s, "0x")
	b, err := hex.DecodeString(s)
	if err != nil {
		return out, err
	}
	if len(b) != 32 {
		return out, fmt.Errorf("expected 32 bytes, got %d", len(b))
	}
	copy(out[:], b)
	return out, nil
}

func decodeAddress(s string) [20]byte {
	var out [20]byte
	s = strings.TrimPrefix(s, "0x")
	b, err := hex.DecodeString(s)
	if err != nil || len(b) != 20 {
		return out
	}
	copy(out[:], b)
	return out
}

func bridgeIDToUint64(s string) uint64 {
	s = strings.TrimPrefix(s, "0x")
	if s == "" {
		return 0
	}
	b, err := hex.DecodeString(s)
	if err != nil {
		return 0
	}
	var v uint64
	for _, c := range b {
		v = v<<8 | uint64(c)
	}
	return v
}
