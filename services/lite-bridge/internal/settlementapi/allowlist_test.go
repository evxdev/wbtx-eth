package settlementapi

import "testing"

func testAllowlist() *Allowlist {
	return NewAllowlist(map[string]string{
		"ETH":  "",
		"USDC": "0x1111111111111111111111111111111111111111",
		"USDT": "0x2222222222222222222222222222222222222222",
		"WBTC": "0x3333333333333333333333333333333333333333",
	})
}

func TestAllowlist_ResolveSymbol(t *testing.T) {
	a := testAllowlist()
	addr, ok := a.ResolveSymbol("usdc")
	if !ok || addr != "0x1111111111111111111111111111111111111111" {
		t.Fatalf("ResolveSymbol(usdc) = %q ok=%v", addr, ok)
	}
	if _, ok := a.ResolveSymbol("DOGE"); ok {
		t.Fatalf("expected DOGE to be unresolved")
	}
}

func TestAllowlist_IsAllowedAddress(t *testing.T) {
	a := testAllowlist()
	if !a.IsAllowedAddress("") {
		t.Fatalf("ETH (empty address) must always be allowed")
	}
	if !a.IsAllowedAddress("0x0000000000000000000000000000000000000000") {
		t.Fatalf("ETH (zero address form) must always be allowed")
	}
	if !a.IsAllowedAddress("0x1111111111111111111111111111111111111111") {
		t.Fatalf("USDC address must be allowed")
	}
	if a.IsAllowedAddress("0x9999999999999999999999999999999999999999") {
		t.Fatalf("an unconfigured address must NOT be allowed")
	}
}
