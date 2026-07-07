// Command lite-btx-watcher is B2 of the wBTX lite bridge backend
// (ARCHITECTURE.md B2, LITE-STANDALONE-BRIDGE-SPEC.md §7.4/§11.1): it
// observes the BTX bridge vault, parses the canonical deposit memo, waits
// confirmations, and durably emits exactly one canonical deposit object per
// confirmed source outpoint (internal/depositwatcher). It refuses to start
// on a manifest/codehash mismatch (P0-15) and exposes structured JSON logs,
// /healthz, and /metrics (internal/svc) like every other lite-bridge
// daemon.
package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/evx/eth-wbtx-lite-bridge/internal/btxrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/depositwatcher"
	"github.com/evx/eth-wbtx-lite-bridge/internal/manifest"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
	"github.com/evx/eth-wbtx-lite-bridge/internal/svc"
)

func main() {
	manifestPath := flag.String("manifest", "", "path to the lite bridge deployment manifest (TOML)")
	manifestCodeHash := flag.String("manifest-codehash", "", "expected manifest codehash (0x-prefixed hex); refuses to start on mismatch (P0-15)")
	outboxPath := flag.String("outbox", "", "durable deposit-object outbox file path")
	cursorPath := flag.String("cursor", "", "durable BTX scan cursor file path")
	destChainID := flag.Uint64("destination-chain-id", 0, "Ethereum destination chain id memos must carry (0 = read from manifest ethereum_chain_id)")
	dustSat := flag.Uint64("dust-sat", 10000, "reject deposits at or below this satoshi amount")
	pollInterval := flag.Duration("poll-interval", 15*time.Second, "delay between vault scans")
	maxIterations := flag.Int("max-iterations", 0, "stop after this many polls (0 = run forever)")
	flag.Parse()

	if *manifestPath == "" || *manifestCodeHash == "" || *outboxPath == "" || *cursorPath == "" {
		fmt.Fprintln(os.Stderr, "lite-btx-watcher: --manifest, --manifest-codehash, --outbox and --cursor are required")
		os.Exit(2)
	}

	m, err := manifest.LoadAndVerify(*manifestPath, *manifestCodeHash)
	if err != nil {
		fmt.Fprintln(os.Stderr, "lite-btx-watcher:", err)
		os.Exit(1)
	}

	logger := svc.NewLogger(m.Ops.LogFormat)
	metrics := svc.NewMetrics()

	outbox, err := store.NewOutbox(*outboxPath)
	if err != nil {
		logger.Error("open outbox", "error", err)
		os.Exit(1)
	}
	cursor := store.NewCursorStore(*cursorPath)
	rpc := btxrpc.New(m.BTX.RPCURL, m.BTX.RPCUser, m.BTX.RPCPassword)

	destChain := *destChainID
	if destChain == 0 {
		destChain = m.Chains.EthereumChainID
	}
	cfg := depositwatcher.Config{
		VaultAddress:       m.BTX.VaultAddress,
		SourceChainID:      m.Chains.BtxChainID,
		DestinationChainID: destChain,
		MinConfirmations:   m.BTX.MinConfirmations,
		DustSat:            *dustSat,
	}
	w := depositwatcher.New(rpc, cfg, outbox, cursor, nil)

	var lastErr error
	healthCheck := func() error { return lastErr }
	if m.Ops.MetricsAddr != "" {
		srv := svc.NewServer(m.Ops.MetricsAddr, metrics, healthCheck)
		go func() {
			if err := srv.ListenAndServe(); err != nil {
				logger.Error("metrics/healthz server exited", "error", err)
			}
		}()
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	logger.Info("lite-btx-watcher starting",
		"vault", cfg.VaultAddress, "sourceChainId", cfg.SourceChainID, "destinationChainId", cfg.DestinationChainID,
		"minConfirmations", cfg.MinConfirmations, "manifestCodeHash", m.CodeHashHex())

	iterations := 0
	for {
		select {
		case <-ctx.Done():
			logger.Info("lite-btx-watcher stopping (signal)")
			return
		default:
		}
		emitted, err := w.PollOnce(ctx)
		if err != nil {
			lastErr = err
			metrics.IncCounter("poll_errors_total")
			logger.Error("poll failed", "error", err)
		} else {
			lastErr = nil
			if emitted > 0 {
				metrics.AddCounter("deposits_emitted_total", uint64(emitted))
				logger.Info("emitted deposits", "count", emitted)
			}
		}
		metrics.SetGauge("outbox_size", int64(len(outbox.All())))

		iterations++
		if *maxIterations > 0 && iterations >= *maxIterations {
			fmt.Printf("ok: lite-btx-watcher completed %d poll iterations\n", iterations)
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(*pollInterval):
		}
	}
}
