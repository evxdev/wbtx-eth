// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script } from "forge-std/Script.sol";
import { BTXOutpointRegistry } from "../contracts/BTXOutpointRegistry.sol";
import { RobinhoodWBTX } from "../contracts/RobinhoodWBTX.sol";
import { RobinhoodWBTXBridge } from "../contracts/RobinhoodWBTXBridge.sol";
import { WBTXSettlement } from "../contracts/WBTXSettlement.sol";
import { IReserveGate } from "../contracts/interfaces/IReserveGate.sol";
import { EVXValidatorLightClient } from "../contracts/verifiers/EVXValidatorLightClient.sol";
import { RobinhoodWBTXCommitteeVerifier } from "../contracts/verifiers/RobinhoodWBTXCommitteeVerifier.sol";
import { RobinhoodWBTXEVXVerifier } from "../contracts/verifiers/RobinhoodWBTXEVXVerifier.sol";

/// @title ValidateRobinhoodWBTXReadiness
/// @notice Fail-closed readiness checks for a Robinhood Chain WBTX deployment.
/// @dev RH-WBTX-R6/R3: all checks live in `checkReadiness`, a `public view`
///      function taking plain addresses/flags rather than reading `vm.env*`
///      itself, so `RobinhoodWBTXDeployReadinessTest` can drive every
///      dev/testnet/production scenario directly against in-memory deployed
///      contracts. `run()` is an unchanged-behavior thin wrapper that reads
///      the same env vars it always has and delegates to `checkReadiness`.
contract ValidateRobinhoodWBTXReadiness is Script {
    uint256 internal constant ROBINHOOD_MAINNET = 4663;

    struct ExpectedCodehashes {
        bytes32 token;
        bytes32 bridge;
        bytes32 registry;
        bytes32 reserveGate;
        bytes32 committeeVerifier;
        bytes32 evxVerifier;
        bytes32 evxLightClient;
    }

    function run() external view {
        bool production = vm.envOr("RH_WBTX_PRODUCTION", false);
        bool pilot = vm.envOr("RH_WBTX_PILOT", false);
        address token = vm.envAddress("RH_WBTX_TOKEN");
        address bridge = vm.envAddress("RH_WBTX_BRIDGE");
        address registry = vm.envAddress("RH_WBTX_OUTPOINT_REGISTRY");

        // RH-WBTX-R9: bytecode-fingerprint pins. Expected hashes come from the
        // checked-in manifest's `contractsCodehash` object (see
        // DeployRobinhoodWBTX's `_writeDeployment`), not from this script.
        ExpectedCodehashes memory expected = ExpectedCodehashes({
            token: vm.envOr("RH_WBTX_EXPECTED_CODEHASH_TOKEN", bytes32(0)),
            bridge: vm.envOr("RH_WBTX_EXPECTED_CODEHASH_BRIDGE", bytes32(0)),
            registry: vm.envOr("RH_WBTX_EXPECTED_CODEHASH_REGISTRY", bytes32(0)),
            reserveGate: _envReserveCodehash(),
            committeeVerifier: vm.envOr("RH_WBTX_EXPECTED_CODEHASH_COMMITTEE_VERIFIER", bytes32(0)),
            evxVerifier: vm.envOr("RH_WBTX_EXPECTED_CODEHASH_EVX_VERIFIER", bytes32(0)),
            evxLightClient: vm.envOr("RH_WBTX_EXPECTED_CODEHASH_EVX_LIGHT_CLIENT", bytes32(0))
        });

        checkReadiness(token, bridge, registry, production, pilot, expected);

        // RH-WBTX-SETTLEMENT: WBTXSettlement is a companion contract deployed by a SEPARATE
        // script (`DeployWBTXSettlement.s.sol`) from a different manifest entry, so this whole
        // block is optional/additive — when `RH_WBTX_SETTLEMENT` is unset (the default, and the
        // only possibility for every pre-existing caller of this script), behavior is 100%
        // unchanged from before this block existed.
        address settlement = vm.envOr("RH_WBTX_SETTLEMENT", address(0));
        if (settlement != address(0)) {
            checkSettlementReadiness(
                settlement,
                token,
                bridge,
                production,
                _loadSettlementCounterAssets(),
                vm.envOr("RH_WBTX_EXPECTED_CODEHASH_SETTLEMENT", bytes32(0))
            );
        }
    }

    /// @notice The full readiness check, parameterized so it can be driven
    ///         directly from a test harness (see `RobinhoodWBTXDeployReadinessTest`)
    ///         without going through env vars or `vm.startPrank`-hostile script
    ///         entrypoints. Reverts on the first failed check; never mutates state.
    function checkReadiness(
        address tokenAddr,
        address bridgeAddr,
        address registryAddr,
        bool production,
        bool pilot,
        ExpectedCodehashes memory expected
    ) public view {
        RobinhoodWBTX token = RobinhoodWBTX(tokenAddr);
        RobinhoodWBTXBridge bridge = RobinhoodWBTXBridge(bridgeAddr);
        BTXOutpointRegistry registry = BTXOutpointRegistry(registryAddr);

        require(token.decimals() == 18, "bad decimals");
        require(token.SAT_SCALE() == 1e10, "bad token sat scale");
        require(bridge.SAT_SCALE() == 1e10, "bad bridge sat scale");
        require(address(bridge.token()) == address(token), "bridge token mismatch");
        require(address(bridge.outpointRegistry()) == address(registry), "registry mismatch");
        require(token.bridge() == address(bridge), "token bridge mismatch");
        require(token.hasRole(token.MINTER_ROLE(), address(bridge)), "bridge missing minter");
        require(token.hasRole(token.BURNER_ROLE(), address(bridge)), "bridge missing burner");
        require(registry.hasRole(registry.CLAIMER_ROLE(), address(bridge)), "bridge missing claimer");

        // RH-WBTX-R3-wiring: registry CLAIMER_ROLE must be scoped to the
        // bridge alone. Enumerating every possible holder isn't cheap on-chain,
        // so this is a best-effort check against the one other address that
        // would be a plausible (and dangerous) accidental grant: the
        // registry's own admin.
        address registryAdmin = registry.defaultAdmin();
        if (registryAdmin != address(bridge)) {
            require(!registry.hasRole(registry.CLAIMER_ROLE(), registryAdmin), "registry admin also holds claimer role");
        }

        IReserveGate reserve = bridge.reserveGate();
        require(address(reserve) != address(0), "reserve unset");
        require(
            reserve.isHealthy(token.totalSupply(), bridge.queuedMintWbtx(), bridge.pendingRedeemWbtx()),
            "reserve unhealthy"
        );

        address committeeVerifier = address(bridge.verifiers(bridge.PROOF_MODE_COMMITTEE()));
        address evxVerifierAddr = address(bridge.verifiers(bridge.PROOF_MODE_EVX_LC()));
        bool committeeEnabled = committeeVerifier != address(0);
        bool evxLcEnabled = evxVerifierAddr != address(0);
        require(committeeEnabled || evxLcEnabled, "no proof mode enabled");

        if (evxLcEnabled) {
            RobinhoodWBTXEVXVerifier evxVerifier = RobinhoodWBTXEVXVerifier(evxVerifierAddr);
            EVXValidatorLightClient lightClient = evxVerifier.lightClient();
            require(lightClient.quorum() >= 2, "evx light client quorum too low");
            require(lightClient.validators().length >= 4, "evx validator set too small");
            require(evxVerifier.maxCheckpointAge() != 0, "evx verifier checkpoint age unbounded");
        }

        // A lone COMMITTEE_V1 deployment with a weak threshold is a single-point
        // (or few-key) custody risk; fail closed rather than let it pass quietly.
        if (committeeEnabled && !evxLcEnabled) {
            require(RobinhoodWBTXCommitteeVerifier(committeeVerifier).threshold() >= 3, "committee threshold too low");
        }

        if (production) {
            require(block.chainid == ROBINHOOD_MAINNET, "production must be robinhood mainnet");
            require(token.defaultAdminDelay() != 0, "token admin delay zero");
            require(bridge.defaultAdminDelay() != 0, "bridge admin delay zero");
            require(token.maxSupply() != 0, "token max supply unlimited");
            require(bridge.bridgeId() <= type(uint64).max, "bridge id exceeds producer range");
            require(bridge.windowMintCapSat() != 0, "window cap unset");
            require(bridge.optimisticThresholdSat() != 0, "guardian threshold unset");
            require(bridge.guardianDelay() != 0, "guardian delay unset");
            require(bridge.rotationDelay() != 0, "rotation delay unset");
            if (committeeEnabled) require(committeeVerifier.code.length != 0, "committee verifier has no code");
            if (evxLcEnabled) require(evxVerifierAddr.code.length != 0, "evx verifier has no code");
            require(address(reserve).code.length != 0, "reserve has no code");
            require(reserve.lastUpdatedAt() != 0, "reserve never updated");

            // RH-WBTX-R6: admin must be a timelock/multisig, never an EOA —
            // for both the token and the bridge (they may in principle be
            // administered separately).
            require(token.defaultAdmin().code.length != 0, "token admin is EOA");
            require(bridge.defaultAdmin().code.length != 0, "bridge admin is EOA");

            // RH-WBTX-R6: a ManualReserveGate is a single-reporter trust
            // assumption; production must run a QuorumReserveGate unless
            // explicitly labeled a pilot. Detected via a staticcall to
            // `quorum()` (ManualReserveGate has no such function, so the call
            // reverts/returns no data and this treats it as manual).
            if (!_isQuorumReserveGate(address(reserve))) {
                require(pilot, "production requires QuorumReserveGate unless pilot");
            }

            // COMMITTEE_V1 is a pilot-scale posture. The unconditional
            // `windowMintCapSat != 0` check above already forces a capped mint
            // window for every production deployment; any enabled committee
            // lane additionally requires an explicit pilot opt-in.
            if (committeeEnabled) require(pilot, "committee prod requires pilot flag");

            // A prod EVX lane with an empty light client checkpoint has nothing
            // to verify mints/redeems against yet.
            if (evxLcEnabled) {
                RobinhoodWBTXEVXVerifier evxVerifier = RobinhoodWBTXEVXVerifier(evxVerifierAddr);
                require(evxVerifier.lightClient().latestHeight() != 0, "evx light client has no checkpoint");
            }

            // RH-WBTX-R7/R1: a mode wired to a verifier of the wrong trust
            // class defeats the class-pinning invariant enforced on the
            // set/stage paths; re-assert it here in case the wiring predates
            // that check (or the verifier's own code changed).
            if (committeeEnabled) {
                require(
                    RobinhoodWBTXCommitteeVerifier(committeeVerifier).proofTrustClass() == keccak256("COMMITTEE"),
                    "committee verifier wrong trust class"
                );
                require(
                    RobinhoodWBTXCommitteeVerifier(committeeVerifier).threshold() >= 3, "committee threshold too low"
                );
                _rejectKnownDevSigners(RobinhoodWBTXCommitteeVerifier(committeeVerifier).signers());
            }
            if (evxLcEnabled) {
                require(
                    RobinhoodWBTXEVXVerifier(evxVerifierAddr).proofTrustClass() == keccak256("EVX_VALIDATOR_LC"),
                    "evx verifier wrong trust class"
                );
                _rejectKnownDevEvxValidators(RobinhoodWBTXEVXVerifier(evxVerifierAddr).lightClient().validators());
            }

            // RH-WBTX-R9: production requires every active deployment
            // bytecode fingerprint to be pinned to the checked-in manifest.
            _requireCodehash(
                expected.token, tokenAddr.codehash, "token codehash expected unset", "token codehash mismatch"
            );
            _requireCodehash(
                expected.bridge, bridgeAddr.codehash, "bridge codehash expected unset", "bridge codehash mismatch"
            );
            _requireCodehash(
                expected.registry,
                registryAddr.codehash,
                "registry codehash expected unset",
                "registry codehash mismatch"
            );
            _requireCodehash(
                expected.reserveGate,
                address(reserve).codehash,
                "reserve codehash expected unset",
                "reserve codehash mismatch"
            );
            if (committeeEnabled) {
                _requireCodehash(
                    expected.committeeVerifier,
                    committeeVerifier.codehash,
                    "committee verifier codehash expected unset",
                    "committee verifier codehash mismatch"
                );
            }
            if (evxLcEnabled) {
                RobinhoodWBTXEVXVerifier evxVerifier = RobinhoodWBTXEVXVerifier(evxVerifierAddr);
                _requireCodehash(
                    expected.evxVerifier,
                    evxVerifierAddr.codehash,
                    "evx verifier codehash expected unset",
                    "evx verifier codehash mismatch"
                );
                _requireCodehash(
                    expected.evxLightClient,
                    address(evxVerifier.lightClient()).codehash,
                    "evx light client codehash expected unset",
                    "evx light client codehash mismatch"
                );
            }
        }
    }

    /// @notice Fail-closed readiness checks for a `WBTXSettlement` companion deployment,
    ///         parameterized the same way `checkReadiness` is so it can be driven directly from a
    ///         test harness. Reverts on the first failed check; never mutates state.
    /// @dev `expectedCounterAssets` is the operator's manifest-declared allowlist (there is no
    ///      on-chain enumeration of `counterAssetAllowed` — it is a plain mapping), so this checks
    ///      "every asset the operator says should be allowlisted actually is" rather than
    ///      discovering the allowlist from chain state.
    function checkSettlementReadiness(
        address settlementAddr,
        address expectedToken,
        address expectedBridge,
        bool production,
        address[] memory expectedCounterAssets,
        bytes32 expectedCodehash
    ) public view {
        WBTXSettlement settlement = WBTXSettlement(settlementAddr);

        require(address(settlement.wbtx()) == expectedToken, "settlement token mismatch");
        require(settlement.bridge() == expectedBridge, "settlement bridge mismatch");
        require(expectedCounterAssets.length != 0, "settlement allowlist empty");

        for (uint256 i = 0; i < expectedCounterAssets.length; i++) {
            address asset = expectedCounterAssets[i];
            require(asset != address(0), "settlement counter asset zero (ETH is implicitly allowed, never listed)");
            require(settlement.counterAssetAllowed(asset), "settlement counter asset not allowlisted");
            if (production) {
                require(!_isDevMockCounterAsset(asset), "production dev/test counter asset forbidden");
            }
        }

        if (production) {
            // RH-WBTX-R6-style: admin must be a timelock/multisig, never an EOA.
            require(settlement.defaultAdmin().code.length != 0, "settlement admin is EOA");
            require(settlement.defaultAdminDelay() != 0, "settlement admin delay zero");
            require(settlementAddr.code.length != 0, "settlement has no code");
            require(expectedBridge.code.length != 0, "settlement bridge is not a deployed contract");
            _requireCodehash(
                expectedCodehash,
                settlementAddr.codehash,
                "settlement codehash expected unset",
                "settlement codehash mismatch"
            );
        }
    }

    /// @dev Mirrors `DeployWBTXSettlement._loadConfiguredCounterAssets`'s env-var convention so the
    ///      same operator configuration can be re-checked here.
    function _loadSettlementCounterAssets() internal view returns (address[] memory) {
        address[] memory tmp = new address[](35);
        uint256 n;
        address usdc = vm.envOr("RH_WBTX_SETTLEMENT_USDC", address(0));
        if (usdc != address(0)) tmp[n++] = usdc;
        address usdt = vm.envOr("RH_WBTX_SETTLEMENT_USDT", address(0));
        if (usdt != address(0)) tmp[n++] = usdt;
        address wbtc = vm.envOr("RH_WBTX_SETTLEMENT_WBTC", address(0));
        if (wbtc != address(0)) tmp[n++] = wbtc;
        for (uint256 i = 0; i < 32; i++) {
            address asset = vm.envOr(string.concat("RH_WBTX_SETTLEMENT_COUNTERASSET_", vm.toString(i)), address(0));
            if (asset == address(0)) break;
            tmp[n++] = asset;
        }
        address[] memory out = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            out[i] = tmp[i];
        }
        return out;
    }

    /// @dev `DevMockUSDC`/`DevMockUSDT`/`DevMockWBTC` (contracts/mocks/DevCounterAssetMocks.sol)
    ///      expose `isDevMock() -> true`; real USDC/USDT/WBTC do not implement that selector, so
    ///      the staticcall reverts/returns no data and is treated as "not a dev mock" — mirrors the
    ///      `_isQuorumReserveGate`-style tolerant-staticcall convention already used in this file.
    function _isDevMockCounterAsset(address asset) internal view returns (bool) {
        (bool ok, bytes memory ret) = asset.staticcall(abi.encodeWithSignature("isDevMock()"));
        if (!ok || ret.length < 32) return false;
        return abi.decode(ret, (bool));
    }

    function _envReserveCodehash() internal view returns (bytes32 expected) {
        expected = vm.envOr("RH_WBTX_EXPECTED_CODEHASH_RESERVE_GATE", bytes32(0));
        if (expected == bytes32(0)) expected = vm.envOr("RH_WBTX_EXPECTED_CODEHASH_RESERVE", bytes32(0));
    }

    function _requireCodehash(bytes32 expected, bytes32 actual, string memory unsetReason, string memory mismatchReason)
        internal
        pure
    {
        require(expected != bytes32(0), unsetReason);
        require(actual == expected, mismatchReason);
    }

    function _rejectKnownDevSigners(address[] memory signers) internal pure {
        for (uint256 i = 0; i < signers.length; i++) {
            require(!_isKnownDevSigner(signers[i]), "production dev signer forbidden");
        }
    }

    function _isKnownDevSigner(address signer) internal pure returns (bool) {
        return signer == vm.addr(uint256(keccak256("rh-wbtx-dev-signer-1")))
            || signer == vm.addr(uint256(keccak256("rh-wbtx-dev-signer-2")))
            || signer == vm.addr(uint256(keccak256("rh-wbtx-dev-signer-3")));
    }

    function _rejectKnownDevEvxValidators(address[] memory validators) internal pure {
        for (uint256 i = 0; i < validators.length; i++) {
            require(!_isKnownDevEvxValidator(validators[i]), "production dev evx validator forbidden");
        }
    }

    function _isKnownDevEvxValidator(address validator) internal pure returns (bool) {
        return validator == vm.addr(uint256(keccak256("rh-wbtx-dev-evx-validator-1")))
            || validator == vm.addr(uint256(keccak256("rh-wbtx-dev-evx-validator-2")))
            || validator == vm.addr(uint256(keccak256("rh-wbtx-dev-evx-validator-3")))
            || validator == vm.addr(uint256(keccak256("rh-wbtx-dev-evx-validator-4")));
    }

    /// @dev `QuorumReserveGate.quorum()` has no counterpart on `ManualReserveGate`;
    ///      a staticcall to a manual gate either reverts or returns no data, so
    ///      any non-success/short-return is treated as "manual".
    function _isQuorumReserveGate(address gate) internal view returns (bool) {
        (bool ok, bytes memory ret) = gate.staticcall(abi.encodeWithSignature("quorum()"));
        if (!ok || ret.length < 32) return false;
        return abi.decode(ret, (uint256)) >= 2;
    }
}
