// Command lite-redeem-watcher is B3 of the wBTX lite bridge backend
// (ARCHITECTURE.md B3, LITE-STANDALONE-BRIDGE-SPEC.md §7.5/§11.2): watches
// EthereumWBTXBridge's RedeemRequested event and durably creates exactly
// one BTX payout job per redeemId, preserving the raw btxDestination P2MR
// script (LITE-SPEC §20) for B4 (lite-btx-releaser) to consume.
package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/evx/eth-wbtx-lite-bridge/internal/ethrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/manifest"
	"github.com/evx/eth-wbtx-lite-bridge/internal/redeemwatcher"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
	"github.com/evx/eth-wbtx-lite-bridge/internal/svc"
)

func main() {
	manifestPath := flag.String("manifest", "", "path to the lite bridge deployment manifest (TOML)")
	manifestCodeHash := flag.String("manifest-codehash", "", "expected manifest codehash (0x-prefixed hex); refuses to start on mismatch (P0-15)")
	jobsPath := flag.String("jobs", "", "durable redeem-job store file path")
	cursorPath := flag.String("cursor", "", "durable Ethereum scan cursor file path")
	pollInterval := flag.Duration("poll-interval", 15*time.Second, "delay between log scans")
	maxIterations := flag.Int("max-iterations", 0, "stop after this many polls (0 = run forever)")
	flag.Parse()

	if *manifestPath == "" || *manifestCodeHash == "" || *jobsPath == "" || *cursorPath == "" {
		fmt.Fprintln(os.Stderr, "lite-redeem-watcher: --manifest, --manifest-codehash, --jobs and --cursor are required")
		os.Exit(2)
	}

	m, err := manifest.LoadAndVerify(*manifestPath, *manifestCodeHash)
	if err != nil {
		fmt.Fprintln(os.Stderr, "lite-redeem-watcher:", err)
		os.Exit(1)
	}

	logger := svc.NewLogger(m.Ops.LogFormat)
	metrics := svc.NewMetrics()

	jobs, err := store.NewRedeemJobStore(*jobsPath)
	if err != nil {
		logger.Error("open redeem-job store", "error", err)
		os.Exit(1)
	}
	cursor := store.NewCursorStore(*cursorPath)
	rpc := ethrpc.NewHTTPClient(m.Ethereum.RPCURL)

	cfg := redeemwatcher.Config{
		BridgeAddress:    m.Bridge.Bridge,
		MinConfirmations: m.Ethereum.MinConfirmations,
	}
	w := redeemwatcher.New(rpc, cfg, jobs, cursor, nil)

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

	logger.Info("lite-redeem-watcher starting", "bridge", cfg.BridgeAddress, "minConfirmations", cfg.MinConfirmations,
		"manifestCodeHash", m.CodeHashHex())

	iterations := 0
	for {
		select {
		case <-ctx.Done():
			logger.Info("lite-redeem-watcher stopping (signal)")
			return
		default:
		}
		created, err := w.PollOnce(ctx)
		if err != nil {
			lastErr = err
			metrics.IncCounter("poll_errors_total")
			logger.Error("poll failed", "error", err)
		} else {
			lastErr = nil
			if created > 0 {
				metrics.AddCounter("redeem_jobs_created_total", uint64(created))
				logger.Info("created redeem jobs", "count", created)
			}
		}
		metrics.SetGauge("jobs_total", int64(len(jobs.All())))

		iterations++
		if *maxIterations > 0 && iterations >= *maxIterations {
			fmt.Printf("ok: lite-redeem-watcher completed %d poll iterations\n", iterations)
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(*pollInterval):
		}
	}
}
