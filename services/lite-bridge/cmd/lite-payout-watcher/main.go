// Command lite-payout-watcher is B5 of the wBTX lite bridge backend
// (ARCHITECTURE.md B5, LITE-STANDALONE-BRIDGE-SPEC.md §7.7): confirms BTX
// payouts B4 (lite-btx-releaser) broadcast, verifies the on-chain output
// script+amount against the redeem's expected destination, and emits
// canonical payout objects for validator checkpointing.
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
	"github.com/evx/eth-wbtx-lite-bridge/internal/manifest"
	"github.com/evx/eth-wbtx-lite-bridge/internal/payoutwatcher"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
	"github.com/evx/eth-wbtx-lite-bridge/internal/svc"
)

func main() {
	manifestPath := flag.String("manifest", "", "path to the lite bridge deployment manifest (TOML)")
	manifestCodeHash := flag.String("manifest-codehash", "", "expected manifest codehash (0x-prefixed hex); refuses to start on mismatch (P0-15)")
	jobsPath := flag.String("jobs", "", "durable redeem-job store file path (shared with lite-redeem-watcher/lite-btx-releaser)")
	releasedPath := flag.String("released", "", "durable release ledger file path (shared with lite-btx-releaser)")
	outboxPath := flag.String("outbox", "", "durable payout-object outbox file path")
	pollInterval := flag.Duration("poll-interval", 15*time.Second, "delay between confirmation checks")
	maxIterations := flag.Int("max-iterations", 0, "stop after this many polls (0 = run forever)")
	flag.Parse()

	if *manifestPath == "" || *manifestCodeHash == "" || *jobsPath == "" || *releasedPath == "" || *outboxPath == "" {
		fmt.Fprintln(os.Stderr, "lite-payout-watcher: --manifest, --manifest-codehash, --jobs, --released and --outbox are required")
		os.Exit(2)
	}

	m, err := manifest.LoadAndVerify(*manifestPath, *manifestCodeHash)
	if err != nil {
		fmt.Fprintln(os.Stderr, "lite-payout-watcher:", err)
		os.Exit(1)
	}

	logger := svc.NewLogger(m.Ops.LogFormat)
	metrics := svc.NewMetrics()

	jobs, err := store.NewRedeemJobStore(*jobsPath)
	if err != nil {
		logger.Error("open redeem-job store", "error", err)
		os.Exit(1)
	}
	released, err := store.NewReleaseStore(*releasedPath)
	if err != nil {
		logger.Error("open release ledger", "error", err)
		os.Exit(1)
	}
	outbox, err := store.NewOutbox(*outboxPath)
	if err != nil {
		logger.Error("open payout outbox", "error", err)
		os.Exit(1)
	}
	rpc := btxrpc.New(m.BTX.RPCURL, m.BTX.RPCUser, m.BTX.RPCPassword)

	w := payoutwatcher.New(rpc, payoutwatcher.Config{MinConfirmations: m.BTX.PayoutMinConfirmations}, jobs, released, outbox, nil)

	var lastErr error
	if m.Ops.MetricsAddr != "" {
		srv := svc.NewServer(m.Ops.MetricsAddr, metrics, func() error { return lastErr })
		go func() {
			if err := srv.ListenAndServe(); err != nil {
				logger.Error("metrics/healthz server exited", "error", err)
			}
		}()
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	logger.Info("lite-payout-watcher starting", "minConfirmations", m.BTX.PayoutMinConfirmations, "manifestCodeHash", m.CodeHashHex())

	iterations := 0
	for {
		select {
		case <-ctx.Done():
			logger.Info("lite-payout-watcher stopping (signal)")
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
				metrics.AddCounter("payouts_emitted_total", uint64(emitted))
				logger.Info("emitted payouts", "count", emitted)
			}
		}

		iterations++
		if *maxIterations > 0 && iterations >= *maxIterations {
			fmt.Printf("ok: lite-payout-watcher completed %d poll iterations\n", iterations)
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(*pollInterval):
		}
	}
}
