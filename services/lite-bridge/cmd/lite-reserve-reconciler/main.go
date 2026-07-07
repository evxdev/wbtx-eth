// Command lite-reserve-reconciler is X-3's cross-chain reserve reconciler
// (docs/specs/wbtx-two-product-reserve-reconciliation-SPEC.md): the standing
// service that independently re-verifies native/Ethereum-wrapper wBTX
// disjointness and solvency, halting QuorumReserveGate (mints stop) on any
// violation and publishing a signed, replayable round report.
//
// HONEST LIMIT: nothing FORCES this daemon to run -- the cross-chain
// binding is operational, not on-chain-enforced. Deploy it as an always-on,
// alerted service (see PRODUCTION-GO-LIVE-CHECKLIST.md), not a one-off check.
package main

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	secp256k1 "github.com/decred/dcrd/dcrec/secp256k1/v4"

	"github.com/evx/eth-wbtx-lite-bridge/internal/btxrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/ethrpc"
	"github.com/evx/eth-wbtx-lite-bridge/internal/manifest"
	"github.com/evx/eth-wbtx-lite-bridge/internal/reconciler"
	"github.com/evx/eth-wbtx-lite-bridge/internal/svc"
)

func main() {
	manifestPath := flag.String("manifest", "", "path to the lite bridge deployment manifest (TOML) -- supplies btx.*, ethereum.rpc_url, bridge.reserve_gate, bridge.token")
	manifestCodeHash := flag.String("manifest-codehash", "", "expected manifest codehash (0x-prefixed hex); refuses to start on mismatch (P0-15)")

	evxRPCURL := flag.String("evx-rpc-url", "", "EVX chain JSON-RPC endpoint (hosts WBTXCustodyCensus + the native custody contracts)")
	census := flag.String("census", "", "WBTXCustodyCensus contract address (EVX chain)")
	nativeBTXVault := flag.String("native-btx-vault", "", "NativeBTXVault contract address (EVX chain) -- optional, enumerates Babylon staking roots via CommitmentRegistered logs")
	nativeBTXVaultFromBlock := flag.Uint64("native-btx-vault-from-block", 0, "eth_getLogs lower bound for NativeBTXVault.CommitmentRegistered (residual: full rescan each round, see package doc)")
	vaultBTXMinter := flag.String("vault-btx-minter", "", "VaultBTXMinter contract address (EVX chain) -- optional")
	btxDepositVerifier := flag.String("btx-deposit-verifier", "", "BTXDepositVerifier contract address (EVX chain) -- optional")

	ethWrapperVaultAddress := flag.String("eth-wrapper-vault-address", "", "BTX address the Ethereum-wrapper custodies (defaults to the manifest's btx.vault_address -- the SAME value reservereporter uses)")

	from := flag.String("from", "", "unlocked sender address for QuorumReserveGate.halt() on a violation (must hold HALTER_ROLE)")
	keyFile := flag.String("key-file", "", "optional: path to a file containing a raw 32-byte secp256k1 private key (hex) to SIGN each round report; omit for unsigned reports")
	reportOut := flag.String("report-out", "", "optional: file path to write each round's JSON RoundReport to (overwritten each round)")

	pollInterval := flag.Duration("poll-interval", 10*time.Minute, "delay between reconciliation rounds")
	maxIterations := flag.Int("max-iterations", 0, "stop after this many rounds (0 = run forever)")
	pinMismatchDebounceRounds := flag.Int("pin-mismatch-debounce-rounds", 0, "consecutive rounds a PIN_MISMATCH must persist before halt() is called (0 = use the package default; DOUBLE_PLEDGE/DEFICIT always halt immediately, never debounced)")
	flag.Parse()

	if *manifestPath == "" || *manifestCodeHash == "" || *evxRPCURL == "" || *census == "" || *from == "" {
		fmt.Fprintln(os.Stderr, "lite-reserve-reconciler: --manifest, --manifest-codehash, --evx-rpc-url, --census and --from are required")
		os.Exit(2)
	}

	m, err := manifest.LoadAndVerify(*manifestPath, *manifestCodeHash)
	if err != nil {
		fmt.Fprintln(os.Stderr, "lite-reserve-reconciler:", err)
		os.Exit(1)
	}
	logger := svc.NewLogger(m.Ops.LogFormat)
	metrics := svc.NewMetrics()

	vaultAddr := *ethWrapperVaultAddress
	if vaultAddr == "" {
		vaultAddr = m.BTX.VaultAddress
	}

	var signer *secp256k1.PrivateKey
	if *keyFile != "" {
		keyHex, err := os.ReadFile(*keyFile)
		if err != nil {
			logger.Error("read key file", "error", err)
			os.Exit(1)
		}
		keyBytes, err := hex.DecodeString(strings.TrimSpace(string(keyHex)))
		if err != nil || len(keyBytes) != 32 {
			logger.Error("key file must contain exactly 64 hex chars (32 bytes)")
			os.Exit(1)
		}
		signer = secp256k1.PrivKeyFromBytes(keyBytes)
	} else {
		logger.Info("lite-reserve-reconciler: no --key-file supplied; round reports will be UNSIGNED")
	}

	btxRPC := btxrpc.New(m.BTX.RPCURL, m.BTX.RPCUser, m.BTX.RPCPassword)
	evxRPC := ethrpc.NewHTTPClient(*evxRPCURL)
	ethRPC := ethrpc.NewHTTPClient(m.Ethereum.RPCURL)

	rc := reconciler.New(evxRPC, ethRPC, btxRPC, reconciler.Config{
		Census:                    *census,
		NativeBTXVault:            *nativeBTXVault,
		VaultBTXMinter:            *vaultBTXMinter,
		BTXDepositVerifier:        *btxDepositVerifier,
		NativeBTXVaultFromBlock:   *nativeBTXVaultFromBlock,
		ReserveGate:               m.Bridge.ReserveGate,
		Token:                     m.Bridge.Token,
		EthWrapperVaultAddress:    vaultAddr,
		From:                      *from,
		PinMismatchDebounceRounds: *pinMismatchDebounceRounds,
	}, signer, nil) // reconciler's own internal log lines use the stdlib default logger (mirrors lite-reserve-reporter's convention); this daemon's OWN status lines below use the structured `logger`.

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

	logger.Info("lite-reserve-reconciler starting", "census", *census, "reserveGate", m.Bridge.ReserveGate, "ethWrapperVault", vaultAddr, "manifestCodeHash", m.CodeHashHex())

	iterations := 0
	for {
		select {
		case <-ctx.Done():
			logger.Info("lite-reserve-reconciler stopping (signal)")
			return
		default:
		}

		report, err := rc.Reconcile(ctx)
		if err != nil {
			lastErr = err
			metrics.IncCounter("reconcile_errors_total")
			logger.Error("reconcile round failed", "error", err)
		} else {
			lastErr = nil
			metrics.IncCounter("reconcile_rounds_total")
			if report.Verdict == "OK" {
				logger.Info("reconcile round OK", "nativeCustodySat", report.NativeCustodySat, "ethWrapperCustodySat", report.EthWrapperCustodySat)
			} else {
				metrics.IncCounter("reconcile_violations_total")
				logger.Error("reconcile round VIOLATION", "verdict", report.Verdict, "violations", report.Violations, "halted", report.Halted)
			}
			if *reportOut != "" {
				if werr := writeReport(*reportOut, report); werr != nil {
					logger.Error("write report", "error", werr)
				}
			}
		}

		iterations++
		if *maxIterations > 0 && iterations >= *maxIterations {
			fmt.Printf("ok: lite-reserve-reconciler completed %d rounds\n", iterations)
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(*pollInterval):
		}
	}
}

// writeReport atomically overwrites path with report's JSON encoding
// (write-to-temp-then-rename, so a concurrent reader never observes a
// partially-written file).
func writeReport(path string, report reconciler.RoundReport) error {
	body, err := json.MarshalIndent(report, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal report: %w", err)
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, body, 0o644); err != nil {
		return fmt.Errorf("write temp report: %w", err)
	}
	if err := os.Rename(tmp, path); err != nil {
		return fmt.Errorf("rename report into place: %w", err)
	}
	return nil
}
