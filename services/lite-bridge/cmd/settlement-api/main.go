// Command settlement-api is the v1 (non-BTX-origin) part of B12
// (coordinator-added scope): an unsigned-terms builder + allowlist check +
// EIP-712 typed-data payload for WBTXSettlement's upfront-funded and
// EIP-2612-permit modes, plus a status endpoint proxying
// settlement-indexer's agreement state. It builds NOTHING for BTX-origin
// funding (deposit-instruction settlement-target / creditBtxOriginFunding)
// -- that is v2, deferred; WBTXSettlement.sol has no such entrypoint at
// all in the merged v1 contract.
package main

import (
	"flag"
	"fmt"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/evx/eth-wbtx-lite-bridge/internal/manifest"
	"github.com/evx/eth-wbtx-lite-bridge/internal/settlementapi"
	"github.com/evx/eth-wbtx-lite-bridge/internal/settlementindexer"
	"github.com/evx/eth-wbtx-lite-bridge/internal/svc"
)

// indexerStatusAdapter adapts settlementindexer.Store's concrete Get to
// settlementapi.StatusLookup's interface{} return.
type indexerStatusAdapter struct{ store *settlementindexer.Store }

func (a indexerStatusAdapter) Get(agreementID string) (interface{}, bool) {
	rec, ok := a.store.Get(agreementID)
	if !ok {
		return nil, false
	}
	return rec, true
}

func main() {
	manifestPath := flag.String("manifest", "", "path to the lite bridge deployment manifest (TOML)")
	manifestCodeHash := flag.String("manifest-codehash", "", "expected manifest codehash (0x-prefixed hex); refuses to start on mismatch (P0-15)")
	counterAssetMap := flag.String("counter-asset-map", "", "comma-separated SYMBOL=address pairs (e.g. USDC=0xabc...,USDT=0xdef...,WBTC=0x123...); ETH is always implicitly allowed at address(0)")
	agreementsPath := flag.String("agreements", "", "optional: settlement-indexer's agreement store file path, to enable the status endpoint (read-only, shared with settlement-indexer)")
	listenAddr := flag.String("listen", "127.0.0.1:8097", "HTTP API listen address")
	flag.Parse()

	if *manifestPath == "" || *manifestCodeHash == "" {
		fmt.Fprintln(os.Stderr, "settlement-api: --manifest and --manifest-codehash are required")
		os.Exit(2)
	}
	m, err := manifest.LoadAndVerify(*manifestPath, *manifestCodeHash)
	if err != nil {
		fmt.Fprintln(os.Stderr, "settlement-api:", err)
		os.Exit(1)
	}
	if !m.Settlement.Enabled || m.Settlement.Contract == "" {
		fmt.Fprintln(os.Stderr, "settlement-api: manifest settlement.enabled=false or settlement.contract unset")
		os.Exit(2)
	}

	logger := svc.NewLogger(m.Ops.LogFormat)
	metrics := svc.NewMetrics()

	symbolMap := map[string]string{"ETH": ""}
	if *counterAssetMap != "" {
		for _, pair := range strings.Split(*counterAssetMap, ",") {
			kv := strings.SplitN(pair, "=", 2)
			if len(kv) != 2 {
				logger.Error("malformed --counter-asset-map entry (want SYMBOL=address)", "entry", pair)
				os.Exit(2)
			}
			symbolMap[strings.ToUpper(kv[0])] = kv[1]
		}
	}
	allowlist := settlementapi.NewAllowlist(symbolMap)

	cfg := settlementapi.Config{ChainID: m.Chains.EthereumChainID, SettlementContract: m.Settlement.Contract, Allowlist: allowlist}
	if *agreementsPath != "" {
		st, err := settlementindexer.NewStore(*agreementsPath)
		if err != nil {
			logger.Error("open agreement store", "error", err)
			os.Exit(1)
		}
		cfg.Status = indexerStatusAdapter{store: st}
	}

	if m.Ops.MetricsAddr != "" {
		srv := svc.NewServer(m.Ops.MetricsAddr, metrics, nil)
		go func() {
			if err := srv.ListenAndServe(); err != nil {
				logger.Error("metrics/healthz server exited", "error", err)
			}
		}()
	}

	logger.Info("settlement-api starting", "contract", m.Settlement.Contract, "listen", *listenAddr, "manifestCodeHash", m.CodeHashHex())
	httpSrv := &http.Server{Addr: *listenAddr, Handler: settlementapi.Handler(cfg), ReadHeaderTimeout: 5 * time.Second}
	if err := httpSrv.ListenAndServe(); err != nil {
		logger.Error("settlement-api server exited", "error", err)
		os.Exit(1)
	}
}
