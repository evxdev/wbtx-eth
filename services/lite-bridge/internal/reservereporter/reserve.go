// Package reservereporter implements B10 (lite-reserve-reporter):
// ARCHITECTURE.md B10, LITE-STANDALONE-BRIDGE-SPEC.md §7.12/§11.8. It
// reports the BTX reserve's wei-scale backing figure to QuorumReserveGate,
// converting satoshis to wei per the SAME 1e10 SAT_SCALE the bridge
// contracts use (spec correction #5: "Reserve reporter in wBTX WEI", not
// satoshis) -- the gate is an 18-decimal accounting surface, and reporting
// a raw satoshi count there would silently under-report backing by 1e10x.
package reservereporter

import (
	"math/big"
)

// SatScale is EthereumWBTX's satoshi->wei scale factor (1 BTX satoshi =
// 1e10 wBTX wei), matching SAT_SCALE across every wrapper contract. Kept
// as a local constant (not imported from pkg/canonical) so this package
// has no dependency on proof-producer for a single pinned constant.
const SatScale = 10_000_000_000

// SatToWei converts an 8-decimal satoshi amount to its 18-decimal wei
// value using big.Int arithmetic throughout (a uint64 satoshi count's wei
// value can exceed 2^64, so this must never be computed in a fixed-width
// Go integer type).
func SatToWei(sat uint64) *big.Int {
	return new(big.Int).Mul(new(big.Int).SetUint64(sat), big.NewInt(SatScale))
}

// Reading is one point-in-time BTX-and-Ethereum-side observation.
type Reading struct {
	// ReserveSat is the confirmed, spendable BTX reserve vault balance.
	ReserveSat uint64
	// TotalSupplyWei is wBTX.totalSupply() (already wei-scale on-chain).
	TotalSupplyWei *big.Int
	// QueuedMintSat is the sum of guardian-queued (not yet executed) mint
	// amounts. The lite build does not index the bridge's guardian mint
	// queue (residual, documented in the final report); callers may pass 0.
	QueuedMintSat uint64
	// PendingRedeemSat is the sum of requested-but-not-yet-fulfilled
	// redeem amounts (this module tracks this directly via
	// store.RedeemJobStore + store.ReleaseStore).
	PendingRedeemSat uint64
	// OperationalBufferWei mirrors QuorumReserveGate.operationalBufferWbtx
	// (read on-chain); nil is treated as zero.
	OperationalBufferWei *big.Int
}

// Evaluate computes the wei-scale availableBackingWbtx figure to report,
// and independently checks it against the EXACT liability formula
// QuorumReserveGate.isHealthy uses (postMintSupply + queuedMintWbtx +
// pendingRedeemWbtx + operationalBufferWbtx <= availableBackingWbtx), so a
// deficit is caught and alertable BEFORE reporting, not only discovered
// later via the gate's own view call.
func (r Reading) Evaluate() (availableBackingWei *big.Int, deficit bool, shortfallWei *big.Int) {
	availableBackingWei = SatToWei(r.ReserveSat)

	liabilities := new(big.Int)
	if r.TotalSupplyWei != nil {
		liabilities.Add(liabilities, r.TotalSupplyWei)
	}
	liabilities.Add(liabilities, SatToWei(r.QueuedMintSat))
	liabilities.Add(liabilities, SatToWei(r.PendingRedeemSat))
	if r.OperationalBufferWei != nil {
		liabilities.Add(liabilities, r.OperationalBufferWei)
	}

	if liabilities.Cmp(availableBackingWei) > 0 {
		shortfallWei = new(big.Int).Sub(liabilities, availableBackingWei)
		return availableBackingWei, true, shortfallWei
	}
	return availableBackingWei, false, big.NewInt(0)
}

// IsStale reports whether an on-chain reserve reading (lastUpdatedAt, unix
// seconds) has exceeded maxStalenessSeconds as of now (unix seconds) --
// mirroring QuorumReserveGate.isHealthy's own staleness check exactly
// (maxStalenessSeconds==0 disables the check, matching the contract's
// `staleAfter != 0` guard). lastUpdatedAt==0 (never reported) is always
// stale.
func IsStale(lastUpdatedAt, maxStalenessSeconds, nowUnix uint64) bool {
	if lastUpdatedAt == 0 {
		return true
	}
	if maxStalenessSeconds == 0 {
		return false
	}
	return nowUnix > lastUpdatedAt+maxStalenessSeconds
}
