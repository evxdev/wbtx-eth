// Package feed provides the LIVE proof-producer source (B9 of the wBTX
// lite-bridge backend program): rather than reading a static JSON fixture
// (canonical.FileSourceFeed), the live daemon polls the checkpoint
// aggregator's HTTP API for newly-published checkpoints and drives the
// SAME durable engine (pkg/proof.Engine, unmodified) against each
// checkpoint's canonical objects in turn.
//
// Aggregator checkpoint endpoint contract (this package's client side of
// what cmd/lite-aggregator, services/lite-bridge/cmd/
// lite-aggregator, must serve):
//
//	GET {baseURL}/v1/checkpoints/{height}
//	200 OK:
//	  {
//	    "checkpointHeight": 100,
//	    "root": "0x...",
//	    "objects": [ canonical.Object, ... ]
//	  }
//	404 Not Found: no checkpoint at that height has been published yet.
//
// This is an ADDITIVE extension beyond LITE-STANDALONE-BRIDGE-SPEC.md
// §12.4's two proof-LOOKUP-by-key endpoints (/v1/proofs/deposit/... and
// /v1/proofs/payout/...): those answer "does object X have an inclusion
// proof yet", which is the right shape for a status API or a light
// client, but pkg/proof.Batch (and therefore pkg/proof.Engine, which this
// package deliberately does NOT modify) is scoped to exactly one
// checkpoint's root/height for every object in it — EncodeMintCalldata and
// EncodeFulfillRedeemCalldata both bake in Batch.CheckpointHeight for
// every leaf in the batch. Driving the engine correctly across MULTIPLE
// checkpoints therefore requires fetching a checkpoint's FULL object list
// in one shot (so pkg/proof.BuildBatch can be rebuilt for exactly that
// checkpoint), not object-by-object. cmd/lite-aggregator (B6) must serve
// both this endpoint and the spec's two lookup endpoints from the same
// underlying per-checkpoint object/proof store.
package feed

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/evx/eth-wbtx-proof-producer/pkg/canonical"
)

// CheckpointRecord is the aggregator's published checkpoint: the root a
// checkpoint at Height commits to, the exact canonical objects (in
// aggregator order) that root was built over, and (additive field,
// ignored by LiveFeed itself — only the lite-bridge checkpoint-emitter
// consumes it) the quorum signatures collected for this checkpoint, so a
// single aggregator-client fetch serves both "what to prove/relay" (B9)
// and "what to submit on-chain" (B8) consumers.
type CheckpointRecord struct {
	CheckpointHeight uint64                `json:"checkpointHeight"`
	Root             string                `json:"root"`
	Objects          []canonical.Object    `json:"objects"`
	Signatures       []CheckpointSignature `json:"signatures,omitempty"`
}

// CheckpointSignature is one validator's signature over a checkpoint.
type CheckpointSignature struct {
	Validator string `json:"validator"`
	Signature string `json:"signature"`
}

// AggregatorClient is the minimal HTTP client LiveFeed needs against the
// checkpoint aggregator (cmd/lite-aggregator, B6).
type AggregatorClient struct {
	baseURL    string
	httpClient *http.Client
}

// NewAggregatorClient creates an AggregatorClient against baseURL (e.g.
// http://127.0.0.1:8090).
func NewAggregatorClient(baseURL string) *AggregatorClient {
	return &AggregatorClient{
		baseURL:    strings.TrimSuffix(baseURL, "/"),
		httpClient: &http.Client{Timeout: 30 * time.Second},
	}
}

// FetchCheckpoint fetches the checkpoint published at height. ok=false
// (err=nil) means the aggregator has not published a checkpoint at that
// height yet (HTTP 404) — the caller should poll again later, never
// treat that as an error.
func (c *AggregatorClient) FetchCheckpoint(ctx context.Context, height uint64) (CheckpointRecord, bool, error) {
	url := fmt.Sprintf("%s/v1/checkpoints/%d", c.baseURL, height)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return CheckpointRecord{}, false, fmt.Errorf("feed: build request %s: %w", url, err)
	}
	resp, err := c.httpClient.Do(req)
	if err != nil {
		return CheckpointRecord{}, false, fmt.Errorf("feed: GET %s: %w", url, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound {
		return CheckpointRecord{}, false, nil
	}
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return CheckpointRecord{}, false, fmt.Errorf("feed: read response %s: %w", url, err)
	}
	if resp.StatusCode != http.StatusOK {
		return CheckpointRecord{}, false, fmt.Errorf("feed: GET %s: HTTP %d: %s", url, resp.StatusCode, string(body))
	}
	var rec CheckpointRecord
	if err := json.Unmarshal(body, &rec); err != nil {
		return CheckpointRecord{}, false, fmt.Errorf("feed: decode checkpoint %d: %w (body=%s)", height, err, body)
	}
	if rec.CheckpointHeight != height {
		return CheckpointRecord{}, false, fmt.Errorf(
			"feed: aggregator returned checkpointHeight=%d for requested height=%d", rec.CheckpointHeight, height,
		)
	}
	return rec, true, nil
}
