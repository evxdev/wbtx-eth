// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script } from "forge-std/Script.sol";
import { console } from "forge-std/console.sol";
import { BTXOutpointRegistry } from "../contracts/BTXOutpointRegistry.sol";
import { RobinhoodWBTX } from "../contracts/RobinhoodWBTX.sol";
import { RobinhoodWBTXBridge } from "../contracts/RobinhoodWBTXBridge.sol";
import { IRobinhoodWBTX } from "../contracts/interfaces/IRobinhoodWBTX.sol";
import { IRobinhoodWBTXBridgeReader } from "../contracts/interfaces/IRobinhoodWBTXBridgeReader.sol";
import { IRobinhoodWBTXProofVerifier } from "../contracts/interfaces/IRobinhoodWBTXProofVerifier.sol";
import { IReserveGate } from "../contracts/interfaces/IReserveGate.sol";
import { ManualReserveGate } from "../contracts/reserve/ManualReserveGate.sol";
import { QuorumReserveGate } from "../contracts/reserve/QuorumReserveGate.sol";
import { EVXValidatorLightClient } from "../contracts/verifiers/EVXValidatorLightClient.sol";
import { RobinhoodWBTXCommitteeVerifier } from "../contracts/verifiers/RobinhoodWBTXCommitteeVerifier.sol";
import { RobinhoodWBTXEVXVerifier } from "../contracts/verifiers/RobinhoodWBTXEVXVerifier.sol";

/// @title DeployRobinhoodWBTX
/// @notice Deploys the full Robinhood Chain WBTX stack (token, outpoint registry,
///         reserve gate, committee + EVX-LC verifiers, bridge, light client)
///         under one of three explicit `RH_WBTX_MODE` deploy modes:
///         "dev" (default, off-mainnet only), "testnet", or "production".
/// @dev RH-WBTX-R6: Robinhood Chain mainnet (`block.chainid == 4663`) MUST select `production` —
///      any other mode reverts the entire deployment before a single contract
///      is constructed. Production additionally requires admin/deployer
///      separation, a timelock/multisig admin, a QuorumReserveGate (never
///      ManualReserveGate), and every operational cap to be pre-validated
///      nonzero — see the `production` require block below. Because
///      production always forces `admin != deployer`, the admin-only wiring
///      this script performs inline (role grants, `setLimits`, verifier
///      enablement, initial reserve report) can never run for a production
///      deploy; `ConfigureRobinhoodWBTX` (run by the admin/timelock itself)
///      completes that wiring out-of-band, and only it may mark a deployment
///      `productionWired: true`.
contract DeployRobinhoodWBTX is Script {
    uint256 internal constant ROBINHOOD_MAINNET = 4663;
    uint256 internal constant ROBINHOOD_TESTNET = 46630;

    enum DeployMode {
        Dev,
        Testnet,
        Production
    }

    /// @dev Bundled to avoid Solidity's 16-local-per-scope limit across the
    ///      many production-readiness inputs `_writeDeployment` must emit.
    struct DeploymentMeta {
        DeployMode mode;
        bool production;
        bool adminWiringExecuted;
        address admin;
        uint48 adminDelay;
        uint256 bridgeId;
        bool useQuorumReserve;
        uint64 windowCapSat;
        uint64 windowDuration;
        uint64 optimisticThresholdSat;
        uint64 guardianDelay;
        uint64 refundTimeout;
        uint64 rotationDelay;
        uint256 maxSupply;
    }

    function run() external {
        address deployer = tx.origin;
        DeployMode mode = _resolveMode();
        bool production = mode == DeployMode.Production;
        bool testnet = mode == DeployMode.Testnet;
        bool pilot = vm.envOr("RH_WBTX_PILOT", false);

        // RH-WBTX-R6: gate on mode FIRST, before any other env is even read —
        // a misconfigured Robinhood mainnet deploy must fail with THIS specific reason,
        // not an incidental one from a downstream fail-closed helper (e.g. the
        // committee-signer loader, which also fails closed on Robinhood mainnet).
        if (block.chainid == ROBINHOOD_MAINNET) {
            require(production, "robinhood mainnet requires RH_WBTX_MODE=production");
        }
        if (block.chainid == ROBINHOOD_TESTNET) {
            require(testnet || production, "robinhood testnet requires RH_WBTX_MODE=testnet or production");
        }

        address admin = vm.envOr("RH_WBTX_ADMIN", deployer);
        uint48 adminDelay = uint48(
            vm.envOr("RH_WBTX_ADMIN_DELAY", uint256((block.chainid == ROBINHOOD_MAINNET || production) ? 2 days : 0))
        );
        uint256 maxSupply = vm.envOr("RH_WBTX_MAX_SUPPLY", uint256(21_000_000 ether));
        uint256 bridgeId = vm.envOr("RH_WBTX_BRIDGE_ID", uint256(1));
        uint64 btxChainId = _envUint64("RH_WBTX_BTX_CHAIN_ID", 1001);
        uint64 reserveStaleness = _envUint64("RH_WBTX_RESERVE_STALENESS", 1 days);
        uint256 initialReserve = vm.envOr("RH_WBTX_INITIAL_RESERVE", uint256(1000 ether));

        address guardian = vm.envOr("RH_WBTX_GUARDIAN", admin);
        address pauser = vm.envOr("RH_WBTX_PAUSER", admin);
        uint256 threshold = vm.envOr("RH_WBTX_THRESHOLD", uint256(2));
        // RH-WBTX-R6: production requires a REAL committee signer set — same
        // fail-closed rule as Robinhood mainnet, now also enforced off-mainnet whenever
        // production mode is explicitly selected (e.g. a staging rehearsal).
        address[] memory signers = _loadSigners(block.chainid == ROBINHOOD_MAINNET || production);

        // Phase 2: EVX validator-set light client (see EVXValidatorLightClient
        // for why direct BTX SPV is rejected on Robinhood L1). 94212/94211 are the
        // real EVX mainnet/testnet chain ids (chain/config/chain-ids.json).
        uint64 evxChainId = _envUint64("RH_WBTX_EVX_CHAIN_ID", 94212);
        uint64 evxMaxCheckpointAge = _envUint64("RH_WBTX_EVX_MAX_CHECKPOINT_AGE", 1 days);
        address[] memory evxValidators = _loadEvxValidators(block.chainid == ROBINHOOD_MAINNET || production);

        uint64 windowCapSat = _envUint64("RH_WBTX_WINDOW_CAP_SAT", 100_000_000);
        uint64 windowDuration = _envUint64("RH_WBTX_WINDOW_DURATION", 1 days);
        uint64 optimisticThresholdSat = _envUint64("RH_WBTX_OPTIMISTIC_THRESHOLD_SAT", 10_000_000);
        uint64 guardianDelayVal = _envUint64("RH_WBTX_GUARDIAN_DELAY", 1 hours);
        uint64 refundTimeout = _envUint64("RH_WBTX_REFUND_TIMEOUT", 7 days);
        uint64 rotationDelayVal = _envUint64("RH_WBTX_ROTATION_DELAY", production ? 2 days : 0);

        uint256 reserveQuorum = vm.envOr("RH_WBTX_RESERVE_QUORUM", uint256(2));
        uint16 reserveDeviationBps = _envUint16("RH_WBTX_RESERVE_DEVIATION_BPS", 100);
        uint256 reserveOperationalBuffer = vm.envOr("RH_WBTX_RESERVE_OPERATIONAL_BUFFER", uint256(0));
        // X-3 (wBTX two-product reserve reconciliation): the EVX-side
        // WBTXCustodyCensus.custodyCommitment(ROBINHOOD_WRAPPER) value, once
        // computed and pinned by governance. Optional here — QuorumReserveGate
        // is fail-closed (isHealthy=false) until it is pinned, so an unset
        // value here simply defers minting-readiness to a follow-up
        // ConfigureRobinhoodWBTX (or a direct setCustodyCommitment) call rather
        // than blocking the deploy itself.
        bytes32 custodyCommitment = vm.envOr("RH_WBTX_CUSTODY_COMMITMENT", bytes32(0));

        // RH-WBTX-R6: testnet is a labeled pilot posture, not silent-dev — a
        // committee-only testnet deployment must be capped and explicitly
        // flagged so it can never be mistaken for a fully wired deployment.
        if (testnet) {
            require(pilot, "testnet requires RH_WBTX_PILOT label");
            require(windowCapSat != 0, "testnet window cap required");
        }

        // RH-WBTX-R6/R3-wiring: production fails closed on every operational
        // knob up front, before a single contract is constructed, so a
        // misconfigured env can never produce a partially-live production
        // deployment.
        if (production) {
            require(admin != deployer, "production admin must not be deployer");
            require(admin.code.length != 0, "production admin must be contract/timelock");
            require(adminDelay != 0, "production admin delay required");
            require(maxSupply != 0, "production max supply required");
            require(bridgeId <= type(uint64).max, "production bridge id exceeds producer range");
            require(initialReserve != 0, "production reserve required");
            require(reserveStaleness != 0, "production reserve staleness required");
            require(reserveQuorum >= 2, "production reserve quorum too low");
            require(windowCapSat != 0, "production window cap required");
            require(optimisticThresholdSat != 0, "production guardian threshold required");
            require(guardianDelayVal != 0, "production guardian delay required");
            require(refundTimeout != 0, "production refund timeout required");
            require(rotationDelayVal != 0, "production rotation delay required");
            require(threshold >= 3, "production committee threshold too low");
            require(signers.length >= threshold, "production signer threshold exceeds set");
            require(evxValidators.length >= 4, "production evx validator set too small");
            _rejectKnownDevSigners(signers);
            _rejectKnownDevEvxValidators(evxValidators);
        }

        string memory reserveKindEnv = vm.envOr("RH_WBTX_RESERVE_KIND", string("manual"));
        bool useQuorumReserve = keccak256(bytes(reserveKindEnv)) == keccak256(bytes("quorum"));
        if (production && !useQuorumReserve) {
            console.log("RH_WBTX_RESERVE_KIND forced to quorum for production mode");
            useQuorumReserve = true;
        }

        vm.startBroadcast();

        RobinhoodWBTX token = new RobinhoodWBTX(admin, adminDelay, maxSupply);
        BTXOutpointRegistry registry = new BTXOutpointRegistry(admin, adminDelay);
        IReserveGate reserve;
        if (useQuorumReserve) {
            QuorumReserveGate quorumReserve = new QuorumReserveGate(
                admin, adminDelay, reserveStaleness, reserveQuorum, reserveDeviationBps, reserveOperationalBuffer
            );
            reserve = IReserveGate(address(quorumReserve));
        } else {
            ManualReserveGate manualReserve = new ManualReserveGate(admin, adminDelay, reserveStaleness);
            reserve = IReserveGate(address(manualReserve));
        }
        RobinhoodWBTXCommitteeVerifier verifier =
            new RobinhoodWBTXCommitteeVerifier(admin, adminDelay, signers, threshold);
        RobinhoodWBTXBridge bridge = new RobinhoodWBTXBridge(
            IRobinhoodWBTX(address(token)),
            IRobinhoodWBTXProofVerifier(address(verifier)),
            reserve,
            registry,
            bridgeId,
            btxChainId,
            admin,
            adminDelay
        );
        EVXValidatorLightClient lightClient =
            new EVXValidatorLightClient(admin, adminDelay, evxChainId, 1, evxValidators, 1);
        RobinhoodWBTXEVXVerifier evxVerifier = new RobinhoodWBTXEVXVerifier(
            IRobinhoodWBTXBridgeReader(address(bridge)), lightClient, evxMaxCheckpointAge, btxChainId
        );

        bool adminWiringExecuted;
        if (admin == deployer) {
            token.setBridge(address(bridge));
            token.grantRole(token.PAUSER_ROLE(), pauser);
            token.grantRole(token.UNPAUSER_ROLE(), admin);
            token.grantRole(token.RESCUER_ROLE(), admin);
            registry.grantRole(registry.CLAIMER_ROLE(), address(bridge));

            if (useQuorumReserve) {
                QuorumReserveGate quorumReserve = QuorumReserveGate(address(reserve));
                quorumReserve.grantRole(quorumReserve.REPORTER_ROLE(), admin);
                if (custodyCommitment != bytes32(0)) {
                    quorumReserve.setCustodyCommitment(custodyCommitment);
                    // A single admin-submitted report can never reach a
                    // quorum >= 2 on its own; this only seeds round 1 so
                    // additional independent reporters (never admin in
                    // production — see ConfigureRobinhoodWBTX) can finish it.
                    quorumReserve.reportReserve(1, initialReserve, custodyCommitment);
                    console.log("QuorumReserveGate: round 1 seeded; quorum requires additional independent reporters");
                } else {
                    console.log(
                        "QuorumReserveGate: RH_WBTX_CUSTODY_COMMITMENT not set; skipping round-1 seed -- isHealthy stays fail-closed until a custody commitment is pinned (see ConfigureRobinhoodWBTX)"
                    );
                }
            } else {
                ManualReserveGate manualReserve = ManualReserveGate(address(reserve));
                manualReserve.grantRole(manualReserve.REPORTER_ROLE(), admin);
                manualReserve.reportReserve(initialReserve);
            }

            bridge.grantRole(bridge.PAUSER_ROLE(), pauser);
            bridge.grantRole(bridge.GUARDIAN_ROLE(), guardian);
            bridge.setLimits(windowCapSat, windowDuration, optimisticThresholdSat, guardianDelayVal, refundTimeout);
            bridge.setRotationDelay(rotationDelayVal);
            // Nothing is queued/pending on a fresh bridge, so this is always safe.
            bridge.setVerifier(bridge.PROOF_MODE_EVX_LC(), IRobinhoodWBTXProofVerifier(address(evxVerifier)));
            adminWiringExecuted = true;
        } else {
            console.log("Admin is not deployer; run ConfigureRobinhoodWBTX as admin/timelock.");
        }

        vm.stopBroadcast();

        _writeDeployment(
            DeploymentMeta({
                mode: mode,
                production: production,
                adminWiringExecuted: adminWiringExecuted,
                admin: admin,
                adminDelay: adminDelay,
                bridgeId: bridgeId,
                useQuorumReserve: useQuorumReserve,
                windowCapSat: windowCapSat,
                windowDuration: windowDuration,
                optimisticThresholdSat: optimisticThresholdSat,
                guardianDelay: guardianDelayVal,
                refundTimeout: refundTimeout,
                rotationDelay: rotationDelayVal,
                maxSupply: maxSupply
            }),
            token,
            registry,
            reserve,
            verifier,
            bridge,
            lightClient,
            evxVerifier
        );

        console.log("RobinhoodWBTX", address(token));
        console.log("BTXOutpointRegistry", address(registry));
        console.log("ReserveGate", address(reserve));
        console.log("RobinhoodWBTXCommitteeVerifier", address(verifier));
        console.log("RobinhoodWBTXBridge", address(bridge));
        console.log("EVXValidatorLightClient", address(lightClient));
        console.log("RobinhoodWBTXEVXVerifier", address(evxVerifier));
    }

    /// @notice RH-WBTX-R6: resolves and validates `RH_WBTX_MODE`. Mainnet
    ///         MUST resolve to `Production` — anything else reverts before any
    ///         env var specific to a mode is even consulted further.
    function _resolveMode() internal view returns (DeployMode mode) {
        string memory raw = vm.envOr("RH_WBTX_MODE", string("dev"));
        bytes32 h = keccak256(bytes(raw));
        if (h == keccak256(bytes("dev"))) {
            mode = DeployMode.Dev;
        } else if (h == keccak256(bytes("testnet"))) {
            mode = DeployMode.Testnet;
        } else if (h == keccak256(bytes("production"))) {
            mode = DeployMode.Production;
        } else {
            revert("unknown RH_WBTX_MODE (expected dev|testnet|production)");
        }
    }

    function _loadSigners(bool failClosed) internal view returns (address[] memory) {
        address[] memory tmp = new address[](10);
        uint256 n;
        for (uint256 i = 0; i < 10; i++) {
            address signer = vm.envOr(string.concat("RH_WBTX_SIGNER_", vm.toString(i)), address(0));
            if (signer == address(0)) break;
            tmp[n++] = signer;
        }
        if (n == 0) {
            require(!failClosed, "production/mainnet signer set required");
            address[] memory dev = new address[](3);
            dev[0] = vm.addr(uint256(keccak256("rh-wbtx-dev-signer-1")));
            dev[1] = vm.addr(uint256(keccak256("rh-wbtx-dev-signer-2")));
            dev[2] = vm.addr(uint256(keccak256("rh-wbtx-dev-signer-3")));
            return dev;
        }
        address[] memory out = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            out[i] = tmp[i];
        }
        return out;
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

    /// @dev Mirrors `_loadSigners`: real EVX validator addresses via
    ///      `RH_WBTX_EVX_VALIDATOR_N` env vars, falling back to 4 deterministic
    ///      dev validators unless `failClosed` (mainnet or production mode),
    ///      matching the committee signer loader's convention.
    function _loadEvxValidators(bool failClosed) internal view returns (address[] memory) {
        address[] memory tmp = new address[](64);
        uint256 n;
        for (uint256 i = 0; i < 64; i++) {
            address validator = vm.envOr(string.concat("RH_WBTX_EVX_VALIDATOR_", vm.toString(i)), address(0));
            if (validator == address(0)) break;
            tmp[n++] = validator;
        }
        if (n == 0) {
            require(!failClosed, "production/mainnet evx validator set required");
            address[] memory dev = new address[](4);
            dev[0] = vm.addr(uint256(keccak256("rh-wbtx-dev-evx-validator-1")));
            dev[1] = vm.addr(uint256(keccak256("rh-wbtx-dev-evx-validator-2")));
            dev[2] = vm.addr(uint256(keccak256("rh-wbtx-dev-evx-validator-3")));
            dev[3] = vm.addr(uint256(keccak256("rh-wbtx-dev-evx-validator-4")));
            _sortAddresses(dev);
            return dev;
        }
        address[] memory out = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            out[i] = tmp[i];
        }
        return out;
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

    function _sortAddresses(address[] memory addrs) internal pure {
        for (uint256 i = 0; i < addrs.length; i++) {
            for (uint256 j = i + 1; j < addrs.length; j++) {
                if (addrs[j] < addrs[i]) (addrs[i], addrs[j]) = (addrs[j], addrs[i]);
            }
        }
    }

    function _statusFor(DeployMode mode) internal pure returns (string memory) {
        if (mode == DeployMode.Production) return "production-candidate";
        if (mode == DeployMode.Testnet) return "testnet";
        return "local-dev";
    }

    /// @notice RH-WBTX-R9-emission: writes the deployment manifest, including
    ///         a runtime `extcodehash` per contract (bytecode fingerprint) and
    ///         the operational config this deploy validated. `ManualReserveGate`
    ///         is kept as a legacy alias key (pointing at whichever reserve
    ///         gate was actually deployed) for existing simulator tooling that
    ///         reads that key; `ReserveGate` is the canonical key going
    ///         forward (see `reserveKind` to distinguish manual vs quorum).
    function _writeDeployment(
        DeploymentMeta memory meta,
        RobinhoodWBTX token,
        BTXOutpointRegistry registry,
        IReserveGate reserve,
        RobinhoodWBTXCommitteeVerifier verifier,
        RobinhoodWBTXBridge bridge,
        EVXValidatorLightClient lightClient,
        RobinhoodWBTXEVXVerifier evxVerifier
    ) internal {
        bool productionWired = meta.production && meta.adminWiringExecuted;

        string memory root = "deployment";
        vm.serializeUint(root, "chainId", block.chainid);
        vm.serializeString(root, "status", _statusFor(meta.mode));
        vm.serializeBool(root, "productionWired", productionWired);
        vm.serializeString(
            root, "note", productionWired ? "" : "run ConfigureRobinhoodWBTX as admin/timelock to complete wiring"
        );
        vm.serializeUint(root, "deploymentBlock", block.number);
        vm.serializeAddress(root, "admin", meta.admin);
        vm.serializeUint(root, "adminDelay", meta.adminDelay);
        vm.serializeUint(root, "bridgeId", meta.bridgeId);
        vm.serializeString(root, "reserveKind", meta.useQuorumReserve ? "quorum" : "manual");

        string memory capsKey = "caps";
        vm.serializeUint(capsKey, "windowMintCapSat", meta.windowCapSat);
        vm.serializeUint(capsKey, "windowDuration", meta.windowDuration);
        vm.serializeUint(capsKey, "optimisticThresholdSat", meta.optimisticThresholdSat);
        vm.serializeUint(capsKey, "guardianDelay", meta.guardianDelay);
        vm.serializeUint(capsKey, "redeemRefundTimeout", meta.refundTimeout);
        vm.serializeUint(capsKey, "rotationDelay", meta.rotationDelay);
        string memory capsJson = vm.serializeUint(capsKey, "maxSupply", meta.maxSupply);
        vm.serializeString(root, "caps", capsJson);

        string memory contractsKey = "contracts";
        vm.serializeAddress(contractsKey, "RobinhoodWBTX", address(token));
        vm.serializeAddress(contractsKey, "BTXOutpointRegistry", address(registry));
        vm.serializeAddress(contractsKey, "ManualReserveGate", address(reserve));
        vm.serializeAddress(contractsKey, "ReserveGate", address(reserve));
        vm.serializeAddress(contractsKey, "RobinhoodWBTXCommitteeVerifier", address(verifier));
        vm.serializeAddress(contractsKey, "RobinhoodWBTXBridge", address(bridge));
        vm.serializeAddress(contractsKey, "EVXValidatorLightClient", address(lightClient));
        string memory contractsJson =
            vm.serializeAddress(contractsKey, "RobinhoodWBTXEVXVerifier", address(evxVerifier));
        vm.serializeString(root, "contracts", contractsJson);

        string memory codehashKey = "contractsCodehash";
        vm.serializeBytes32(codehashKey, "RobinhoodWBTX", address(token).codehash);
        vm.serializeBytes32(codehashKey, "BTXOutpointRegistry", address(registry).codehash);
        vm.serializeBytes32(codehashKey, "ReserveGate", address(reserve).codehash);
        vm.serializeBytes32(codehashKey, "RobinhoodWBTXCommitteeVerifier", address(verifier).codehash);
        vm.serializeBytes32(codehashKey, "RobinhoodWBTXBridge", address(bridge).codehash);
        vm.serializeBytes32(codehashKey, "EVXValidatorLightClient", address(lightClient).codehash);
        string memory codehashJson =
            vm.serializeBytes32(codehashKey, "RobinhoodWBTXEVXVerifier", address(evxVerifier).codehash);
        string memory finalJson = vm.serializeString(root, "contractsCodehash", codehashJson);

        string memory path = vm.envOr("RH_WBTX_DEPLOYMENT_OUT", string("simulator/.out/addresses.json"));
        vm.writeJson(finalJson, path);
    }

    function _envUint64(string memory key, uint256 defaultValue) internal view returns (uint64) {
        uint256 raw = vm.envOr(key, defaultValue);
        require(raw <= type(uint64).max, string.concat(key, " exceeds uint64"));
        return uint64(raw);
    }

    function _envUint16(string memory key, uint256 defaultValue) internal view returns (uint16) {
        uint256 raw = vm.envOr(key, defaultValue);
        require(raw <= type(uint16).max, string.concat(key, " exceeds uint16"));
        return uint16(raw);
    }
}
