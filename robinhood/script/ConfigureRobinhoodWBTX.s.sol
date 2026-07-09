// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Script } from "forge-std/Script.sol";
import { console } from "forge-std/console.sol";
import { BTXOutpointRegistry } from "../contracts/BTXOutpointRegistry.sol";
import { RobinhoodWBTX } from "../contracts/RobinhoodWBTX.sol";
import { RobinhoodWBTXBridge } from "../contracts/RobinhoodWBTXBridge.sol";
import { IRobinhoodWBTXProofVerifier } from "../contracts/interfaces/IRobinhoodWBTXProofVerifier.sol";
import { ManualReserveGate } from "../contracts/reserve/ManualReserveGate.sol";
import { QuorumReserveGate } from "../contracts/reserve/QuorumReserveGate.sol";

interface IConfigureRobinhoodWBTXAdminExecutor {
    function execute(address target, bytes calldata data) external returns (bytes memory);
}

/// @title ConfigureRobinhoodWBTX
/// @notice Post-deploy wiring script for a Robinhood Chain WBTX stack whose admin is
///         NOT its deployer — always the case for `RH_WBTX_MODE=production`
///         (see DeployRobinhoodWBTX / RH-WBTX-R6), since production requires
///         admin/deployer separation and therefore can never self-wire inline.
/// @dev Direct mode must be broadcast BY the admin. Contract-admin mode must
///      set `RH_WBTX_ADMIN_EXECUTOR=admin`, and the broadcaster must be
///      authorized by that executor/timelock/multisig. Every configured call
///      still reaches the token/bridge/registry/reserve with `msg.sender ==
///      admin`, so this exercises the real production handoff shape instead of
///      granting admin powers to the deployer. Idempotent: individual steps are
///      skipped once already done (`setBridge`, `setVerifier`, role grants —
///      OZ `grantRole` is itself a no-op if already held), and the whole run
///      refuses outright if the bridge already looks fully wired, so it can
///      never silently re-rotate a live verifier/reserve gate/limits.
///
///      IMPORTANT: `vm.startBroadcast`/`stopBroadcast` cheatcode state is NOT
///      rolled back by a Solidity revert (unlike EVM state), so ANY revert
///      between `startBroadcast()` and `stopBroadcast()` leaves broadcasting
///      "stuck on" for the rest of the process — poisoning every subsequent
///      script/test in the same run with "a broadcast is active already".
///      Every condition that can revert (reserve reporter set configured,
///      refund timeout nonzero, EVX verifier class correct) is therefore
///      validated BEFORE `startBroadcast()`, never inside it.
contract ConfigureRobinhoodWBTX is Script {
    error NotAdmin();
    error AlreadyWired();
    error ReserveReporterSetRequired();
    error InvalidReserveReporterSet();
    error InvalidRefundTimeout();
    error InvalidEvxVerifier();

    struct Deployed {
        RobinhoodWBTX token;
        RobinhoodWBTXBridge bridge;
        BTXOutpointRegistry registry;
        address reserveGate;
        address evxVerifier;
    }

    struct Settings {
        address guardian;
        address pauser;
        uint64 windowCapSat;
        uint64 windowDuration;
        uint64 optimisticThresholdSat;
        uint64 guardianDelay;
        uint64 refundTimeout;
        uint64 rotationDelay;
        uint256 initialReserve;
        // X-3 (wBTX two-product reserve reconciliation): the EVX-side
        // WBTXCustodyCensus.custodyCommitment(ROBINHOOD_WRAPPER) value. Optional --
        // QuorumReserveGate.isHealthy is fail-closed until this is pinned, so
        // leaving it unset here simply means minting stays gated pending a
        // later `setCustodyCommitment` call, never a silent bypass.
        bytes32 custodyCommitment;
        bool isQuorumGate;
        bool wireEvxVerifier;
        bool production;
        bool pilot;
        bool disableCommitteeVerifier;
    }

    function run() external {
        address broadcaster = tx.origin;

        Deployed memory deployed = Deployed({
            token: RobinhoodWBTX(vm.envAddress("RH_WBTX_TOKEN")),
            bridge: RobinhoodWBTXBridge(vm.envAddress("RH_WBTX_BRIDGE")),
            registry: BTXOutpointRegistry(vm.envAddress("RH_WBTX_OUTPOINT_REGISTRY")),
            reserveGate: vm.envAddress("RH_WBTX_RESERVE_GATE"),
            evxVerifier: vm.envOr("RH_WBTX_EVX_VERIFIER", address(0))
        });

        address admin = deployed.token.defaultAdmin();
        if (deployed.bridge.defaultAdmin() != admin) revert NotAdmin();
        if (deployed.registry.defaultAdmin() != admin) revert NotAdmin();

        bool production = _isProductionMode();
        bool pilot = vm.envOr("RH_WBTX_PILOT", false);

        Settings memory settings = Settings({
            guardian: vm.envOr("RH_WBTX_GUARDIAN", admin),
            pauser: vm.envOr("RH_WBTX_PAUSER", admin),
            windowCapSat: _envUint64("RH_WBTX_WINDOW_CAP_SAT", 100_000_000),
            windowDuration: _envUint64("RH_WBTX_WINDOW_DURATION", 1 days),
            optimisticThresholdSat: _envUint64("RH_WBTX_OPTIMISTIC_THRESHOLD_SAT", 10_000_000),
            guardianDelay: _envUint64("RH_WBTX_GUARDIAN_DELAY", 1 hours),
            refundTimeout: _envUint64("RH_WBTX_REFUND_TIMEOUT", 7 days),
            rotationDelay: _envUint64("RH_WBTX_ROTATION_DELAY", 2 days),
            initialReserve: vm.envOr("RH_WBTX_INITIAL_RESERVE", uint256(1000 ether)),
            custodyCommitment: vm.envOr("RH_WBTX_CUSTODY_COMMITMENT", bytes32(0)),
            isQuorumGate: false,
            wireEvxVerifier: false,
            production: production,
            pilot: pilot,
            disableCommitteeVerifier: false
        });

        if (_alreadyWired(
                deployed.token,
                deployed.bridge,
                deployed.registry,
                deployed.evxVerifier,
                settings.production,
                settings.pilot,
                settings.windowCapSat
            )) {
            revert AlreadyWired();
        }

        // Everything below this point can revert; `bridge.setLimits` itself
        // would reject a zero refund timeout, but only AFTER broadcasting has
        // started — pre-check here so that path never reverts mid-broadcast.
        if (settings.refundTimeout == 0) revert InvalidRefundTimeout();

        bool directAdmin = admin == broadcaster;
        IConfigureRobinhoodWBTXAdminExecutor executor;
        address executorAddr;
        if (!directAdmin) {
            executorAddr = vm.envOr("RH_WBTX_ADMIN_EXECUTOR", address(0));
            if (executorAddr != admin || executorAddr.code.length == 0) revert NotAdmin();
            executor = IConfigureRobinhoodWBTXAdminExecutor(executorAddr);
        }

        // RH-WBTX-R3-wiring: resolve the reserve gate's concrete type and
        // (for QuorumReserveGate) validate the configured reporter set BEFORE
        // broadcasting — see the dangling-broadcast warning above.
        uint256 reserveQuorum;
        (settings.isQuorumGate, reserveQuorum) = _quorumReserveGateQuorum(deployed.reserveGate);
        address[] memory reporters;
        if (settings.isQuorumGate) {
            reporters = _loadReserveReporters(admin, executorAddr, reserveQuorum);
        }

        // RH-WBTX-R7: pre-validate the EVX verifier's trust class here too —
        // `bridge.setVerifier` enforces the same class-pinning invariant
        // on-chain, but again only after broadcasting has started.
        settings.wireEvxVerifier = deployed.evxVerifier != address(0)
            && address(deployed.bridge.verifiers(deployed.bridge.PROOF_MODE_EVX_LC())) == address(0);
        if (settings.wireEvxVerifier) {
            if (deployed.evxVerifier.code.length == 0) revert InvalidEvxVerifier();
            try IRobinhoodWBTXProofVerifier(deployed.evxVerifier).proofTrustClass() returns (bytes32 class_) {
                if (class_ != deployed.bridge.VERIFIER_CLASS_EVX_LC()) revert InvalidEvxVerifier();
            } catch {
                revert InvalidEvxVerifier();
            }
        }
        address evxVerifierAfter = settings.wireEvxVerifier
            ? deployed.evxVerifier
            : address(deployed.bridge.verifiers(deployed.bridge.PROOF_MODE_EVX_LC()));
        bool cappedPilot = settings.pilot && settings.windowCapSat != 0;
        if (settings.production && !cappedPilot && evxVerifierAfter == address(0)) revert InvalidEvxVerifier();
        settings.disableCommitteeVerifier = settings.production && !cappedPilot && evxVerifierAfter != address(0)
            && address(deployed.bridge.verifiers(deployed.bridge.PROOF_MODE_COMMITTEE())) != address(0);

        vm.startBroadcast();
        _configure(executor, directAdmin, deployed, settings, reporters);
        vm.stopBroadcast();

        console.log("ConfigureRobinhoodWBTX: wiring complete for admin", admin);
        console.log("ConfigureRobinhoodWBTX: bridge", address(deployed.bridge));
    }

    function _loadReserveReporters(address admin, address executorAddr, uint256 quorum)
        private
        view
        returns (address[] memory out)
    {
        address[] memory tmp = new address[](32);
        uint256 n;
        for (uint256 i = 0; i < 32; i++) {
            address reporter = vm.envOr(string.concat("RH_WBTX_RESERVE_REPORTER_", vm.toString(i)), address(0));
            if (reporter == address(0)) break;
            if (reporter == admin || (executorAddr != address(0) && reporter == executorAddr)) {
                revert InvalidReserveReporterSet();
            }
            for (uint256 j = 0; j < n; j++) {
                if (tmp[j] == reporter) revert InvalidReserveReporterSet();
            }
            tmp[n++] = reporter;
        }
        if (n == 0) revert ReserveReporterSetRequired();
        if (n < quorum) revert InvalidReserveReporterSet();
        out = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            out[i] = tmp[i];
        }
    }

    function _quorumReserveGateQuorum(address gate) private view returns (bool isQuorumGate, uint256 quorum) {
        (bool ok, bytes memory ret) = gate.staticcall(abi.encodeWithSignature("quorum()"));
        if (!ok || ret.length < 32) return (false, 0);
        quorum = abi.decode(ret, (uint256));
        return (true, quorum);
    }

    function _isProductionMode() private view returns (bool) {
        if (vm.envOr("RH_WBTX_PRODUCTION", false)) return true;
        string memory mode = vm.envOr("RH_WBTX_MODE", string(""));
        return keccak256(bytes(mode)) == keccak256(bytes("production"));
    }

    function _call(IConfigureRobinhoodWBTXAdminExecutor executor, bool directAdmin, address target, bytes memory data)
        private
    {
        if (directAdmin) {
            (bool ok, bytes memory ret) = target.call(data);
            if (!ok) _bubble(ret);
        } else {
            executor.execute(target, data);
        }
    }

    function _bubble(bytes memory ret) private pure {
        if (ret.length == 0) revert();
        assembly {
            revert(add(ret, 32), mload(ret))
        }
    }

    function _configureCore(
        IConfigureRobinhoodWBTXAdminExecutor executor,
        bool directAdmin,
        Deployed memory deployed,
        Settings memory settings
    ) private {
        if (deployed.token.bridge() == address(0)) {
            _call(
                executor,
                directAdmin,
                address(deployed.token),
                abi.encodeCall(deployed.token.setBridge, (address(deployed.bridge)))
            );
        }
        _call(
            executor,
            directAdmin,
            address(deployed.token),
            abi.encodeCall(deployed.token.grantRole, (deployed.token.PAUSER_ROLE(), settings.pauser))
        );
        _call(
            executor,
            directAdmin,
            address(deployed.token),
            abi.encodeCall(deployed.token.grantRole, (deployed.token.UNPAUSER_ROLE(), deployed.token.defaultAdmin()))
        );
        _call(
            executor,
            directAdmin,
            address(deployed.token),
            abi.encodeCall(deployed.token.grantRole, (deployed.token.RESCUER_ROLE(), deployed.token.defaultAdmin()))
        );
        _call(
            executor,
            directAdmin,
            address(deployed.registry),
            abi.encodeCall(deployed.registry.grantRole, (deployed.registry.CLAIMER_ROLE(), address(deployed.bridge)))
        );
        _call(
            executor,
            directAdmin,
            address(deployed.bridge),
            abi.encodeCall(deployed.bridge.grantRole, (deployed.bridge.PAUSER_ROLE(), settings.pauser))
        );
        _call(
            executor,
            directAdmin,
            address(deployed.bridge),
            abi.encodeCall(deployed.bridge.grantRole, (deployed.bridge.GUARDIAN_ROLE(), settings.guardian))
        );
        _call(
            executor,
            directAdmin,
            address(deployed.bridge),
            abi.encodeCall(
                deployed.bridge.setLimits,
                (
                    settings.windowCapSat,
                    settings.windowDuration,
                    settings.optimisticThresholdSat,
                    settings.guardianDelay,
                    settings.refundTimeout
                )
            )
        );
        _call(
            executor,
            directAdmin,
            address(deployed.bridge),
            abi.encodeCall(deployed.bridge.setRotationDelay, (settings.rotationDelay))
        );
    }

    function _configureReserve(
        IConfigureRobinhoodWBTXAdminExecutor executor,
        bool directAdmin,
        address reserveGateAddr,
        uint256 initialReserve,
        bytes32 custodyCommitment,
        bool isQuorumGate,
        address[] memory reporters
    ) private {
        if (isQuorumGate) {
            QuorumReserveGate quorumGate = QuorumReserveGate(reserveGateAddr);
            bytes32 reporterRole = quorumGate.REPORTER_ROLE();
            for (uint256 i = 0; i < reporters.length; i++) {
                _call(
                    executor,
                    directAdmin,
                    reserveGateAddr,
                    abi.encodeCall(quorumGate.grantRole, (reporterRole, reporters[i]))
                );
            }
            // X-3: pin the custody commitment if supplied and NOT already
            // pinned (idempotent re-run). An already-pinned (nonzero) value
            // is left untouched here even if it differs from the supplied
            // one -- rotating an existing pin is a deliberate, explicit
            // governance action (`setCustodyCommitment` directly), not
            // something this idempotent configure flow should perform.
            if (custodyCommitment != bytes32(0) && quorumGate.custodyCommitment() == bytes32(0)) {
                _call(
                    executor,
                    directAdmin,
                    reserveGateAddr,
                    abi.encodeCall(quorumGate.setCustodyCommitment, (custodyCommitment))
                );
            }
        } else {
            ManualReserveGate manualGate = ManualReserveGate(reserveGateAddr);
            _call(
                executor,
                directAdmin,
                reserveGateAddr,
                abi.encodeCall(manualGate.grantRole, (manualGate.REPORTER_ROLE(), manualGate.defaultAdmin()))
            );
            if (manualGate.lastUpdatedAt() == 0) {
                _call(
                    executor, directAdmin, reserveGateAddr, abi.encodeCall(manualGate.reportReserve, (initialReserve))
                );
            }
        }
    }

    function _configure(
        IConfigureRobinhoodWBTXAdminExecutor executor,
        bool directAdmin,
        Deployed memory deployed,
        Settings memory settings,
        address[] memory reporters
    ) private {
        _configureCore(executor, directAdmin, deployed, settings);
        _configureReserve(
            executor,
            directAdmin,
            deployed.reserveGate,
            settings.initialReserve,
            settings.custodyCommitment,
            settings.isQuorumGate,
            reporters
        );
        if (settings.wireEvxVerifier) {
            _call(
                executor,
                directAdmin,
                address(deployed.bridge),
                abi.encodeCall(
                    deployed.bridge.setVerifier,
                    (deployed.bridge.PROOF_MODE_EVX_LC(), IRobinhoodWBTXProofVerifier(deployed.evxVerifier))
                )
            );
        }
        if (settings.disableCommitteeVerifier) {
            _call(
                executor,
                directAdmin,
                address(deployed.bridge),
                abi.encodeCall(
                    deployed.bridge.setVerifier,
                    (deployed.bridge.PROOF_MODE_COMMITTEE(), IRobinhoodWBTXProofVerifier(address(0)))
                )
            );
        }
    }

    /// @dev Idempotency guard: only signals covered by this script's own
    ///      state-changing calls (never reserve-round finalization, which
    ///      depends on off-script independent reporters and would otherwise
    ///      make this check permanently false-negative for QuorumReserveGate).
    function _alreadyWired(
        RobinhoodWBTX token,
        RobinhoodWBTXBridge bridge,
        BTXOutpointRegistry registry,
        address evxVerifierAddr,
        bool production,
        bool pilot,
        uint64 windowCapSat
    ) private view returns (bool) {
        if (token.bridge() != address(bridge)) return false;
        if (!registry.hasRole(registry.CLAIMER_ROLE(), address(bridge))) return false;
        if (bridge.rotationDelay() == 0) return false;
        if (evxVerifierAddr != address(0) && address(bridge.verifiers(bridge.PROOF_MODE_EVX_LC())) != evxVerifierAddr) {
            return false;
        }
        bool cappedPilot = pilot && windowCapSat != 0;
        if (production && !cappedPilot && address(bridge.verifiers(bridge.PROOF_MODE_COMMITTEE())) != address(0)) {
            return false;
        }
        return true;
    }

    function _envUint64(string memory key, uint256 defaultValue) private view returns (uint64) {
        uint256 raw = vm.envOr(key, defaultValue);
        require(raw <= type(uint64).max, string.concat(key, " exceeds uint64"));
        return uint64(raw);
    }
}
