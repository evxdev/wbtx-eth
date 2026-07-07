package reservereporter

import (
	"math/big"
	"testing"
)

func TestSatToWei(t *testing.T) {
	got := SatToWei(1)
	want := big.NewInt(10_000_000_000)
	if got.Cmp(want) != 0 {
		t.Fatalf("SatToWei(1) = %s, want %s", got, want)
	}
	// 1 full BTX = 1e8 sat = 1e18 wei.
	got2 := SatToWei(100_000_000)
	want2 := new(big.Int)
	want2.SetString("1000000000000000000", 10)
	if got2.Cmp(want2) != 0 {
		t.Fatalf("SatToWei(1e8) = %s, want %s", got2, want2)
	}
}

func TestEvaluate_HealthyNoDeficit(t *testing.T) {
	r := Reading{
		ReserveSat:           100_000_000, // 1 BTX
		TotalSupplyWei:       SatToWei(50_000_000),
		QueuedMintSat:        0,
		PendingRedeemSat:     0,
		OperationalBufferWei: big.NewInt(0),
	}
	backing, deficit, shortfall := r.Evaluate()
	if deficit {
		t.Fatalf("expected no deficit, shortfall=%s", shortfall)
	}
	if backing.Cmp(SatToWei(100_000_000)) != 0 {
		t.Fatalf("backing = %s", backing)
	}
}

func TestEvaluate_DetectsDeficit(t *testing.T) {
	r := Reading{
		ReserveSat:           50_000_000,            // 0.5 BTX reserve
		TotalSupplyWei:       SatToWei(100_000_000), // but 1 BTX of wBTX is outstanding
		QueuedMintSat:        0,
		PendingRedeemSat:     0,
		OperationalBufferWei: big.NewInt(0),
	}
	backing, deficit, shortfall := r.Evaluate()
	if !deficit {
		t.Fatalf("expected a deficit to be detected")
	}
	wantShortfall := SatToWei(50_000_000)
	if shortfall.Cmp(wantShortfall) != 0 {
		t.Fatalf("shortfall = %s, want %s", shortfall, wantShortfall)
	}
	if backing.Cmp(SatToWei(50_000_000)) != 0 {
		t.Fatalf("reported backing must still be the HONEST reserve figure, got %s", backing)
	}
}

func TestEvaluate_PendingRedeemAndQueuedMintCountAsLiabilities(t *testing.T) {
	r := Reading{
		ReserveSat:           100_000_000,
		TotalSupplyWei:       SatToWei(50_000_000),
		QueuedMintSat:        30_000_000,
		PendingRedeemSat:     30_000_000,
		OperationalBufferWei: big.NewInt(0),
	}
	// liabilities = 50+30+30 = 110M sat > 100M sat reserve -> deficit.
	_, deficit, shortfall := r.Evaluate()
	if !deficit {
		t.Fatalf("expected queued mint + pending redeem to push this into deficit")
	}
	wantShortfall := SatToWei(10_000_000)
	if shortfall.Cmp(wantShortfall) != 0 {
		t.Fatalf("shortfall = %s, want %s", shortfall, wantShortfall)
	}
}

func TestEvaluate_OperationalBufferCountsAsLiability(t *testing.T) {
	r := Reading{
		ReserveSat:           100_000_000,
		TotalSupplyWei:       big.NewInt(0),
		OperationalBufferWei: SatToWei(100_000_001), // one sat's worth of wei more than the reserve
	}
	_, deficit, shortfall := r.Evaluate()
	if !deficit {
		t.Fatalf("expected the operational buffer alone to push this into deficit")
	}
	if shortfall.Cmp(big.NewInt(SatScale)) != 0 {
		t.Fatalf("shortfall = %s, want %d (one satoshi's worth of wei)", shortfall, SatScale)
	}
}

func TestIsStale(t *testing.T) {
	cases := []struct {
		name                string
		lastUpdatedAt       uint64
		maxStalenessSeconds uint64
		now                 uint64
		want                bool
	}{
		{"never reported", 0, 3600, 1000, true},
		{"fresh", 1000, 3600, 1500, false},
		{"exactly at boundary is not yet stale", 1000, 3600, 4600, false},
		{"one second past boundary is stale", 1000, 3600, 4601, true},
		{"staleness check disabled", 1000, 0, 999_999_999, false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got := IsStale(c.lastUpdatedAt, c.maxStalenessSeconds, c.now)
			if got != c.want {
				t.Fatalf("IsStale(%d,%d,%d) = %v, want %v", c.lastUpdatedAt, c.maxStalenessSeconds, c.now, got, c.want)
			}
		})
	}
}
