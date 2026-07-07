package settlementapi

import "strings"

// Allowlist is a local, operator-configured mirror of
// WBTXSettlement.counterAssetAllowed -- a fail-fast, UX-layer convenience
// check ONLY. It does not (and cannot) replace the on-chain allowlist:
// fillAgreement/fillWithPermit re-check counterAssetAllowed[terms.
// counterAsset] themselves, so a bad entry here can reject a request early
// but can never approve a terms build the contract would refuse.
type Allowlist struct {
	// bySymbol maps a human-readable symbol ("ETH","USDC",...) to its
	// address ("" for ETH, since counterAsset==address(0) means ETH).
	bySymbol map[string]string
	byAddr   map[string]bool
}

// NewAllowlist builds an Allowlist from symbol->address pairs (e.g. from
// the manifest's settlement.allowed_counter_assets list combined with a
// per-deployment symbol->address map the operator maintains).
func NewAllowlist(symbolToAddress map[string]string) *Allowlist {
	a := &Allowlist{bySymbol: map[string]string{}, byAddr: map[string]bool{}}
	for sym, addr := range symbolToAddress {
		norm := strings.ToLower(strings.TrimPrefix(addr, "0x"))
		a.bySymbol[strings.ToUpper(sym)] = addr
		a.byAddr[norm] = true
	}
	// ETH (address(0)) is always implicitly allowed -- the contract
	// requires msg.value==counterAmount for counterAsset==address(0)
	// unconditionally, with no allowlist gate.
	a.byAddr[""] = true
	return a
}

// IsAllowedAddress reports whether addr ("" or "0x0..0" for ETH, or a
// 20-byte hex address for an ERC20) is in the local allowlist mirror.
func (a *Allowlist) IsAllowedAddress(addr string) bool {
	norm := strings.ToLower(strings.TrimPrefix(addr, "0x"))
	if isZeroHex(norm) {
		norm = ""
	}
	return a.byAddr[norm]
}

// ResolveSymbol returns the configured address for a counter-asset symbol
// ("ETH","USDC","USDT","WBTC", ...), ok=false if unknown.
func (a *Allowlist) ResolveSymbol(symbol string) (address string, ok bool) {
	addr, ok := a.bySymbol[strings.ToUpper(symbol)]
	return addr, ok
}

func isZeroHex(s string) bool {
	if s == "" {
		return true
	}
	for _, c := range s {
		if c != '0' {
			return false
		}
	}
	return true
}
