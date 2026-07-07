package proof

import (
	"fmt"

	"github.com/evx/eth-wbtx-proof-producer/pkg/canonical"
	"github.com/evx/eth-wbtx-proof-producer/pkg/leaf"
)

// Batch is one EVX_LC checkpoint's worth of leaves: the Merkle root a
// checkpoint at CheckpointHeight commits to, and each source object's
// inclusion proof against that root (looked up by canonical.Object.Hash(), the
// same idempotency key the durable engine dedupes submissions on).
type Batch struct {
	CheckpointHeight uint64
	Root             [32]byte
	Domain           ProofDomain

	proofs map[[32]byte][][32]byte
}

// ProofDomain is the Ethereum bridge deployment domain that the EVX_LC
// checkpoint commits into every leaf. Without this, a valid source-chain leaf
// for a deposit/payout could be replayed against a different Ethereum
// bridge/token/verifier deployment with the same source object.
type ProofDomain struct {
	BtxChainID         uint64
	DestinationChainID uint64
	BridgeID           uint64
	BridgeAddress      [20]byte
	TokenAddress       [20]byte
	VerifierAddress    [20]byte
	ProofMode          [32]byte
}

func (d ProofDomain) Validate() error {
	if d.BtxChainID == 0 {
		return fmt.Errorf("producer: proof domain missing btxChainId")
	}
	if d.DestinationChainID == 0 {
		return fmt.Errorf("producer: proof domain missing destinationChainId")
	}
	if d.BridgeID == 0 {
		return fmt.Errorf("producer: proof domain missing bridgeId")
	}
	if d.BridgeAddress == ([20]byte{}) {
		return fmt.Errorf("producer: proof domain missing bridge address")
	}
	if d.TokenAddress == ([20]byte{}) {
		return fmt.Errorf("producer: proof domain missing token address")
	}
	if d.VerifierAddress == ([20]byte{}) {
		return fmt.Errorf("producer: proof domain missing verifier address")
	}
	if d.ProofMode == ([32]byte{}) {
		return fmt.Errorf("producer: proof domain missing proof mode")
	}
	return nil
}

// LeafFor computes the deposit/payout leaf for a source object exactly as
// EthereumWBTXEVXVerifier.depositLeaf/payoutLeaf would.
func LeafFor(o canonical.Object, domain ProofDomain) ([32]byte, error) {
	if err := domain.Validate(); err != nil {
		return [32]byte{}, err
	}
	txid, err := parseBytes32(o.Txid)
	if err != nil {
		return [32]byte{}, fmt.Errorf("producer: leaf: txid: %w", err)
	}
	switch o.Kind {
	case canonical.KindDeposit:
		if o.SourceChainID != domain.BtxChainID {
			return [32]byte{}, fmt.Errorf(
				"producer: leaf: deposit sourceChainId %d does not match proof domain btxChainId %d",
				o.SourceChainID,
				domain.BtxChainID,
			)
		}
		to, err := parseAddress(o.Recipient)
		if err != nil {
			return [32]byte{}, fmt.Errorf("producer: leaf: recipient: %w", err)
		}
		return leaf.DepositLeaf(
			o.SourceChainID,
			txid,
			o.Vout,
			to,
			o.AmountSat,
			domain.DestinationChainID,
			domain.BridgeID,
			domain.BridgeAddress,
			domain.TokenAddress,
			domain.VerifierAddress,
			domain.ProofMode,
		), nil
	case canonical.KindPayout:
		destinationHash, err := o.ResolvedDestinationHash()
		if err != nil {
			return [32]byte{}, fmt.Errorf("producer: leaf: destinationHash: %w", err)
		}
		destHash, err := parseBytes32(destinationHash)
		if err != nil {
			return [32]byte{}, fmt.Errorf("producer: leaf: destinationHash: %w", err)
		}
		return leaf.PayoutLeaf(
			o.RedeemID,
			txid,
			o.Vout,
			destHash,
			o.AmountSat,
			domain.BtxChainID,
			domain.DestinationChainID,
			domain.BridgeID,
			domain.BridgeAddress,
			domain.TokenAddress,
			domain.VerifierAddress,
			domain.ProofMode,
		), nil
	default:
		return [32]byte{}, fmt.Errorf("producer: leaf: unknown kind %q", o.Kind)
	}
}

// BuildBatch computes every object's leaf (in the given order), builds the
// sorted-pair Merkle tree over them, and returns a Batch exposing each
// object's inclusion proof against the resulting root. objects MUST be
// exactly what the on-chain checkpoint at checkpointHeight commits to —
// omitting or reordering one would make a proof built from a DIFFERENT tree
// than the one the checkpoint actually anchors, and every inclusion check
// would fail on-chain (safely — MerkleProof.verify simply returns false).
func BuildBatch(checkpointHeight uint64, objects []canonical.Object, domain ProofDomain) (Batch, error) {
	if err := domain.Validate(); err != nil {
		return Batch{}, fmt.Errorf("producer: BuildBatch: %w", err)
	}
	if len(objects) == 0 {
		return Batch{}, fmt.Errorf("producer: BuildBatch: no objects")
	}
	leaves := make([][32]byte, len(objects))
	for i, o := range objects {
		if err := o.Validate(); err != nil {
			return Batch{}, fmt.Errorf("producer: BuildBatch: object %d: %w", i, err)
		}
		leaf, err := LeafFor(o, domain)
		if err != nil {
			return Batch{}, fmt.Errorf("producer: BuildBatch: object %d: %w", i, err)
		}
		leaves[i] = leaf
	}
	tree := leaf.BuildTree(leaves)
	proofs := make(map[[32]byte][][32]byte, len(objects))
	for i, o := range objects {
		proof := tree.Proof(i)
		if !leaf.VerifyProof(proof, tree.Root(), leaves[i]) {
			// Unreachable given BuildTree/Proof are self-consistent, but
			// checked explicitly so a future refactor that breaks that
			// invariant fails loudly here rather than producing a proof the
			// producer would broadcast and the chain would reject.
			return Batch{}, fmt.Errorf("producer: BuildBatch: object %d: proof does not verify against its own tree", i)
		}
		proofs[o.Hash()] = proof
	}
	return Batch{CheckpointHeight: checkpointHeight, Root: tree.Root(), Domain: domain, proofs: proofs}, nil
}

// ProofFor returns o's Merkle inclusion proof, or ok=false if o is not part
// of this batch.
func (b Batch) ProofFor(o canonical.Object) (proof [][32]byte, ok bool) {
	proof, ok = b.proofs[o.Hash()]
	return proof, ok
}
