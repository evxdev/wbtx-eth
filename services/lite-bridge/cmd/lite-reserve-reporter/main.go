// Command lite-reserve-reporter is B10 of the wBTX lite bridge backend
// (ARCHITECTURE.md B10, LITE-STANDALONE-BRIDGE-SPEC.md §7.12/§11.8):
// reports the BTX reserve's wei-scale backing figure (spec correction #5)
// to QuorumReserveGate, alerting on deficit/staleness while always
// reporting the honest figure (the gate's own isHealthy is the
// enforcement point, not this reporter).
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
	"github.com/evx/eth-wbtx-lite-bridge/internal/reservereporter"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
	"github.com/evx/eth-wbtx-lite-bridge/internal/svc"
)

func main() {
	manifestPath := flag.String("manifest", "", "path to the lite bridge deployment manifest (TOML)")
	manifestCodeHash := flag.String("manifest-codehash", "", "expected manifest codehash (0x-prefixed hex); refuses to start on mismatch (P0-15)")
	from := flag.String("from", "", "unlocked reporter sender address")
	jobsPath := flag.String("jobs", "", "optional: redeem-job store file path (shared with lite-redeem-watcher), for accurate pendingRedeemSat")
	releasedPath := flag.String("released", "", "optional: release ledger file path (shared with lite-btx-releaser)")
	pollInterval := flag.Duration("poll-interval", 5*time.Minute, "delay between reserve reports")
	maxIterations := flag.Int("max-iterations", 0, "stop after this many reports (0 = run forever)")
	flag.Parse()

	if *manifestPath == "" || *manifestCodeHash == "" || *from == "" {
		fmt.Fprintln(os.Stderr, "lite-reserve-reporter: --manifest, --manifest-codehash and --from are required")
		os.Exit(2)
	}

	m, err := manifest.LoadAndVerify(*manifestPath, *manifestCodeHash)
	if err != nil {
		fmt.Fprintln(os.Stderr, "lite-reserve-reporter:", err)
		os.Exit(1)
	}
	logger := svc.NewLogger(m.Ops.LogFormat)
	metrics := svc.NewMetrics()

	btxRPC := btxrpc.New(m.BTX.RPCURL, m.BTX.RPCUser, m.BTX.RPCPassword)
	ethRPC := ethrpc.NewHTTPClient(m.Ethereum.RPCURL)

	var jobs *store.RedeemJobStore
	var rel *store.ReleaseStore
	if *jobsPath != "" && *releasedPath != "" {
		jobs, err = store.NewRedeemJobStore(*jobsPath)
		if err != nil {
			logger.Error("open redeem-job store", "error", err)
			os.Exit(1)
		}
		rel, err = store.NewReleaseStore(*releasedPath)
		if err != nil {
			logger.Error("open release ledger", "error", err)
			os.Exit(1)
		}
	}

	r := reservereporter.New(btxRPC, ethRPC, reservereporter.Config{
		VaultAddress: m.BTX.VaultAddress,
		TokenAddress: m.Bridge.Token,
		ReserveGate:  m.Bridge.ReserveGate,
		From:         *from,
	}, jobs, rel, nil)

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

	logger.Info("lite-reserve-reporter starting", "vault", m.BTX.VaultAddress, "gate", m.Bridge.ReserveGate, "manifestCodeHash", m.CodeHashHex())

	iterations := 0
	for {
		select {
		case <-ctx.Done():
			logger.Info("lite-reserve-reporter stopping (signal)")
			return
		default:
		}
		backing, deficit, err := r.ReportOnce(ctx)
		if err != nil {
			lastErr = err
			metrics.IncCounter("report_errors_total")
			logger.Error("report failed", "error", err)
		} else {
			lastErr = nil
			metrics.IncCounter("reports_total")
			if deficit {
				metrics.IncCounter("deficit_alerts_total")
			}
			logger.Info("reported reserve", "availableBackingWei", backing.String(), "deficit", deficit)
		}

		iterations++
		if *maxIterations > 0 && iterations >= *maxIterations {
			fmt.Printf("ok: lite-reserve-reporter completed %d reports\n", iterations)
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(*pollInterval):
		}
	}
}
