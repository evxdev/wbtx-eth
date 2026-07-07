// Command lite-aggregator is B6 of the wBTX lite bridge backend
// (ARCHITECTURE.md B6, LITE-STANDALONE-BRIDGE-SPEC.md §7.9/§11.5/§12.4):
// ingests finalized deposit/payout objects from the watchers, builds
// canonical Merkle batches via pkg/proof.BuildBatch, collects validator
// quorum signatures, and serves proof lookups + full checkpoint records.
package main

import (
	"context"
	"encoding/hex"
	"flag"
	"fmt"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/evx/eth-wbtx-lite-bridge/internal/aggregator"
	"github.com/evx/eth-wbtx-lite-bridge/internal/manifest"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
	"github.com/evx/eth-wbtx-lite-bridge/internal/svc"
	"github.com/evx/eth-wbtx-proof-producer/pkg/proof"
)

func main() {
	manifestPath := flag.String("manifest", "", "path to the lite bridge deployment manifest (TOML)")
	manifestCodeHash := flag.String("manifest-codehash", "", "expected manifest codehash (0x-prefixed hex); refuses to start on mismatch (P0-15)")
	pendingPath := flag.String("pending", "", "durable pending-object store file path")
	checkpointsPath := flag.String("checkpoints", "", "durable checkpoint store file path")
	validatorURLs := flag.String("validator-urls", "", "comma-separated validator daemon base URLs (each address=url, e.g. 0xAbc=http://host:port)")
	listenAddr := flag.String("listen", "127.0.0.1:8090", "HTTP API listen address")
	pollInterval := flag.Duration("poll-interval", 10*time.Second, "delay between checkpoint-build attempts")
	maxIterations := flag.Int("max-iterations", 0, "stop after this many attempts (0 = run forever)")
	flag.Parse()

	if *manifestPath == "" || *manifestCodeHash == "" || *pendingPath == "" || *checkpointsPath == "" {
		fmt.Fprintln(os.Stderr, "lite-aggregator: --manifest, --manifest-codehash, --pending and --checkpoints are required")
		os.Exit(2)
	}

	m, err := manifest.LoadAndVerify(*manifestPath, *manifestCodeHash)
	if err != nil {
		fmt.Fprintln(os.Stderr, "lite-aggregator:", err)
		os.Exit(1)
	}
	logger := svc.NewLogger(m.Ops.LogFormat)
	metrics := svc.NewMetrics()

	pending, err := store.NewOutbox(*pendingPath)
	if err != nil {
		logger.Error("open pending store", "error", err)
		os.Exit(1)
	}
	checkpoints, err := aggregator.NewCheckpointStore(*checkpointsPath)
	if err != nil {
		logger.Error("open checkpoint store", "error", err)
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

	var validators []aggregator.Signer
	if *validatorURLs != "" {
		for _, pair := range strings.Split(*validatorURLs, ",") {
			kv := strings.SplitN(pair, "=", 2)
			if len(kv) != 2 {
				logger.Error("malformed --validator-urls entry (want addr=url)", "entry", pair)
				os.Exit(2)
			}
			validators = append(validators, aggregator.NewHTTPSigner(kv[0], kv[1]))
		}
	}
	threshold := int(m.Validators.Threshold)

	a := aggregator.New(aggregator.Config{Domain: domain, Threshold: threshold, Validators: validators}, pending, checkpoints, nil)

	if m.Ops.MetricsAddr != "" {
		srv := svc.NewServer(m.Ops.MetricsAddr, metrics, nil)
		go func() {
			if err := srv.ListenAndServe(); err != nil {
				logger.Error("metrics/healthz server exited", "error", err)
			}
		}()
	}

	httpSrv := &http.Server{Addr: *listenAddr, Handler: aggregator.Handler(a), ReadHeaderTimeout: 5 * time.Second}
	go func() {
		logger.Info("lite-aggregator API listening", "addr", *listenAddr)
		if err := httpSrv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			logger.Error("aggregator API server exited", "error", err)
		}
	}()

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	logger.Info("lite-aggregator starting", "threshold", threshold, "validators", len(validators), "manifestCodeHash", m.CodeHashHex())

	iterations := 0
	for {
		select {
		case <-ctx.Done():
			logger.Info("lite-aggregator stopping (signal)")
			_ = httpSrv.Close()
			return
		default:
		}
		rec, ok, err := a.BuildAndSignNextCheckpoint(ctx)
		if err != nil {
			metrics.IncCounter("checkpoint_errors_total")
			logger.Error("checkpoint build failed", "error", err)
		} else if ok {
			metrics.IncCounter("checkpoints_published_total")
			logger.Info("published checkpoint", "height", rec.CheckpointHeight, "objects", len(rec.Objects))
		}

		iterations++
		if *maxIterations > 0 && iterations >= *maxIterations {
			fmt.Printf("ok: lite-aggregator completed %d attempts\n", iterations)
			_ = httpSrv.Close()
			return
		}
		select {
		case <-ctx.Done():
			_ = httpSrv.Close()
			return
		case <-time.After(*pollInterval):
		}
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

// bridgeIDToUint64 parses the manifest's bridge_id (a hex string, per
// LITE-SPEC §15) as a uint64 -- the same field width
// pkg/proof.ProofDomain.BridgeID uses.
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
