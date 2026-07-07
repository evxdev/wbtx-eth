// Command proof-producer is the CLI wiring for the durable EVX_LC
// proof-producer engine (pkg/proof): given a JSON fixture of
// BTX/EVX source objects, `plan` computes the checkpoint root + per-object
// Merkle proofs, and `run` durably broadcasts the corresponding
// EthereumWBTXBridge.mint/fulfillRedeem calls until every object in the plan
// is confirmed mined.
//
// This binary is deliberately thin: all the logic it needs lives in
// pkg/proof, pkg/canonical and internal/rpcclient and is exercised
// directly by their unit tests (fake feed + fake RPC, no live chain). This
// file only parses flags and wires those pieces together for the simulator's
// production-proof lane (simulator/scripts/smoke-production.sh).
package main

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"math"
	"os"
	"strings"
	"time"

	"github.com/evx/eth-wbtx-proof-producer/internal/rpcclient"
	"github.com/evx/eth-wbtx-proof-producer/pkg/canonical"
	"github.com/evx/eth-wbtx-proof-producer/pkg/proof"
)

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}
	var err error
	switch os.Args[1] {
	case "plan":
		err = runPlan(os.Args[2:])
	case "run":
		err = runProducer(os.Args[2:])
	case "daemon":
		err = runDaemon(os.Args[2:])
	default:
		usage()
		os.Exit(2)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "proof-producer:", err)
		os.Exit(1)
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, `Usage:
  proof-producer plan --fixture PATH --out PATH --rpc-url URL --bridge ADDR --proof-mode HEX32 --destination-chain-id N
                       [--checkpoint-height N] [--light-client ADDR optional assertion]
  proof-producer run  --plan PATH --rpc-url URL --bridge ADDR --from ADDR --proof-mode HEX32 --cursor PATH
                       [--mint-expiry N] [--redeem-expiry N] [--destination-chain-id N]
                       [--min-confirmations N] [--allow-zero-confirmations]
                       [--max-iterations N] [--poll-interval DURATION]
  proof-producer daemon --aggregator-url URL --rpc-url URL --bridge ADDR --from ADDR --proof-mode HEX32
                       --cursor PATH --checkpoint-cursor PATH [--destination-chain-id N]
                       [--mint-expiry N] [--redeem-expiry N]
                       [--min-confirmations N] [--allow-zero-confirmations]
                       [--max-checkpoints N] [--max-iterations-per-checkpoint N] [--poll-interval DURATION]`)
}

// planFile is the on-disk hand-off between `plan` and `run`: the checkpoint
// height + root a caller (the simulator's forge helper) must submit to
// EVXValidatorLightClient, and the exact source objects that root commits to
// (re-hashed by `run` to prove the plan was not tampered with in between).
type planFile struct {
	CheckpointHeight uint64             `json:"checkpointHeight"`
	Root             string             `json:"root"`
	Domain           proofDomainFile    `json:"domain"`
	Objects          []canonical.Object `json:"objects"`
}

type proofDomainFile struct {
	BtxChainID         uint64 `json:"btxChainId"`
	DestinationChainID uint64 `json:"destinationChainId"`
	BridgeID           uint64 `json:"bridgeId"`
	Bridge             string `json:"bridge"`
	Token              string `json:"token"`
	Verifier           string `json:"verifier"`
	LightClient        string `json:"lightClient"`
	ProofMode          string `json:"proofMode"`
}

func runPlan(args []string) error {
	fs := flag.NewFlagSet("plan", flag.ExitOnError)
	fixturePath := fs.String("fixture", "", "path to a JSON array of source objects")
	rpcURL := fs.String("rpc-url", "", "Ethereum JSON-RPC URL")
	bridge := fs.String("bridge", "", "EthereumWBTXBridge address")
	proofMode := fs.String("proof-mode", "", `bytes32 proof mode hash (e.g. "cast keccak EVX_LC_V1")`)
	destinationChainID := fs.Uint64("destination-chain-id", 0, "Ethereum destination chain id")
	lightClient := fs.String("light-client", "", "EVXValidatorLightClient address (only needed when --checkpoint-height is 0)")
	checkpointHeight := fs.Uint64("checkpoint-height", 0, "checkpoint height (0 = latestHeight()+1, read live)")
	out := fs.String("out", "", "output plan JSON path")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *fixturePath == "" || *out == "" || *rpcURL == "" || *bridge == "" || *proofMode == "" || *destinationChainID == 0 {
		return fmt.Errorf("plan: --fixture, --out, --rpc-url, --bridge, --proof-mode and --destination-chain-id are required")
	}

	feed, err := canonical.LoadFileSourceFeed(*fixturePath)
	if err != nil {
		return err
	}
	objects := feed.Objects()

	client := rpcclient.NewHTTPClient(*rpcURL)
	ctx := context.Background()
	liveChainID, err := client.ChainID(ctx)
	if err != nil {
		return fmt.Errorf("plan: eth_chainId: %w", err)
	}
	if liveChainID != *destinationChainID {
		return fmt.Errorf(
			"plan: --destination-chain-id %d does not match RPC eth_chainId %d",
			*destinationChainID,
			liveChainID,
		)
	}
	pm, err := decodeHex32(*proofMode)
	if err != nil {
		return fmt.Errorf("plan: --proof-mode: %w", err)
	}
	domain, domainJSON, err := readProofDomain(ctx, client, *bridge, pm, *destinationChainID)
	if err != nil {
		return fmt.Errorf("plan: %w", err)
	}
	if *lightClient != "" && !strings.EqualFold(*lightClient, domainJSON.LightClient) {
		return fmt.Errorf("plan: --light-client does not match verifier.lightClient()")
	}

	height := *checkpointHeight
	latestRet, err := client.Call(ctx, domainJSON.LightClient, proof.EncodeLatestHeightCall())
	if err != nil {
		return fmt.Errorf("plan: latestHeight(): %w", err)
	}
	latest, err := decodeUint64Return(latestRet)
	if err != nil {
		return fmt.Errorf("plan: decode latestHeight() return: %w", err)
	}
	if latest == math.MaxUint64 {
		return fmt.Errorf("plan: latestHeight() is uint64 max; cannot derive next checkpoint height")
	}
	if height == 0 {
		height = latest + 1
	} else if height <= latest {
		return fmt.Errorf("plan: checkpoint height %d is not greater than live latestHeight %d", height, latest)
	}

	batch, err := proof.BuildBatch(height, objects, domain)
	if err != nil {
		return fmt.Errorf("plan: %w", err)
	}

	pf := planFile{
		CheckpointHeight: batch.CheckpointHeight,
		Root:             "0x" + hex.EncodeToString(batch.Root[:]),
		Domain:           domainJSON,
		Objects:          objects,
	}
	b, err := json.MarshalIndent(pf, "", "  ")
	if err != nil {
		return err
	}
	if err := os.WriteFile(*out, b, 0o644); err != nil {
		return fmt.Errorf("plan: write %q: %w", *out, err)
	}
	fmt.Printf("checkpointHeight=%d root=%s objects=%d bridge=%s verifier=%s\n", pf.CheckpointHeight, pf.Root, len(objects), pf.Domain.Bridge, pf.Domain.Verifier)
	return nil
}

func runProducer(args []string) error {
	fs := flag.NewFlagSet("run", flag.ExitOnError)
	planPath := fs.String("plan", "", "path to a plan JSON produced by `plan`")
	rpcURL := fs.String("rpc-url", "", "Ethereum JSON-RPC URL")
	bridge := fs.String("bridge", "", "EthereumWBTXBridge address")
	from := fs.String("from", "", "unlocked sender address (e.g. an Anvil dev account)")
	proofMode := fs.String("proof-mode", "", `bytes32 proof mode hash (e.g. "cast keccak EVX_LC_V1")`)
	mintExpiry := fs.Uint64("mint-expiry", 0, "MintParams.expiry (unix seconds); 0 = now+1h")
	redeemExpiry := fs.Uint64("redeem-expiry", 0, "fulfillRedeem expiry (unix seconds); 0 = now+1h")
	destinationChainID := fs.Uint64("destination-chain-id", 0, "optional safety check: Ethereum destination chain id must match the plan and RPC")
	minConfirmations := fs.Uint64("min-confirmations", 6, "source-chain confirmations required before an object is processed")
	allowZeroConfirmations := fs.Bool("allow-zero-confirmations", false, "explicitly allow --min-confirmations=0 for local simulator/dev fixtures")
	cursorPath := fs.String("cursor", "", "durable cursor file path")
	maxIterations := fs.Int("max-iterations", 120, "give up after this many ProcessNext calls without draining the plan")
	pollInterval := fs.Duration("poll-interval", 2*time.Second, "delay between ProcessNext retries while a tx is pending")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *planPath == "" || *rpcURL == "" || *bridge == "" || *from == "" || *proofMode == "" || *cursorPath == "" {
		return fmt.Errorf("run: --plan, --rpc-url, --bridge, --from, --proof-mode and --cursor are required")
	}
	if *minConfirmations == 0 && !*allowZeroConfirmations {
		return fmt.Errorf("run: --min-confirmations=0 requires --allow-zero-confirmations (dev/simulator only)")
	}

	pb, err := os.ReadFile(*planPath)
	if err != nil {
		return fmt.Errorf("run: read plan %q: %w", *planPath, err)
	}
	var pf planFile
	if err := json.Unmarshal(pb, &pf); err != nil {
		return fmt.Errorf("run: parse plan %q: %w", *planPath, err)
	}

	domain, err := proofDomainFromFile(pf.Domain)
	if err != nil {
		return fmt.Errorf("run: plan domain: %w", err)
	}

	batch, err := proof.BuildBatch(pf.CheckpointHeight, pf.Objects, domain)
	if err != nil {
		return fmt.Errorf("run: rebuild batch from plan: %w", err)
	}
	if gotRoot := "0x" + hex.EncodeToString(batch.Root[:]); gotRoot != pf.Root {
		return fmt.Errorf("run: rebuilt root %s does not match plan root %s (fixture changed since `plan`?)", gotRoot, pf.Root)
	}

	pm, err := decodeHex32(*proofMode)
	if err != nil {
		return fmt.Errorf("run: --proof-mode: %w", err)
	}
	if pm != batch.Domain.ProofMode {
		return fmt.Errorf("run: --proof-mode does not match plan domain")
	}
	if *destinationChainID != 0 && *destinationChainID != batch.Domain.DestinationChainID {
		return fmt.Errorf("run: --destination-chain-id does not match plan domain")
	}
	if !strings.EqualFold(*bridge, pf.Domain.Bridge) {
		return fmt.Errorf("run: --bridge does not match plan domain")
	}
	client := rpcclient.NewHTTPClient(*rpcURL)
	ctx := context.Background()
	liveChainID, err := client.ChainID(ctx)
	if err != nil {
		return fmt.Errorf("run: eth_chainId: %w", err)
	}
	if liveChainID != batch.Domain.DestinationChainID {
		return fmt.Errorf(
			"run: plan destinationChainId %d does not match RPC eth_chainId %d",
			batch.Domain.DestinationChainID,
			liveChainID,
		)
	}
	liveDomain, liveDomainJSON, err := readProofDomain(ctx, client, *bridge, pm, batch.Domain.DestinationChainID)
	if err != nil {
		return fmt.Errorf("run: live proof domain: %w", err)
	}
	if liveDomain != batch.Domain {
		return fmt.Errorf("run: live bridge/verifier domain does not match plan domain")
	}
	if pf.Domain.LightClient == "" {
		return fmt.Errorf("run: plan domain missing lightClient")
	}
	if !strings.EqualFold(pf.Domain.LightClient, liveDomainJSON.LightClient) {
		return fmt.Errorf("run: plan lightClient does not match live verifier.lightClient()")
	}
	rootRet, err := client.Call(ctx, liveDomainJSON.LightClient, proof.EncodeCheckpointRootCall(pf.CheckpointHeight))
	if err != nil {
		return fmt.Errorf("run: checkpointRoot(%d): %w", pf.CheckpointHeight, err)
	}
	liveRoot, err := decodeBytes32Return(rootRet)
	if err != nil {
		return fmt.Errorf("run: decode checkpointRoot(%d): %w", pf.CheckpointHeight, err)
	}
	if liveRoot != batch.Root {
		return fmt.Errorf("run: live checkpointRoot(%d) does not match plan root", pf.CheckpointHeight)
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

	feed := canonical.NewFileSourceFeed(pf.Objects)
	engine := &proof.Engine{
		Feed:             feed,
		RPC:              client,
		Cursor:           proof.NewCursorStore(*cursorPath),
		Batch:            batch,
		MinConfirmations: *minConfirmations,
		From:             *from,
		Mint: proof.TargetConfig{
			BridgeAddress: *bridge, ProofMode: pm, Expiry: mExp, DestinationChainID: batch.Domain.DestinationChainID,
		},
		Redeem: proof.TargetConfig{BridgeAddress: *bridge, ProofMode: pm, Expiry: rExp},
		Logger: log.New(os.Stdout, "", log.LstdFlags),
	}

	for i := 0; i < *maxIterations; i++ {
		_, err := engine.ProcessNext(ctx)
		if err != nil {
			return fmt.Errorf("run: %w", err)
		}
		state, err := engine.Cursor.Load()
		if err != nil {
			return fmt.Errorf("run: load cursor: %w", err)
		}
		if planDrained(pf.Objects, state) {
			fmt.Printf(
				"ok: proof-producer drained plan through height %d objects=%d\n",
				state.LastProcessedSourceHeight,
				len(pf.Objects),
			)
			return nil
		}
		time.Sleep(*pollInterval)
	}
	return fmt.Errorf("run: gave up after %d iterations without draining the plan", *maxIterations)
}

func planDrained(objects []canonical.Object, state proof.CursorState) bool {
	for _, obj := range objects {
		rec, ok := state.Submissions[obj.HashHex()]
		if !ok || rec.Status != proof.StatusMined {
			return false
		}
	}
	return true
}

func readProofDomain(
	ctx context.Context,
	client *rpcclient.HTTPClient,
	bridge string,
	proofMode [32]byte,
	destinationChainID uint64,
) (proof.ProofDomain, proofDomainFile, error) {
	bridgeAddr, err := decodeAddressArg(bridge)
	if err != nil {
		return proof.ProofDomain{}, proofDomainFile{}, fmt.Errorf("bridge address: %w", err)
	}

	bridgeIDRet, err := client.Call(ctx, bridge, proof.EncodeBridgeIDCall())
	if err != nil {
		return proof.ProofDomain{}, proofDomainFile{}, fmt.Errorf("bridgeId(): %w", err)
	}
	bridgeID, err := decodeUint64Return(bridgeIDRet)
	if err != nil {
		return proof.ProofDomain{}, proofDomainFile{}, fmt.Errorf("decode bridgeId(): %w", err)
	}

	btxChainRet, err := client.Call(ctx, bridge, proof.EncodeBtxChainIDCall())
	if err != nil {
		return proof.ProofDomain{}, proofDomainFile{}, fmt.Errorf("btxChainId(): %w", err)
	}
	btxChainID, err := decodeUint64Return(btxChainRet)
	if err != nil {
		return proof.ProofDomain{}, proofDomainFile{}, fmt.Errorf("decode btxChainId(): %w", err)
	}

	tokenRet, err := client.Call(ctx, bridge, proof.EncodeTokenCall())
	if err != nil {
		return proof.ProofDomain{}, proofDomainFile{}, fmt.Errorf("token(): %w", err)
	}
	tokenAddr, err := decodeAddressReturn(tokenRet)
	if err != nil {
		return proof.ProofDomain{}, proofDomainFile{}, fmt.Errorf("decode token(): %w", err)
	}

	verifierRet, err := client.Call(ctx, bridge, proof.EncodeVerifierCall(proofMode))
	if err != nil {
		return proof.ProofDomain{}, proofDomainFile{}, fmt.Errorf("verifiers(proofMode): %w", err)
	}
	verifierAddr, err := decodeAddressReturn(verifierRet)
	if err != nil {
		return proof.ProofDomain{}, proofDomainFile{}, fmt.Errorf("decode verifiers(proofMode): %w", err)
	}

	verifierBridgeRet, err := client.Call(ctx, "0x"+hex.EncodeToString(verifierAddr[:]), proof.EncodeVerifierBridgeCall())
	if err != nil {
		return proof.ProofDomain{}, proofDomainFile{}, fmt.Errorf("verifier.bridge(): %w", err)
	}
	verifierBridgeAddr, err := decodeAddressReturn(verifierBridgeRet)
	if err != nil {
		return proof.ProofDomain{}, proofDomainFile{}, fmt.Errorf("decode verifier.bridge(): %w", err)
	}
	if verifierBridgeAddr != bridgeAddr {
		return proof.ProofDomain{}, proofDomainFile{}, fmt.Errorf("verifier.bridge() does not match bridge address")
	}

	lightClientRet, err := client.Call(ctx, "0x"+hex.EncodeToString(verifierAddr[:]), proof.EncodeLightClientCall())
	if err != nil {
		return proof.ProofDomain{}, proofDomainFile{}, fmt.Errorf("verifier.lightClient(): %w", err)
	}
	lightClientAddr, err := decodeAddressReturn(lightClientRet)
	if err != nil {
		return proof.ProofDomain{}, proofDomainFile{}, fmt.Errorf("decode verifier.lightClient(): %w", err)
	}

	domain := proof.ProofDomain{
		BtxChainID:         btxChainID,
		DestinationChainID: destinationChainID,
		BridgeID:           bridgeID,
		BridgeAddress:      bridgeAddr,
		TokenAddress:       tokenAddr,
		VerifierAddress:    verifierAddr,
		ProofMode:          proofMode,
	}
	if err := domain.Validate(); err != nil {
		return proof.ProofDomain{}, proofDomainFile{}, err
	}
	return domain, proofDomainFile{
		BtxChainID:         btxChainID,
		DestinationChainID: destinationChainID,
		BridgeID:           bridgeID,
		Bridge:             "0x" + hex.EncodeToString(bridgeAddr[:]),
		Token:              "0x" + hex.EncodeToString(tokenAddr[:]),
		Verifier:           "0x" + hex.EncodeToString(verifierAddr[:]),
		LightClient:        "0x" + hex.EncodeToString(lightClientAddr[:]),
		ProofMode:          "0x" + hex.EncodeToString(proofMode[:]),
	}, nil
}

func proofDomainFromFile(pf proofDomainFile) (proof.ProofDomain, error) {
	bridge, err := decodeAddressArg(pf.Bridge)
	if err != nil {
		return proof.ProofDomain{}, fmt.Errorf("bridge: %w", err)
	}
	token, err := decodeAddressArg(pf.Token)
	if err != nil {
		return proof.ProofDomain{}, fmt.Errorf("token: %w", err)
	}
	verifier, err := decodeAddressArg(pf.Verifier)
	if err != nil {
		return proof.ProofDomain{}, fmt.Errorf("verifier: %w", err)
	}
	proofMode, err := decodeHex32(pf.ProofMode)
	if err != nil {
		return proof.ProofDomain{}, fmt.Errorf("proofMode: %w", err)
	}
	domain := proof.ProofDomain{
		BtxChainID:         pf.BtxChainID,
		DestinationChainID: pf.DestinationChainID,
		BridgeID:           pf.BridgeID,
		BridgeAddress:      bridge,
		TokenAddress:       token,
		VerifierAddress:    verifier,
		ProofMode:          proofMode,
	}
	if err := domain.Validate(); err != nil {
		return proof.ProofDomain{}, err
	}
	return domain, nil
}

// decodeUint64Return decodes a 32-byte ABI uint256 return value that must fit
// in uint64. Rejecting nonzero high bytes prevents silently truncating bridge
// ids, chain ids, or checkpoint heights returned by a wrong/ABI-compatible
// contract.
func decodeUint64Return(ret []byte) (uint64, error) {
	if len(ret) < 32 {
		return 0, fmt.Errorf("return data too short: %d bytes", len(ret))
	}
	word := ret[len(ret)-32:]
	for _, b := range word[:24] {
		if b != 0 {
			return 0, fmt.Errorf("uint256 return value overflows uint64")
		}
	}
	var v uint64
	for _, b := range word[24:32] {
		v = v<<8 | uint64(b)
	}
	return v, nil
}

func decodeAddressReturn(ret []byte) ([20]byte, error) {
	var out [20]byte
	if len(ret) < 32 {
		return out, fmt.Errorf("return data too short: %d bytes", len(ret))
	}
	word := ret[len(ret)-32:]
	for _, b := range word[:12] {
		if b != 0 {
			return out, fmt.Errorf("address return value has nonzero high bytes")
		}
	}
	copy(out[:], word[12:32])
	if out == ([20]byte{}) {
		return out, fmt.Errorf("zero address")
	}
	return out, nil
}

func decodeBytes32Return(ret []byte) ([32]byte, error) {
	var out [32]byte
	if len(ret) < 32 {
		return out, fmt.Errorf("return data too short: %d bytes", len(ret))
	}
	copy(out[:], ret[len(ret)-32:])
	return out, nil
}

func decodeAddressArg(s string) ([20]byte, error) {
	var out [20]byte
	s = strings.TrimPrefix(strings.TrimPrefix(s, "0x"), "0X")
	b, err := hex.DecodeString(s)
	if err != nil {
		return out, err
	}
	if len(b) != 20 {
		return out, fmt.Errorf("expected 20 bytes, got %d", len(b))
	}
	copy(out[:], b)
	if out == ([20]byte{}) {
		return out, fmt.Errorf("zero address")
	}
	return out, nil
}

func decodeHex32(s string) ([32]byte, error) {
	var out [32]byte
	s = strings.TrimPrefix(s, "0x")
	b, err := hex.DecodeString(s)
	if err != nil {
		return out, err
	}
	if len(b) != 32 {
		return out, fmt.Errorf("expected 32 bytes, got %d", len(b))
	}
	copy(out[:], b)
	return out, nil
}
