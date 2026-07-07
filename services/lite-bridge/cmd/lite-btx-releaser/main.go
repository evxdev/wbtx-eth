// Command lite-btx-releaser is B4 of the wBTX lite bridge backend
// (ARCHITECTURE.md B4, LITE-STANDALONE-BRIDGE-SPEC.md §7.6/§11.3): consumes
// payout jobs from B3 (store.RedeemJobStore), revalidates redeem state
// on-chain immediately before spending BTX, and broadcasts a BTX payout to
// the job's exact P2MR destination -- with a durable, crash-safe,
// no-double-pay ledger (internal/releaser / store.ReleaseStore).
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
	"github.com/evx/eth-wbtx-lite-bridge/internal/ethrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/manifest"
	"github.com/evx/eth-wbtx-lite-bridge/internal/releaser"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
	"github.com/evx/eth-wbtx-lite-bridge/internal/svc"
)

func main() {
	manifestPath := flag.String("manifest", "", "path to the lite bridge deployment manifest (TOML)")
	manifestCodeHash := flag.String("manifest-codehash", "", "expected manifest codehash (0x-prefixed hex); refuses to start on mismatch (P0-15)")
	jobsPath := flag.String("jobs", "", "durable redeem-job store file path (shared with lite-redeem-watcher)")
	releasedPath := flag.String("released", "", "durable no-double-pay release ledger file path")
	maxReleaseSat := flag.Uint64("max-release-sat", 100_000_000, "per-release satoshi cap")
	refundGraceSeconds := flag.Uint64("refund-grace-seconds", 3600, "abort a release within this many seconds of the redeem's on-chain refund window opening (B-15)")
	pollInterval := flag.Duration("poll-interval", 15*time.Second, "delay between release attempts")
	maxIterations := flag.Int("max-iterations", 0, "stop after this many polls (0 = run forever)")
	flag.Parse()

	if *manifestPath == "" || *manifestCodeHash == "" || *jobsPath == "" || *releasedPath == "" {
		fmt.Fprintln(os.Stderr, "lite-btx-releaser: --manifest, --manifest-codehash, --jobs and --released are required")
		os.Exit(2)
	}

	m, err := manifest.LoadAndVerify(*manifestPath, *manifestCodeHash)
	if err != nil {
		fmt.Fprintln(os.Stderr, "lite-btx-releaser:", err)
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

	ethRPC := ethrpc.NewHTTPClient(m.Ethereum.RPCURL)
	btxRPC := btxrpc.New(m.BTX.RPCURL, m.BTX.RPCUser, m.BTX.RPCPassword)

	cfg := releaser.Config{
		BridgeAddress:      m.Bridge.Bridge,
		WalletName:         m.BTX.WalletName,
		HRP:                m.BTX.HRP,
		MaxReleaseSatoshis: *maxReleaseSat,
		RefundGraceSeconds: *refundGraceSeconds,
	}
	rl := releaser.New(ethRPC, btxRPC, cfg, jobs, released, nil)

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

	logger.Info("lite-btx-releaser starting", "bridge", cfg.BridgeAddress, "wallet", cfg.WalletName, "manifestCodeHash", m.CodeHashHex())

	iterations := 0
	for {
		select {
		case <-ctx.Done():
			logger.Info("lite-btx-releaser stopping (signal)")
			return
		default:
		}
		released, err := rl.ProcessNext(ctx)
		if err != nil {
			lastErr = err
			metrics.IncCounter("release_errors_total")
			logger.Error("release attempt failed", "error", err)
		} else {
			lastErr = nil
			if released {
				metrics.IncCounter("releases_total")
			}
		}

		iterations++
		if *maxIterations > 0 && iterations >= *maxIterations {
			fmt.Printf("ok: lite-btx-releaser completed %d poll iterations\n", iterations)
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(*pollInterval):
		}
	}
}
