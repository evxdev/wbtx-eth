// Command settlement-indexer is B11 (coordinator-added scope, v1 lifecycle
// indexing only -- upfront-funded + EIP-2612 permit modes; NO BTX-origin
// logic, which is deferred to v2): watches WBTXSettlement's
// AgreementCreated/Funded/Filled/Cancelled/Refunded events, maintains
// agreement state, and serves status lookups.
package main

import (
	"context"
	"flag"
	"fmt"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/evx/eth-wbtx-lite-bridge/internal/ethrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/manifest"
	"github.com/evx/eth-wbtx-lite-bridge/internal/settlementindexer"
	"github.com/evx/eth-wbtx-lite-bridge/internal/store"
	"github.com/evx/eth-wbtx-lite-bridge/internal/svc"
)

func main() {
	manifestPath := flag.String("manifest", "", "path to the lite bridge deployment manifest (TOML)")
	manifestCodeHash := flag.String("manifest-codehash", "", "expected manifest codehash (0x-prefixed hex); refuses to start on mismatch (P0-15)")
	agreementsPath := flag.String("agreements", "", "durable agreement-state store file path")
	cursorPath := flag.String("cursor", "", "durable Ethereum scan cursor file path")
	listenAddr := flag.String("listen", "127.0.0.1:8096", "HTTP API listen address")
	pollInterval := flag.Duration("poll-interval", 15*time.Second, "delay between log scans")
	maxIterations := flag.Int("max-iterations", 0, "stop after this many polls (0 = run forever)")
	flag.Parse()

	if *manifestPath == "" || *manifestCodeHash == "" || *agreementsPath == "" || *cursorPath == "" {
		fmt.Fprintln(os.Stderr, "settlement-indexer: --manifest, --manifest-codehash, --agreements and --cursor are required")
		os.Exit(2)
	}
	m, err := manifest.LoadAndVerify(*manifestPath, *manifestCodeHash)
	if err != nil {
		fmt.Fprintln(os.Stderr, "settlement-indexer:", err)
		os.Exit(1)
	}
	if !m.Settlement.Enabled || m.Settlement.Contract == "" {
		fmt.Fprintln(os.Stderr, "settlement-indexer: manifest settlement.enabled=false or settlement.contract unset; nothing to index")
		os.Exit(2)
	}

	logger := svc.NewLogger(m.Ops.LogFormat)
	metrics := svc.NewMetrics()

	st, err := settlementindexer.NewStore(*agreementsPath)
	if err != nil {
		logger.Error("open agreement store", "error", err)
		os.Exit(1)
	}
	cursor := store.NewCursorStore(*cursorPath)
	rpc := ethrpc.NewHTTPClient(m.Ethereum.RPCURL)
	idx := settlementindexer.New(rpc, settlementindexer.Config{
		SettlementAddress: m.Settlement.Contract, MinConfirmations: m.Ethereum.MinConfirmations,
	}, st, cursor, nil)

	if m.Ops.MetricsAddr != "" {
		srv := svc.NewServer(m.Ops.MetricsAddr, metrics, nil)
		go func() {
			if err := srv.ListenAndServe(); err != nil {
				logger.Error("metrics/healthz server exited", "error", err)
			}
		}()
	}

	httpSrv := &http.Server{Addr: *listenAddr, Handler: settlementindexer.Handler(st), ReadHeaderTimeout: 5 * time.Second}
	go func() {
		logger.Info("settlement-indexer API listening", "addr", *listenAddr)
		if err := httpSrv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			logger.Error("settlement-indexer API server exited", "error", err)
		}
	}()

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	logger.Info("settlement-indexer starting", "contract", m.Settlement.Contract, "manifestCodeHash", m.CodeHashHex())

	iterations := 0
	for {
		select {
		case <-ctx.Done():
			logger.Info("settlement-indexer stopping (signal)")
			_ = httpSrv.Close()
			return
		default:
		}
		applied, err := idx.PollOnce(ctx)
		if err != nil {
			metrics.IncCounter("poll_errors_total")
			logger.Error("poll failed", "error", err)
		} else if applied > 0 {
			metrics.AddCounter("events_applied_total", uint64(applied))
			logger.Info("applied events", "count", applied)
		}

		iterations++
		if *maxIterations > 0 && iterations >= *maxIterations {
			fmt.Printf("ok: settlement-indexer completed %d poll iterations\n", iterations)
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
