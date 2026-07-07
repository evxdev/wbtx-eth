package leaf

import "bytes"

// HashPair reproduces OpenZeppelin's Hashes.commutativeKeccak256 / the
// sorted-pair rule MerkleProof.verify uses on the Solidity side:
//
//	hash(a, b) = keccak256(concat(min(a, b), max(a, b)))
//
// i.e. the two children are ordered by byte value (NOT by tree position)
// before hashing, so a proof does not need to carry left/right direction
// bits.
func HashPair(a, b [32]byte) [32]byte {
	if bytes.Compare(a[:], b[:]) <= 0 {
		return Keccak256(a[:], b[:])
	}
	return Keccak256(b[:], a[:])
}

// Tree is a sorted-pair (OpenZeppelin-compatible) Merkle tree built over an
// ordered leaf list. levels[0] is the leaf layer; the last level holds the
// single root. An empty or single-leaf tree is supported degenerately (root
// == the one leaf, empty proof) even though the producer never needs it in
// practice (every checkpoint batches at least a deposit or payout leaf).
type Tree struct {
	levels [][][32]byte
}

// BuildTree builds a sorted-pair Merkle tree over leaves, preserving their
// input order (leaf i's proof is retrieved via Proof(i)). An odd node at any
// level is carried up unchanged (paired with itself would double-count it
// under HashPair's sorted-pair rule, so OpenZeppelin's convention — and the
// one used here — is to promote it to the next level as-is).
func BuildTree(leaves [][32]byte) *Tree {
	if len(leaves) == 0 {
		return &Tree{levels: [][][32]byte{{}}}
	}
	level := append([][32]byte(nil), leaves...)
	levels := [][][32]byte{level}
	for len(level) > 1 {
		next := make([][32]byte, 0, (len(level)+1)/2)
		for i := 0; i < len(level); i += 2 {
			if i+1 < len(level) {
				next = append(next, HashPair(level[i], level[i+1]))
			} else {
				next = append(next, level[i])
			}
		}
		levels = append(levels, next)
		level = next
	}
	return &Tree{levels: levels}
}

// Root returns the tree's root (the zero value for an empty tree).
func (t *Tree) Root() [32]byte {
	top := t.levels[len(t.levels)-1]
	if len(top) == 0 {
		return [32]byte{}
	}
	return top[0]
}

// Proof returns the sibling path for leaf index i, bottom-up, in the exact
// order OpenZeppelin's MerkleProof.verify expects (each step hashes the
// running value with the next sibling via the sorted-pair rule — no
// direction bits needed).
func (t *Tree) Proof(i int) [][32]byte {
	var proof [][32]byte
	idx := i
	for level := 0; level < len(t.levels)-1; level++ {
		nodes := t.levels[level]
		var siblingIdx int
		if idx%2 == 0 {
			siblingIdx = idx + 1
		} else {
			siblingIdx = idx - 1
		}
		if siblingIdx < len(nodes) {
			proof = append(proof, nodes[siblingIdx])
		}
		// else: idx was the odd-one-out promoted unchanged; no sibling at
		// this level, consistent with BuildTree's promotion rule.
		idx /= 2
	}
	return proof
}

// VerifyProof recomputes the root from leaf via proof using the sorted-pair
// rule and checks it equals root — a local mirror of OpenZeppelin's
// MerkleProof.verify, used so the producer never broadcasts a proof it has
// not first verified against its own computed root.
func VerifyProof(proof [][32]byte, root [32]byte, leaf [32]byte) bool {
	computed := leaf
	for _, sib := range proof {
		computed = HashPair(computed, sib)
	}
	return computed == root
}
