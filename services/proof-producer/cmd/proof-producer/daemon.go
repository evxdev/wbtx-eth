package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"time"

	"github.com/evx/eth-wbtx-proof-producer/internal/rpcclient"
	"github.com/evx/eth-wbtx-proof-producer/pkg/feed"
	"github.com/evx/eth-wbtx-proof-producer/pkg/proof"
)

// checkpointCursor is the daemon's OWN small durable file recording the next
// checkpoint height to poll the aggregator for — separate from
// proof.CursorStore (the engine's per-source-object submission ledger,
// which stays untouched/reused across every checkpoint the daemon drains).
// A restart replays this exact height, so a crash between "checkpoint fully
// drained" and "checkpoint cursor advanced" simply re-polls and re-drains
// the SAME checkpoint — safe, because proof.Engine's own cursor already
// makes re-draining a fully-mined checkpoint a no-op (every object's
// submission record already reads StatusMined).
type checkpointCursor struct {
	NextHeight uint64 `json:"nextHeight"`
}

func loadCheckpointCursor(path string) (checkpointCursor, error) {
	b, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return checkpointCursor{NextHeight: 1}, nil
	}
	if err != nil {
		return checkpointCursor{}, fmt.Errorf("daemon: read checkpoint cursor %q: %w", path, err)
	}
	var c checkpointCursor
	if err := json.Unmarshal(b, &c); err != nil {
		return checkpointCursor{}, fmt.Errorf("daemon: parse checkpoint cursor %q: %w", path, err)
	}
	if c.NextHeight == 0 {
		c.NextHeight = 1
	}
	return c, nil
}

// saveCheckpointCursor durably persists c via the same atomic
// temp-write+fsync+rename+parent-fsync discipline as proof.CursorStore.Save,
// so a crash mid-write never leaves a torn checkpoint cursor.
func saveCheckpointCursor(path string, c checkpointCursor) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o750); err != nil {
		return fmt.Errorf("daemon: mkdir checkpoint cursor dir %q: %w", filepath.Dir(path), err)
	}
	b, err := json.MarshalIndent(c, "", "  ")
	if err != nil {
		return fmt.Errorf("daemon: marshal checkpoint cursor: %w", err)
	}
	tmp := path + ".tmp"
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o640)
	if err != nil {
		return fmt.Errorf("daemon: open checkpoint cursor tmp %q: %w", tmp, err)
	}
	if _, err := f.Write(b); err != nil {
		f.Close()
		return fmt.Errorf("daemon: write checkpoint cursor tmp %q: %w", tmp, err)
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return fmt.Errorf("daemon: fsync checkpoint cursor tmp %q: %w", tmp, err)
	}
	if err := f.Close(); err != nil {
		return fmt.Errorf("daemon: close checkpoint cursor tmp %q: %w", tmp, err)
	}
	if err := os.Rename(tmp, path); err != nil {
		return fmt.Errorf("daemon: rename checkpoint cursor %q: %w", path, err)
	}
	if dir, derr := os.Open(filepath.Dir(path)); derr == nil {
		_ = dir.Sync()
		_ = dir.Close()
	}
	return nil
}

// runDaemon is the `daemon` subcommand: the B9 live-mode extension. Instead
// of a single static plan file (`run`), it polls a checkpoint aggregator
// (pkg/feed.LiveFeed) forever, draining each newly-published checkpoint
// through the UNMODIFIED proof.Engine before advancing to the next one.
func runDaemon(args []string) error {
	fs := flag.NewFlagSet("daemon", flag.ExitOnError)
	aggregatorURL := fs.String("aggregator-url", "", "checkpoint aggregator base URL (lite-aggregator /v1/checkpoints/{height})")
	rpcURL := fs.String("rpc-url", "", "Ethereum JSON-RPC URL")
	bridge := fs.String("bridge", "", "EthereumWBTXBridge address")
	from := fs.String("from", "", "unlocked sender address (e.g. an Anvil dev account)")
	proofMode := fs.String("proof-mode", "", `bytes32 proof mode hash (e.g. "cast keccak EVX_LC_V1")`)
	destinationChainID := fs.Uint64("destination-chain-id", 0, "Ethereum destination chain id")
	mintExpiry := fs.Uint64("mint-expiry", 0, "MintParams.expiry (unix seconds); 0 = now+1h at each checkpoint")
	redeemExpiry := fs.Uint64("redeem-expiry", 0, "fulfillRedeem expiry (unix seconds); 0 = now+1h at each checkpoint")
	minConfirmations := fs.Uint64("min-confirmations", 0, "source-chain confirmations required before an object is processed (0 is normal in live mode: the aggregator only publishes validator-attested-final objects)")
	allowZeroConfirmations := fs.Bool("allow-zero-confirmations", false, "explicitly allow --min-confirmations=0")
	cursorPath := fs.String("cursor", "", "durable engine submission-ledger cursor file path")
	checkpointCursorPath := fs.String("checkpoint-cursor", "", "durable checkpoint-height cursor file path")
	maxCheckpoints := fs.Int("max-checkpoints", 0, "stop after draining this many checkpoints (0 = run forever)")
	maxIterationsPerCheckpoint := fs.Int("max-iterations-per-checkpoint", 120, "give up on one checkpoint after this many ProcessNext calls without draining it")
	pollInterval := fs.Duration("poll-interval", 2*time.Second, "delay between aggregator polls / pending-tx retries")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *aggregatorURL == "" || *rpcURL == "" || *bridge == "" || *from == "" || *proofMode == "" || *cursorPath == "" || *checkpointCursorPath == "" {
		return fmt.Errorf("daemon: --aggregator-url, --rpc-url, --bridge, --from, --proof-mode, --cursor and --checkpoint-cursor are required")
	}
	if *minConfirmations == 0 && !*allowZeroConfirmations {
		return fmt.Errorf("daemon: --min-confirmations=0 requires --allow-zero-confirmations")
	}

	pm, err := decodeHex32(*proofMode)
	if err != nil {
		return fmt.Errorf("daemon: --proof-mode: %w", err)
	}
	client := rpcclient.NewHTTPClient(*rpcURL)
	ctx := context.Background()
	liveChainID, err := client.ChainID(ctx)
	if err != nil {
		return fmt.Errorf("daemon: eth_chainId: %w", err)
	}
	if *destinationChainID != 0 && liveChainID != *destinationChainID {
		return fmt.Errorf("daemon: --destination-chain-id %d does not match RPC eth_chainId %d", *destinationChainID, liveChainID)
	}
	domain, domainJSON, err := readProofDomain(ctx, client, *bridge, pm, liveChainID)
	if err != nil {
		return fmt.Errorf("daemon: %w", err)
	}

	cpCursor, err := loadCheckpointCursor(*checkpointCursorPath)
	if err != nil {
		return err
	}
	liveFeed := feed.NewLiveFeed(feed.NewAggregatorClient(*aggregatorURL), cpCursor.NextHeight)
	engineCursor := proof.NewCursorStore(*cursorPath)
	logger := log.New(os.Stdout, "", log.LstdFlags)

	checkpointsDrained := 0
	for {
		if *maxCheckpoints > 0 && checkpointsDrained >= *maxCheckpoints {
			fmt.Printf("ok: daemon drained %d checkpoint(s), stopping (--max-checkpoints)\n", checkpointsDrained)
			return nil
		}

		advanced, err := liveFeed.Advance(ctx)
		if err != nil {
			return fmt.Errorf("daemon: advance: %w", err)
		}
		if !advanced {
			time.Sleep(*pollInterval)
			continue
		}
		rec, _ := liveFeed.Current()

		rootRet, err := client.Call(ctx, domainJSON.LightClient, proof.EncodeCheckpointRootCall(rec.CheckpointHeight))
		if err != nil {
			return fmt.Errorf("daemon: checkpointRoot(%d): %w", rec.CheckpointHeight, err)
		}
		liveRoot, err := decodeBytes32Return(rootRet)
		if err != nil {
			return fmt.Errorf("daemon: decode checkpointRoot(%d): %w", rec.CheckpointHeight, err)
		}

		batch, err := proof.BuildBatch(rec.CheckpointHeight, rec.Objects, domain)
		if err != nil {
			return fmt.Errorf("daemon: rebuild batch for checkpoint %d: %w", rec.CheckpointHeight, err)
		}
		if liveRoot != batch.Root {
			return fmt.Errorf(
				"daemon: aggregator checkpoint %d root does not match on-chain checkpointRoot (not yet accepted, or aggregator tampered) — refusing to submit",
				rec.CheckpointHeight,
			)
		}

		now := uint64(time.Now().Unix())
		mExp := *mintExpiry
		if mExp == 0 {
			mExp = now + 3600
		}
		rExp := *redeemExpiry
		if rExp == 0 {
			rExp = now + 3600
		}
		engine := &proof.Engine{
			Feed:             liveFeed,
			RPC:              client,
			Cursor:           engineCursor,
			Batch:            batch,
			MinConfirmations: *minConfirmations,
			From:             *from,
			Mint: proof.TargetConfig{
				BridgeAddress: *bridge, ProofMode: pm, Expiry: mExp, DestinationChainID: domain.DestinationChainID,
			},
			Redeem: proof.TargetConfig{BridgeAddress: *bridge, ProofMode: pm, Expiry: rExp},
			Logger: logger,
		}

		drained := false
		for i := 0; i < *maxIterationsPerCheckpoint; i++ {
			if _, err := engine.ProcessNext(ctx); err != nil {
				return fmt.Errorf("daemon: checkpoint %d: %w", rec.CheckpointHeight, err)
			}
			state, err := engine.Cursor.Load()
			if err != nil {
				return fmt.Errorf("daemon: load cursor: %w", err)
			}
			mined := func(h string) bool {
				sub, ok := state.Submissions[h]
				return ok && sub.Status == proof.StatusMined
			}
			if liveFeed.Drained(mined) {
				drained = true
				break
			}
			time.Sleep(*pollInterval)
		}
		if !drained {
			return fmt.Errorf("daemon: gave up draining checkpoint %d after %d iterations", rec.CheckpointHeight, *maxIterationsPerCheckpoint)
		}

		checkpointsDrained++
		if err := saveCheckpointCursor(*checkpointCursorPath, checkpointCursor{NextHeight: rec.CheckpointHeight + 1}); err != nil {
			return fmt.Errorf("daemon: save checkpoint cursor: %w", err)
		}
		fmt.Printf("ok: daemon drained checkpoint height=%d objects=%d\n", rec.CheckpointHeight, len(rec.Objects))
	}
}
