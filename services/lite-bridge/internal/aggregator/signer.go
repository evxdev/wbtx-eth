package aggregator

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"time"

	"github.com/evx/eth-wbtx-proof-producer/pkg/canonical"
)

// SignRequest is what the aggregator asks a validator to independently
// verify and (if valid) sign — LITE-SPEC §12.3's request body.
type SignRequest struct {
	CheckpointHeight uint64
	Root             string // "0x"-prefixed hex
	ObjectCount      int
	Objects          []canonical.Object
}

// Signer is the aggregator's abstraction over "ask one validator to
// validate-and-sign a checkpoint" (LITE-SPEC §12.3: POST
// /v1/checkpoints/validate-and-sign). B7 (lite-validator) is this
// interface's real implementation; HTTPSigner below is the live HTTP
// client side of that contract.
type Signer interface {
	// Address identifies this signer for quorum bookkeeping/logging.
	Address() string
	RequestSignature(ctx context.Context, req SignRequest) (approved bool, signature string, err error)
}

// HTTPSigner calls a validator daemon's /v1/checkpoints/validate-and-sign
// endpoint over HTTP.
type HTTPSigner struct {
	address    string
	url        string
	httpClient *http.Client
}

// NewHTTPSigner creates an HTTPSigner. address is used only for quorum
// bookkeeping/logging (the validator's own response's "validator" field is
// authoritative for what actually got recorded).
func NewHTTPSigner(address, url string) *HTTPSigner {
	return &HTTPSigner{address: address, url: url, httpClient: &http.Client{Timeout: 30 * time.Second}}
}

// Address implements Signer.
func (s *HTTPSigner) Address() string { return s.address }

type signAndValidateRequestBody struct {
	Checkpoint struct {
		Version          int    `json:"version"`
		Mode             string `json:"mode"`
		CheckpointHeight uint64 `json:"checkpointHeight"`
		Root             string `json:"root"`
		ObjectCount      int    `json:"objectCount"`
	} `json:"checkpoint"`
	Objects []canonical.Object `json:"objects"`
}

type signAndValidateResponseBody struct {
	Validator string `json:"validator"`
	Approved  bool   `json:"approved"`
	Signature string `json:"signature"`
}

// RequestSignature implements Signer.
func (s *HTTPSigner) RequestSignature(ctx context.Context, req SignRequest) (approved bool, signature string, err error) {
	body := signAndValidateRequestBody{Objects: req.Objects}
	body.Checkpoint.Version = 1
	body.Checkpoint.Mode = "STANDALONE_CHECKPOINT_V1"
	body.Checkpoint.CheckpointHeight = req.CheckpointHeight
	body.Checkpoint.Root = req.Root
	body.Checkpoint.ObjectCount = req.ObjectCount

	raw, err := json.Marshal(body)
	if err != nil {
		return false, "", fmt.Errorf("aggregator: marshal sign request: %w", err)
	}
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, s.url+"/v1/checkpoints/validate-and-sign", bytes.NewReader(raw))
	if err != nil {
		return false, "", fmt.Errorf("aggregator: build sign request: %w", err)
	}
	httpReq.Header.Set("content-type", "application/json")
	resp, err := s.httpClient.Do(httpReq)
	if err != nil {
		return false, "", fmt.Errorf("aggregator: sign request to %s: %w", s.url, err)
	}
	defer resp.Body.Close()
	respBody, err := io.ReadAll(resp.Body)
	if err != nil {
		return false, "", fmt.Errorf("aggregator: read sign response from %s: %w", s.url, err)
	}
	if resp.StatusCode != http.StatusOK {
		return false, "", fmt.Errorf("aggregator: sign request to %s: HTTP %d: %s", s.url, resp.StatusCode, string(respBody))
	}
	var out signAndValidateResponseBody
	if err := json.Unmarshal(respBody, &out); err != nil {
		return false, "", fmt.Errorf("aggregator: decode sign response from %s: %w", s.url, err)
	}
	return out.Approved, out.Signature, nil
}
