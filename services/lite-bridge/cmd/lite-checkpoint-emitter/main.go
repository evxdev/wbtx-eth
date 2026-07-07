// Command lite-checkpoint-emitter is B8 of the wBTX lite bridge backend
// (ARCHITECTURE.md B8, LITE-STANDALONE-BRIDGE-SPEC.md §7.10/§11.6): reads
// signed checkpoints the aggregator (B6) publishes and submits them to
// EVXValidatorLightClient.submitCheckpoint, advancing its cursor only after
// Ethereum confirms (submit-then-commit, B-10).
package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/evx/eth-wbtx-lite-bridge/internal/emitter"
	"github.com/evx/eth-wbtx-lite-bridge/internal/ethrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/manifest"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
	"github.com/evx/eth-wbtx-lite-bridge/internal/svc"
	"github.com/evx/eth-wbtx-proof-producer/pkg/feed"
)

func main() {
	manifestPath := flag.String("manifest", "", "path to the lite bridge deployment manifest (TOML)")
	manifestCodeHash := flag.String("manifest-codehash", "", "expected manifest codehash (0x-prefixed hex); refuses to start on mismatch (P0-15)")
	aggregatorURL := flag.String("aggregator-url", "", "checkpoint aggregator base URL")
	from := flag.String("from", "", "unlocked sender address (e.g. an Anvil dev account)")
	cursorPath := flag.String("cursor", "", "durable checkpoint-submission cursor file path")
	pollInterval := flag.Duration("poll-interval", 10*time.Second, "delay between submission attempts")
	maxIterations := flag.Int("max-iterations", 0, "stop after this many attempts (0 = run forever)")
	flag.Parse()

	if *manifestPath == "" || *manifestCodeHash == "" || *aggregatorURL == "" || *from == "" || *cursorPath == "" {
		fmt.Fprintln(os.Stderr, "lite-checkpoint-emitter: --manifest, --manifest-codehash, --aggregator-url, --from and --cursor are required")
		os.Exit(2)
	}

	m, err := manifest.LoadAndVerify(*manifestPath, *manifestCodeHash)
	if err != nil {
		fmt.Fprintln(os.Stderr, "lite-checkpoint-emitter:", err)
		os.Exit(1)
	}
	logger := svc.NewLogger(m.Ops.LogFormat)
	metrics := svc.NewMetrics()

	eth := ethrpc.NewHTTPClient(m.Ethereum.RPCURL)
	aggClient := feed.NewAggregatorClient(*aggregatorURL)
	cursor := store.NewCursorStore(*cursorPath)
	e := emitter.New(eth, aggClient, emitter.Config{LightClientAddress: m.Bridge.LightClient, From: *from}, cursor, nil)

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

	logger.Info("lite-checkpoint-emitter starting", "lightClient", m.Bridge.LightClient, "manifestCodeHash", m.CodeHashHex())

	iterations := 0
	for {
		select {
		case <-ctx.Done():
			logger.Info("lite-checkpoint-emitter stopping (signal)")
			return
		default:
		}
		submitted, err := e.ProcessNext(ctx)
		if err != nil {
			lastErr = err
			metrics.IncCounter("submit_errors_total")
			logger.Error("submission attempt failed", "error", err)
		} else {
			lastErr = nil
			if submitted {
				metrics.IncCounter("checkpoints_submitted_total")
			}
		}

		iterations++
		if *maxIterations > 0 && iterations >= *maxIterations {
			fmt.Printf("ok: lite-checkpoint-emitter completed %d attempts\n", iterations)
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(*pollInterval):
		}
	}
}
