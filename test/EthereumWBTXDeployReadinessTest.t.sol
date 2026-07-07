// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { BTXOutpointRegistry } from "../contracts/BTXOutpointRegistry.sol";
import { EthereumWBTX } from "../contracts/EthereumWBTX.sol";
import { EthereumWBTXBridge } from "../contracts/EthereumWBTXBridge.sol";
import { IEthereumWBTX } from "../contracts/interfaces/IEthereumWBTX.sol";
import { IEthereumWBTXBridgeReader } from "../contracts/interfaces/IEthereumWBTXBridgeReader.sol";
import { IEthereumWBTXProofVerifier } from "../contracts/interfaces/IEthereumWBTXProofVerifier.sol";
import { IReserveGate } from "../contracts/interfaces/IReserveGate.sol";
import { ManualReserveGate } from "../contracts/reserve/ManualReserveGate.sol";
import { QuorumReserveGate } from "../contracts/reserve/QuorumReserveGate.sol";
import { EVXValidatorLightClient } from "../contracts/verifiers/EVXValidatorLightClient.sol";
import { EthereumWBTXCommitteeVerifier } from "../contracts/verifiers/EthereumWBTXCommitteeVerifier.sol";
import { EthereumWBTXEVXVerifier } from "../contracts/verifiers/EthereumWBTXEVXVerifier.sol";
import { ConfigureEthereumWBTX } from "../script/ConfigureEthereumWBTX.s.sol";
import { DeployEthereumWBTX } from "../script/DeployEthereumWBTX.s.sol";
import { SimulatorAdminExecutor } from "../script/SimulatorAdminExecutor.s.sol";
import { ValidateEthereumWBTXReadiness } from "../script/ValidateEthereumWBTXReadiness.s.sol";

/// @notice Stand-in for a timelock/multisig: has code, no functions needed —
///         `checkReadiness`/Deploy's production requires only ever inspect
///         `.code.length`, never call into the admin.
contract TimelockStub { }

/// @title EthereumWBTXDeployReadinessTest
/// @notice ETH-WBTX-R6/R3/R9: covers (1) DeployEthereumWBTX's mode-gating
///         requires by actually running the script (`vm.setEnv` + `.run()`),
///         and (2) ValidateEthereumWBTXReadiness's full FAIL/PASS matrix by
///         calling its refactored `checkReadiness` directly against
///         purpose-built contract rigs — the approach the spec explicitly
///         sanctions when driving `run()` end-to-end per scenario would be
///         awkward (production forces `admin != deployer`, so `run()` itself
///         can never reach a "fully wired" state to hand off to readiness).
/// @dev `vm.setEnv` mutates REAL process env vars, which (a) persist across
///      test functions (NOT reset by Forge's per-test EVM snapshot) and (b)
///      are shared across `forge test`'s parallel test-function execution
///      within one contract. Every `ETH_WBTX_*`-env-driven scenario is
///      therefore consolidated into a SINGLE test function per script
///      (`test_deploy_modeGatingAndWiring`, `test_configure_wiringScenarios`)
///      so its env mutations can never race another test function's —
///      splitting them into one-scenario-per-`test_` functions measurably
///      produced cross-test env leakage/races in practice. The `checkReadiness`
///      rig-based tests below do NOT touch env vars (each builds its own fresh
///      contracts), so they stay one-scenario-per-function safely.
contract EthereumWBTXDeployReadinessTest is Test {
    uint64 internal constant BTX_CHAIN_ID = 1001;
    uint64 internal constant EVX_CHAIN_ID = 94212;

    ValidateEthereumWBTXReadiness internal readiness;
    TimelockStub internal timelockStub;
    address internal eoaAdmin = address(0xE0A);

    address internal reporter1 = address(0x1001);
    address internal reporter2 = address(0x1002);

    struct Rig {
        EthereumWBTX token;
        EthereumWBTXBridge bridge;
        BTXOutpointRegistry registry;
        address reserveGate;
        address committeeVerifier;
        address evxVerifier;
        address evxLightClient;
    }

    struct RigParams {
        address admin;
        uint48 adminDelay;
        uint256 maxSupply;
        bool useQuorumReserve;
        bool reserveStale;
        bool grantClaimerToBridge;
        uint256 committeeThreshold;
        bool enableCommittee;
        bool useDevCommitteeSigners;
        bool enableEvxLc;
        bool useDevEvxValidators;
        bool evxLcHasCheckpoint;
        uint64 windowCapSat;
        uint64 optimisticThresholdSat;
        uint64 guardianDelay;
        uint64 refundTimeout;
        uint64 rotationDelay;
        uint256 bridgeId;
    }

    function setUp() public {
        readiness = new ValidateEthereumWBTXReadiness();
        timelockStub = new TimelockStub();
        vm.createDir("simulator/.out", true);
        _resetAllEnv();
    }

    // =====================================================================
    // DeployEthereumWBTX — ETH-WBTX-R6 mode gating (single consolidated test;
    // see contract-level @dev for why).
    // =====================================================================

    function test_deploy_modeGatingAndWiring() public {
        // 1. Unknown mode reverts.
        vm.setEnv("ETH_WBTX_MODE", "bogus");
        _expectDeployRevert("unknown ETH_WBTX_MODE (expected dev|testnet|production)");

        // 2. Mainnet must select production mode.
        _resetAllEnv();
        vm.chainId(1);
        _expectDeployRevert("mainnet requires ETH_WBTX_MODE=production");
        vm.chainId(31337);

        // 3. Testnet requires the pilot label.
        _resetAllEnv();
        vm.setEnv("ETH_WBTX_MODE", "testnet");
        _expectDeployRevert("testnet requires ETH_WBTX_PILOT label");

        // 4. Testnet requires a nonzero window cap.
        _resetAllEnv();
        vm.setEnv("ETH_WBTX_MODE", "testnet");
        vm.setEnv("ETH_WBTX_PILOT", "true");
        vm.setEnv("ETH_WBTX_WINDOW_CAP_SAT", "0");
        _expectDeployRevert("testnet window cap required");

        // 5. Testnet PASSES (admin == deployer wires inline; manual reserve default).
        _resetAllEnv();
        vm.setEnv("ETH_WBTX_MODE", "testnet");
        vm.setEnv("ETH_WBTX_PILOT", "true");
        string memory testnetPath = "simulator/.out/test-testnet-pass.json";
        vm.setEnv("ETH_WBTX_DEPLOYMENT_OUT", testnetPath);
        new DeployEthereumWBTX().run();
        {
            string memory json = vm.readFile(testnetPath);
            assertEq(vm.parseJsonString(json, ".status"), "testnet");
            assertEq(vm.parseJsonString(json, ".reserveKind"), "manual");
            assertFalse(vm.parseJsonBool(json, ".productionWired"));
            address deployedToken = vm.parseJsonAddress(json, ".contracts.EthereumWBTX");
            assertTrue(EthereumWBTX(deployedToken).bridge() != address(0));
        }

        // 6. Production requires admin != deployer.
        _resetAllEnv();
        _setProductionBaselineEnv(DEFAULT_SENDER);
        _expectDeployRevert("production admin must not be deployer");

        // 7. Production requires admin to be a contract (not an EOA).
        _resetAllEnv();
        _setProductionBaselineEnv(eoaAdmin);
        _expectDeployRevert("production admin must be contract/timelock");

        // 8. Production requires a nonzero admin delay.
        _resetAllEnv();
        _setProductionBaselineEnv(address(timelockStub));
        vm.setEnv("ETH_WBTX_ADMIN_DELAY", "0");
        _expectDeployRevert("production admin delay required");

        // 9. Production requires a nonzero max supply.
        _resetAllEnv();
        _setProductionBaselineEnv(address(timelockStub));
        vm.setEnv("ETH_WBTX_MAX_SUPPLY", "0");
        _expectDeployRevert("production max supply required");

        // 10. Production requires a nonzero window cap.
        _resetAllEnv();
        _setProductionBaselineEnv(address(timelockStub));
        vm.setEnv("ETH_WBTX_WINDOW_CAP_SAT", "0");
        _expectDeployRevert("production window cap required");

        // 11. Production requires a nonzero rotation delay.
        _resetAllEnv();
        _setProductionBaselineEnv(address(timelockStub));
        vm.setEnv("ETH_WBTX_ROTATION_DELAY", "0");
        _expectDeployRevert("production rotation delay required");

        // 12. Production rejects the weak/default committee threshold.
        _resetAllEnv();
        _setProductionBaselineEnv(address(timelockStub));
        vm.setEnv("ETH_WBTX_THRESHOLD", "2");
        _expectDeployRevert("production committee threshold too low");

        // 13. Production rejects known deterministic dev committee signers.
        _resetAllEnv();
        _setProductionBaselineEnv(address(timelockStub));
        vm.setEnv("ETH_WBTX_SIGNER_0", vm.toString(_knownDevCommitteeSigner(0)));
        _expectDeployRevert("production dev signer forbidden");

        // 14. Production rejects known deterministic dev EVX validators.
        _resetAllEnv();
        _setProductionBaselineEnv(address(timelockStub));
        (uint256[] memory devValidatorPks,) = _knownDevEvxValidatorSet();
        vm.setEnv("ETH_WBTX_EVX_VALIDATOR_0", vm.toString(vm.addr(devValidatorPks[0])));
        _expectDeployRevert("production dev evx validator forbidden");

        // 15. Production forces QuorumReserveGate even if manual was requested; PASSES.
        _resetAllEnv();
        _setProductionBaselineEnv(address(timelockStub));
        vm.setEnv("ETH_WBTX_BRIDGE_ID", "18446744073709551616");
        _expectDeployRevert("production bridge id exceeds producer range");

        // 16. Production forces QuorumReserveGate even if manual was requested; PASSES.
        _resetAllEnv();
        _setProductionBaselineEnv(address(timelockStub));
        vm.setEnv("ETH_WBTX_RESERVE_KIND", "manual");
        string memory prodPath = "simulator/.out/test-production-baseline.json";
        new DeployEthereumWBTX().run();
        {
            string memory json = vm.readFile(prodPath);
            assertEq(vm.parseJsonString(json, ".status"), "production-candidate");
            assertEq(vm.parseJsonString(json, ".reserveKind"), "quorum");
            // production always forces admin != deployer, so the inline
            // admin-wiring branch never runs — ConfigureEthereumWBTX finishes it.
            assertFalse(vm.parseJsonBool(json, ".productionWired"));
            assertTrue(bytes(vm.parseJsonString(json, ".note")).length != 0);
            address deployedToken = vm.parseJsonAddress(json, ".contracts.EthereumWBTX");
            bytes32 tokenCodehash = vm.parseJsonBytes32(json, ".contractsCodehash.EthereumWBTX");
            assertEq(tokenCodehash, address(deployedToken).codehash);
        }

        // 17. Dev default deploy still succeeds unchanged.
        _resetAllEnv();
        string memory devPath = "simulator/.out/test-dev-default.json";
        vm.setEnv("ETH_WBTX_DEPLOYMENT_OUT", devPath);
        new DeployEthereumWBTX().run();
        {
            string memory json = vm.readFile(devPath);
            assertEq(vm.parseJsonString(json, ".status"), "local-dev");
            assertEq(vm.parseJsonString(json, ".reserveKind"), "manual");
            assertFalse(vm.parseJsonBool(json, ".productionWired"));
        }

        // ---------------------------------------------------------------
        // ConfigureEthereumWBTX scenarios continue in THIS SAME test
        // function — see contract-level @dev: it also drives `vm.setEnv`,
        // so it must never run concurrently with the DeployEthereumWBTX
        // scenarios above (a separate `test_` function IS run concurrently
        // by `forge test` and races on the shared process env).
        // ---------------------------------------------------------------

        // 14. Reverts if the broadcaster (tx.origin) is not the admin.
        {
            Rig memory rig = _buildUnwiredRig(address(timelockStub), true);
            _resetAllEnv();
            vm.setEnv("ETH_WBTX_TOKEN", vm.toString(address(rig.token)));
            vm.setEnv("ETH_WBTX_BRIDGE", vm.toString(address(rig.bridge)));
            vm.setEnv("ETH_WBTX_OUTPOINT_REGISTRY", vm.toString(address(rig.registry)));
            vm.setEnv("ETH_WBTX_RESERVE_GATE", vm.toString(address(rig.bridge.reserveGate())));
            _expectConfigureRevert(ConfigureEthereumWBTX.NotAdmin.selector);
        }

        // 15. Reverts without a configured reserve reporter set (QuorumReserveGate).
        {
            Rig memory rig = _buildUnwiredRig(DEFAULT_SENDER, true);
            _resetAllEnv();
            vm.setEnv("ETH_WBTX_TOKEN", vm.toString(address(rig.token)));
            vm.setEnv("ETH_WBTX_BRIDGE", vm.toString(address(rig.bridge)));
            vm.setEnv("ETH_WBTX_OUTPOINT_REGISTRY", vm.toString(address(rig.registry)));
            vm.setEnv("ETH_WBTX_RESERVE_GATE", vm.toString(address(rig.bridge.reserveGate())));
            _expectConfigureRevert(ConfigureEthereumWBTX.ReserveReporterSetRequired.selector);
        }

        // 16. Reverts when configured reserve reporters cannot meet the gate quorum.
        {
            Rig memory rig = _buildUnwiredRig(DEFAULT_SENDER, true);
            _resetAllEnv();
            vm.setEnv("ETH_WBTX_TOKEN", vm.toString(address(rig.token)));
            vm.setEnv("ETH_WBTX_BRIDGE", vm.toString(address(rig.bridge)));
            vm.setEnv("ETH_WBTX_OUTPOINT_REGISTRY", vm.toString(address(rig.registry)));
            vm.setEnv("ETH_WBTX_RESERVE_GATE", vm.toString(address(rig.bridge.reserveGate())));
            vm.setEnv("ETH_WBTX_RESERVE_REPORTER_0", vm.toString(reporter1));
            _expectConfigureRevert(ConfigureEthereumWBTX.InvalidReserveReporterSet.selector);
        }

        // 17. Reverts on duplicate reserve reporters.
        {
            Rig memory rig = _buildUnwiredRig(DEFAULT_SENDER, true);
            _resetAllEnv();
            vm.setEnv("ETH_WBTX_TOKEN", vm.toString(address(rig.token)));
            vm.setEnv("ETH_WBTX_BRIDGE", vm.toString(address(rig.bridge)));
            vm.setEnv("ETH_WBTX_OUTPOINT_REGISTRY", vm.toString(address(rig.registry)));
            vm.setEnv("ETH_WBTX_RESERVE_GATE", vm.toString(address(rig.bridge.reserveGate())));
            vm.setEnv("ETH_WBTX_RESERVE_REPORTER_0", vm.toString(reporter1));
            vm.setEnv("ETH_WBTX_RESERVE_REPORTER_1", vm.toString(reporter1));
            _expectConfigureRevert(ConfigureEthereumWBTX.InvalidReserveReporterSet.selector);
        }

        // 18. Reverts when governance/admin is configured as a reserve reporter.
        {
            Rig memory rig = _buildUnwiredRig(DEFAULT_SENDER, true);
            _resetAllEnv();
            vm.setEnv("ETH_WBTX_TOKEN", vm.toString(address(rig.token)));
            vm.setEnv("ETH_WBTX_BRIDGE", vm.toString(address(rig.bridge)));
            vm.setEnv("ETH_WBTX_OUTPOINT_REGISTRY", vm.toString(address(rig.registry)));
            vm.setEnv("ETH_WBTX_RESERVE_GATE", vm.toString(address(rig.bridge.reserveGate())));
            vm.setEnv("ETH_WBTX_RESERVE_REPORTER_0", vm.toString(DEFAULT_SENDER));
            vm.setEnv("ETH_WBTX_RESERVE_REPORTER_1", vm.toString(reporter2));
            _expectConfigureRevert(ConfigureEthereumWBTX.InvalidReserveReporterSet.selector);
        }

        // 19. Reverts when a contract-admin executor is configured as a reserve reporter.
        {
            SimulatorAdminExecutor executor = new SimulatorAdminExecutor(DEFAULT_SENDER);
            Rig memory rig = _buildUnwiredRig(address(executor), true);
            _resetAllEnv();
            vm.setEnv("ETH_WBTX_TOKEN", vm.toString(address(rig.token)));
            vm.setEnv("ETH_WBTX_BRIDGE", vm.toString(address(rig.bridge)));
            vm.setEnv("ETH_WBTX_OUTPOINT_REGISTRY", vm.toString(address(rig.registry)));
            vm.setEnv("ETH_WBTX_RESERVE_GATE", vm.toString(address(rig.bridge.reserveGate())));
            vm.setEnv("ETH_WBTX_ADMIN_EXECUTOR", vm.toString(address(executor)));
            vm.setEnv("ETH_WBTX_RESERVE_REPORTER_0", vm.toString(address(executor)));
            vm.setEnv("ETH_WBTX_RESERVE_REPORTER_1", vm.toString(reporter2));
            _expectConfigureRevert(ConfigureEthereumWBTX.InvalidReserveReporterSet.selector);
        }

        // 20. Successful wiring: quorum reserve reporters granted, admin excluded;
        //     re-running the now-wired system reverts AlreadyWired.
        {
            Rig memory rig = _buildUnwiredRig(DEFAULT_SENDER, true);
            _resetAllEnv();
            vm.setEnv("ETH_WBTX_TOKEN", vm.toString(address(rig.token)));
            vm.setEnv("ETH_WBTX_BRIDGE", vm.toString(address(rig.bridge)));
            vm.setEnv("ETH_WBTX_OUTPOINT_REGISTRY", vm.toString(address(rig.registry)));
            address quorumGateAddr = address(rig.bridge.reserveGate());
            vm.setEnv("ETH_WBTX_RESERVE_GATE", vm.toString(quorumGateAddr));
            vm.setEnv("ETH_WBTX_RESERVE_REPORTER_0", vm.toString(reporter1));
            vm.setEnv("ETH_WBTX_RESERVE_REPORTER_1", vm.toString(reporter2));
            // _resetAllEnv() above sets ETH_WBTX_ROTATION_DELAY=0 (Deploy's
            // dev default) — since it's explicitly SET (not merely absent),
            // Configure's own `vm.envOr` fallback to 2 days never applies;
            // override it explicitly so the assertion below reflects the
            // production-realistic value Configure is meant to wire.
            vm.setEnv("ETH_WBTX_ROTATION_DELAY", vm.toString(uint256(2 days)));

            new ConfigureEthereumWBTX().run();

            assertEq(rig.token.bridge(), address(rig.bridge));
            assertTrue(rig.registry.hasRole(rig.registry.CLAIMER_ROLE(), address(rig.bridge)));
            assertEq(rig.bridge.rotationDelay(), 2 days);

            QuorumReserveGate quorumGate = QuorumReserveGate(quorumGateAddr);
            assertTrue(quorumGate.hasRole(quorumGate.REPORTER_ROLE(), reporter1));
            assertTrue(quorumGate.hasRole(quorumGate.REPORTER_ROLE(), reporter2));
            // ETH-WBTX-R3-wiring: admin must NEVER be granted REPORTER_ROLE in
            // this path — reserve attestation stays independent of governance.
            assertFalse(quorumGate.hasRole(quorumGate.REPORTER_ROLE(), DEFAULT_SENDER));

            _expectConfigureRevert(ConfigureEthereumWBTX.AlreadyWired.selector);
        }

        // 21. Contract-admin wiring: ConfigureEthereumWBTX executes through an
        //     admin executor contract, so the deployer never receives admin
        //     rights and the target contracts still see msg.sender == admin.
        {
            SimulatorAdminExecutor executor = new SimulatorAdminExecutor(DEFAULT_SENDER);
            Rig memory rig = _buildUnwiredRig(address(executor), true);
            _resetAllEnv();
            vm.setEnv("ETH_WBTX_TOKEN", vm.toString(address(rig.token)));
            vm.setEnv("ETH_WBTX_BRIDGE", vm.toString(address(rig.bridge)));
            vm.setEnv("ETH_WBTX_OUTPOINT_REGISTRY", vm.toString(address(rig.registry)));
            address quorumGateAddr = address(rig.bridge.reserveGate());
            vm.setEnv("ETH_WBTX_RESERVE_GATE", vm.toString(quorumGateAddr));
            vm.setEnv("ETH_WBTX_ADMIN_EXECUTOR", vm.toString(address(executor)));
            vm.setEnv("ETH_WBTX_RESERVE_REPORTER_0", vm.toString(reporter1));
            vm.setEnv("ETH_WBTX_RESERVE_REPORTER_1", vm.toString(reporter2));
            vm.setEnv("ETH_WBTX_ROTATION_DELAY", vm.toString(uint256(2 days)));

            new ConfigureEthereumWBTX().run();

            assertEq(rig.token.bridge(), address(rig.bridge));
            assertTrue(rig.registry.hasRole(rig.registry.CLAIMER_ROLE(), address(rig.bridge)));
            assertEq(rig.bridge.rotationDelay(), 2 days);
            assertFalse(rig.bridge.hasRole(rig.bridge.GOVERNANCE_ROLE(), DEFAULT_SENDER));

            QuorumReserveGate quorumGate = QuorumReserveGate(quorumGateAddr);
            assertTrue(quorumGate.hasRole(quorumGate.REPORTER_ROLE(), reporter1));
            assertTrue(quorumGate.hasRole(quorumGate.REPORTER_ROLE(), reporter2));
            assertFalse(quorumGate.hasRole(quorumGate.REPORTER_ROLE(), address(executor)));
        }

        // 22. Production wiring disables COMMITTEE_V1 by default after EVX-LC is wired.
        {
            Rig memory rig = _buildUnwiredRig(DEFAULT_SENDER, true);
            EthereumWBTXEVXVerifier evxVerifier = _buildConfigureEvxVerifier(rig.bridge, DEFAULT_SENDER);
            _resetAllEnv();
            vm.setEnv("ETH_WBTX_MODE", "production");
            vm.setEnv("ETH_WBTX_TOKEN", vm.toString(address(rig.token)));
            vm.setEnv("ETH_WBTX_BRIDGE", vm.toString(address(rig.bridge)));
            vm.setEnv("ETH_WBTX_OUTPOINT_REGISTRY", vm.toString(address(rig.registry)));
            address quorumGateAddr = address(rig.bridge.reserveGate());
            vm.setEnv("ETH_WBTX_RESERVE_GATE", vm.toString(quorumGateAddr));
            vm.setEnv("ETH_WBTX_EVX_VERIFIER", vm.toString(address(evxVerifier)));
            vm.setEnv("ETH_WBTX_RESERVE_REPORTER_0", vm.toString(reporter1));
            vm.setEnv("ETH_WBTX_RESERVE_REPORTER_1", vm.toString(reporter2));
            vm.setEnv("ETH_WBTX_ROTATION_DELAY", vm.toString(uint256(2 days)));

            new ConfigureEthereumWBTX().run();

            assertEq(address(rig.bridge.verifiers(rig.bridge.PROOF_MODE_EVX_LC())), address(evxVerifier));
            assertEq(address(rig.bridge.verifiers(rig.bridge.PROOF_MODE_COMMITTEE())), address(0));
        }

        // 23. ManualReserveGate: admin becomes reporter + seeds an initial report.
        {
            Rig memory rig = _buildUnwiredRig(DEFAULT_SENDER, false);
            _resetAllEnv();
            vm.setEnv("ETH_WBTX_TOKEN", vm.toString(address(rig.token)));
            vm.setEnv("ETH_WBTX_BRIDGE", vm.toString(address(rig.bridge)));
            vm.setEnv("ETH_WBTX_OUTPOINT_REGISTRY", vm.toString(address(rig.registry)));
            address reserveAddr = address(rig.bridge.reserveGate());
            vm.setEnv("ETH_WBTX_RESERVE_GATE", vm.toString(reserveAddr));

            new ConfigureEthereumWBTX().run();

            ManualReserveGate manualGate = ManualReserveGate(reserveAddr);
            assertTrue(manualGate.hasRole(manualGate.REPORTER_ROLE(), DEFAULT_SENDER));
            assertTrue(manualGate.lastUpdatedAt() != 0);
        }
    }

    // =====================================================================
    // ValidateEthereumWBTXReadiness.checkReadiness — production FAIL/PASS matrix.
    //
    // These do NOT touch env vars (each builds its own fresh in-memory rig),
    // so they are safe as one-scenario-per-function. `checkReadiness` is
    // `view`: a revert here can never mutate state, so there is nothing
    // beyond the revert itself to assert "unchanged" for these scenarios.
    // =====================================================================

    function test_readiness_pass_fullyWiredProduction() public {
        vm.chainId(1);
        Rig memory rig = _buildRig(_defaultRigParams(address(timelockStub)));
        _checkRig(rig, true, false);
    }

    function test_readiness_fail_eoaAdmin() public {
        vm.chainId(1);
        Rig memory rig = _buildRig(_defaultRigParams(eoaAdmin));
        vm.expectRevert(bytes("token admin is EOA"));
        _checkRig(rig, true, false);
    }

    function test_readiness_fail_zeroAdminDelay() public {
        vm.chainId(1);
        RigParams memory p = _defaultRigParams(address(timelockStub));
        p.adminDelay = 0;
        Rig memory rig = _buildRig(p);
        vm.expectRevert(bytes("token admin delay zero"));
        _checkRig(rig, true, false);
    }

    function test_readiness_fail_manualReserveNoPilot() public {
        vm.chainId(1);
        RigParams memory p = _defaultRigParams(address(timelockStub));
        p.useQuorumReserve = false;
        Rig memory rig = _buildRig(p);
        vm.expectRevert(bytes("production requires QuorumReserveGate unless pilot"));
        _checkRig(rig, true, false);
    }

    function test_readiness_pass_manualReserveWithPilot() public {
        vm.chainId(1);
        RigParams memory p = _defaultRigParams(address(timelockStub));
        p.useQuorumReserve = false;
        Rig memory rig = _buildRig(p);
        _checkRig(rig, true, true);
    }

    function test_readiness_fail_unsetWindowCap() public {
        vm.chainId(1);
        RigParams memory p = _defaultRigParams(address(timelockStub));
        p.windowCapSat = 0;
        Rig memory rig = _buildRig(p);
        vm.expectRevert(bytes("window cap unset"));
        _checkRig(rig, true, false);
    }

    function test_readiness_fail_bridgeIdExceedsProducerRange() public {
        vm.chainId(1);
        RigParams memory p = _defaultRigParams(address(timelockStub));
        p.bridgeId = uint256(type(uint64).max) + 1;
        Rig memory rig = _buildRig(p);
        vm.expectRevert(bytes("bridge id exceeds producer range"));
        _checkRig(rig, true, false);
    }

    function test_readiness_fail_missingClaimerRole() public {
        vm.chainId(1);
        RigParams memory p = _defaultRigParams(address(timelockStub));
        p.grantClaimerToBridge = false;
        Rig memory rig = _buildRig(p);
        vm.expectRevert(bytes("bridge missing claimer"));
        _checkRig(rig, true, false);
    }

    function test_readiness_fail_staleReserve() public {
        vm.chainId(1);
        RigParams memory p = _defaultRigParams(address(timelockStub));
        p.reserveStale = true;
        Rig memory rig = _buildRig(p);
        vm.expectRevert(bytes("reserve unhealthy"));
        _checkRig(rig, true, false);
    }

    function test_readiness_fail_committeeOnlyNoPilot() public {
        vm.chainId(1);
        RigParams memory p = _defaultRigParams(address(timelockStub));
        p.enableCommittee = true;
        p.enableEvxLc = false;
        Rig memory rig = _buildRig(p);
        vm.expectRevert(bytes("committee prod requires pilot flag"));
        _checkRig(rig, true, false);
    }

    function test_readiness_pass_committeeOnlyWithPilot() public {
        vm.chainId(1);
        RigParams memory p = _defaultRigParams(address(timelockStub));
        p.enableCommittee = true;
        p.enableEvxLc = false;
        Rig memory rig = _buildRig(p);
        _checkRig(rig, true, true);
    }

    function test_readiness_fail_wrongClassVerifier() public {
        vm.chainId(1);
        RigParams memory p = _defaultRigParams(address(timelockStub));
        p.enableCommittee = true;
        Rig memory rig = _buildRig(p);
        vm.mockCall(
            rig.committeeVerifier,
            abi.encodeWithSelector(IEthereumWBTXProofVerifier.proofTrustClass.selector),
            abi.encode(keccak256("EVX_VALIDATOR_LC"))
        );
        vm.expectRevert(bytes("committee verifier wrong trust class"));
        _checkRig(rig, true, true);
        vm.clearMockedCalls();
    }

    function test_readiness_fail_zeroRotationDelay() public {
        vm.chainId(1);
        RigParams memory p = _defaultRigParams(address(timelockStub));
        p.rotationDelay = 0;
        Rig memory rig = _buildRig(p);
        vm.expectRevert(bytes("rotation delay unset"));
        _checkRig(rig, true, false);
    }

    function test_readiness_fail_emptyLightClientCheckpoint() public {
        vm.chainId(1);
        RigParams memory p = _defaultRigParams(address(timelockStub));
        p.evxLcHasCheckpoint = false;
        Rig memory rig = _buildRig(p);
        vm.expectRevert(bytes("evx light client has no checkpoint"));
        _checkRig(rig, true, false);
    }

    function test_readiness_fail_mismatchedCodehash() public {
        vm.chainId(1);
        Rig memory rig = _buildRig(_defaultRigParams(address(timelockStub)));
        ValidateEthereumWBTXReadiness.ExpectedCodehashes memory expected = _expectedCodehashes(rig);
        expected.bridge = keccak256("wrong");
        vm.expectRevert(bytes("bridge codehash mismatch"));
        readiness.checkReadiness(address(rig.token), address(rig.bridge), address(rig.registry), true, false, expected);
    }

    function test_readiness_fail_missingExpectedCodehash() public {
        vm.chainId(1);
        Rig memory rig = _buildRig(_defaultRigParams(address(timelockStub)));
        ValidateEthereumWBTXReadiness.ExpectedCodehashes memory expected;
        vm.expectRevert(bytes("token codehash expected unset"));
        readiness.checkReadiness(address(rig.token), address(rig.bridge), address(rig.registry), true, false, expected);
    }

    function test_readiness_fail_weakCommitteeThresholdWithPilot() public {
        vm.chainId(1);
        RigParams memory p = _defaultRigParams(address(timelockStub));
        p.enableCommittee = true;
        p.committeeThreshold = 2;
        Rig memory rig = _buildRig(p);
        vm.expectRevert(bytes("committee threshold too low"));
        _checkRig(rig, true, true);
    }

    function test_readiness_fail_knownDevCommitteeSignerWithPilot() public {
        vm.chainId(1);
        RigParams memory p = _defaultRigParams(address(timelockStub));
        p.enableCommittee = true;
        p.useDevCommitteeSigners = true;
        Rig memory rig = _buildRig(p);
        vm.expectRevert(bytes("production dev signer forbidden"));
        _checkRig(rig, true, true);
    }

    function test_readiness_fail_knownDevEvxValidator() public {
        vm.chainId(1);
        RigParams memory p = _defaultRigParams(address(timelockStub));
        p.useDevEvxValidators = true;
        Rig memory rig = _buildRig(p);
        vm.expectRevert(bytes("production dev evx validator forbidden"));
        _checkRig(rig, true, false);
    }

    function test_readiness_testnetPasses_committeeOnlyWithCapsAndPilot() public {
        // production=false: the mainnet-chainid gate lives inside the
        // production-only block, so no vm.chainId override is needed here.
        RigParams memory p = _defaultRigParams(address(timelockStub));
        p.enableEvxLc = false;
        p.useQuorumReserve = false;
        Rig memory rig = _buildRig(p);
        _checkRig(rig, false, true);
    }

    // =====================================================================
    // Rig builders
    // =====================================================================

    function _defaultRigParams(address adminAddr) internal pure returns (RigParams memory p) {
        p = RigParams({
            admin: adminAddr,
            adminDelay: 2 days,
            maxSupply: 21_000_000 ether,
            useQuorumReserve: true,
            reserveStale: false,
            grantClaimerToBridge: true,
            committeeThreshold: 3,
            enableCommittee: false,
            useDevCommitteeSigners: false,
            enableEvxLc: true,
            useDevEvxValidators: false,
            evxLcHasCheckpoint: true,
            windowCapSat: 100_000_000,
            optimisticThresholdSat: 10_000_000,
            guardianDelay: 1 hours,
            refundTimeout: 7 days,
            rotationDelay: 2 days,
            bridgeId: 1
        });
    }

    /// @dev Builds a fully-wired rig per `p` for feeding directly into
    ///      `ValidateEthereumWBTXReadiness.checkReadiness`.
    function _buildRig(RigParams memory p) internal returns (Rig memory rig) {
        EthereumWBTX token = new EthereumWBTX(p.admin, p.adminDelay, p.maxSupply);
        BTXOutpointRegistry registry = new BTXOutpointRegistry(p.admin, p.adminDelay);

        IReserveGate reserve = _buildReserveGate(p);
        if (p.reserveStale) {
            vm.warp(block.timestamp + 2 days);
        }

        IEthereumWBTXProofVerifier committeeVerifier = _buildCommitteeVerifier(p);

        EthereumWBTXBridge bridge = new EthereumWBTXBridge(
            IEthereumWBTX(address(token)),
            committeeVerifier,
            reserve,
            registry,
            p.bridgeId,
            BTX_CHAIN_ID,
            p.admin,
            p.adminDelay
        );

        bytes32 claimerRole = registry.CLAIMER_ROLE();
        vm.startPrank(p.admin);
        token.setBridge(address(bridge));
        if (p.grantClaimerToBridge) {
            registry.grantRole(claimerRole, address(bridge));
        }
        bridge.setLimits(p.windowCapSat, 1 days, p.optimisticThresholdSat, p.guardianDelay, p.refundTimeout);
        bridge.setRotationDelay(p.rotationDelay);
        vm.stopPrank();

        rig.token = token;
        rig.bridge = bridge;
        rig.registry = registry;
        rig.reserveGate = address(reserve);
        rig.committeeVerifier = address(committeeVerifier);

        if (p.enableEvxLc) {
            (rig.evxVerifier, rig.evxLightClient) = _wireEvxLc(bridge, p);
            if (!p.enableCommittee) {
                bytes32 committeeMode = bridge.PROOF_MODE_COMMITTEE();
                vm.prank(p.admin);
                bridge.setVerifier(committeeMode, IEthereumWBTXProofVerifier(address(0)));
                rig.committeeVerifier = address(0);
            }
        }
    }

    /// @dev X-3 test-only stand-in for a real WBTXCustodyCensus.custodyCommitment(ETH_WRAPPER) pin.
    bytes32 private constant _READINESS_RIG_COMMITMENT = keccak256("readiness-rig-eth-wrapper-commitment");

    function _buildReserveGate(RigParams memory p) private returns (IReserveGate reserve) {
        if (p.useQuorumReserve) {
            QuorumReserveGate q = new QuorumReserveGate(p.admin, p.adminDelay, 1 days, 2, 500, 0);
            bytes32 reporterRole = q.REPORTER_ROLE();
            vm.startPrank(p.admin);
            q.grantRole(reporterRole, reporter1);
            q.grantRole(reporterRole, reporter2);
            q.setCustodyCommitment(_READINESS_RIG_COMMITMENT);
            vm.stopPrank();
            vm.prank(reporter1);
            q.reportReserve(1, 1_000 ether, _READINESS_RIG_COMMITMENT);
            vm.prank(reporter2);
            q.reportReserve(1, 1_000 ether, _READINESS_RIG_COMMITMENT);
            reserve = IReserveGate(address(q));
        } else {
            ManualReserveGate m = new ManualReserveGate(p.admin, p.adminDelay, 1 days);
            bytes32 reporterRole = m.REPORTER_ROLE();
            vm.prank(p.admin);
            m.grantRole(reporterRole, p.admin);
            vm.prank(p.admin);
            m.reportReserve(1_000 ether);
            reserve = IReserveGate(address(m));
        }
    }

    function _buildCommitteeVerifier(RigParams memory p) private returns (IEthereumWBTXProofVerifier) {
        address[] memory signers = new address[](3);
        if (p.useDevCommitteeSigners) {
            signers[0] = _knownDevCommitteeSigner(0);
            signers[1] = _knownDevCommitteeSigner(1);
            signers[2] = _knownDevCommitteeSigner(2);
        } else {
            signers[0] = vm.addr(0xC1);
            signers[1] = vm.addr(0xC2);
            signers[2] = vm.addr(0xC3);
        }
        _sortAddrs(signers);
        return new EthereumWBTXCommitteeVerifier(p.admin, p.adminDelay, signers, p.committeeThreshold);
    }

    function _wireEvxLc(EthereumWBTXBridge bridge, RigParams memory p)
        private
        returns (address evxVerifierAddr, address evxLightClientAddr)
    {
        (uint256[] memory pks, address[] memory validators) =
            p.useDevEvxValidators ? _knownDevEvxValidatorSet() : _sortedValidatorSet(4, "readiness-rig");
        EVXValidatorLightClient lc = new EVXValidatorLightClient(p.admin, p.adminDelay, EVX_CHAIN_ID, 1, validators, 1);
        EthereumWBTXEVXVerifier evxVerifier =
            new EthereumWBTXEVXVerifier(IEthereumWBTXBridgeReader(address(bridge)), lc, 1 days, BTX_CHAIN_ID);
        evxVerifierAddr = address(evxVerifier);
        evxLightClientAddr = address(lc);

        bytes32 evxMode = bridge.PROOF_MODE_EVX_LC();
        vm.prank(p.admin);
        bridge.setVerifier(evxMode, evxVerifier);

        if (p.evxLcHasCheckpoint) {
            bytes32 root = keccak256("readiness-rig-checkpoint");
            uint256 quorumCount = lc.quorum();
            bytes[] memory sigs = _sign(lc.checkpointDigest(1, root), pks, quorumCount);
            lc.submitCheckpoint(1, root, sigs);
        }
    }

    function _checkRig(Rig memory rig, bool production, bool pilot) internal view {
        readiness.checkReadiness(
            address(rig.token), address(rig.bridge), address(rig.registry), production, pilot, _expectedCodehashes(rig)
        );
    }

    function _expectedCodehashes(Rig memory rig)
        internal
        view
        returns (ValidateEthereumWBTXReadiness.ExpectedCodehashes memory expected)
    {
        expected.token = address(rig.token).codehash;
        expected.bridge = address(rig.bridge).codehash;
        expected.registry = address(rig.registry).codehash;
        expected.reserveGate = rig.reserveGate.codehash;

        address committeeVerifier = rig.committeeVerifier;
        if (committeeVerifier != address(0)) {
            expected.committeeVerifier = committeeVerifier.codehash;
        }

        address evxVerifier = rig.evxVerifier;
        if (evxVerifier != address(0)) {
            expected.evxVerifier = evxVerifier.codehash;
            expected.evxLightClient = rig.evxLightClient.codehash;
        }
    }

    /// @dev Builds token/registry/bridge/reserve WITHOUT any of the admin
    ///      wiring `ConfigureEthereumWBTX` is responsible for, so Configure
    ///      tests can drive that wiring themselves.
    function _buildUnwiredRig(address admin, bool useQuorumReserve) internal returns (Rig memory rig) {
        EthereumWBTX token = new EthereumWBTX(admin, 0, 21_000_000 ether);
        BTXOutpointRegistry registry = new BTXOutpointRegistry(admin, 0);

        IReserveGate reserve;
        if (useQuorumReserve) {
            reserve = IReserveGate(address(new QuorumReserveGate(admin, 0, 1 days, 2, 500, 0)));
        } else {
            reserve = IReserveGate(address(new ManualReserveGate(admin, 0, 1 days)));
        }

        address[] memory signers = new address[](3);
        signers[0] = vm.addr(0xC1);
        signers[1] = vm.addr(0xC2);
        signers[2] = vm.addr(0xC3);
        _sortAddrs(signers);
        EthereumWBTXCommitteeVerifier committeeVerifier = new EthereumWBTXCommitteeVerifier(admin, 0, signers, 2);

        EthereumWBTXBridge bridge = new EthereumWBTXBridge(
            IEthereumWBTX(address(token)), committeeVerifier, reserve, registry, 1, BTX_CHAIN_ID, admin, 0
        );

        rig.token = token;
        rig.bridge = bridge;
        rig.registry = registry;
        rig.reserveGate = address(reserve);
        rig.committeeVerifier = address(committeeVerifier);
    }

    function _buildConfigureEvxVerifier(EthereumWBTXBridge bridge, address admin)
        internal
        returns (EthereumWBTXEVXVerifier)
    {
        (, address[] memory validators) = _sortedValidatorSet(4, "configure-evx");
        EVXValidatorLightClient lc = new EVXValidatorLightClient(admin, 0, EVX_CHAIN_ID, 1, validators, 1);
        return new EthereumWBTXEVXVerifier(IEthereumWBTXBridgeReader(address(bridge)), lc, 1 days, BTX_CHAIN_ID);
    }

    // =====================================================================
    // Env helpers
    // =====================================================================

    function _resetAllEnv() internal {
        vm.setEnv("ETH_WBTX_MODE", "dev");
        vm.setEnv("ETH_WBTX_ADMIN", vm.toString(DEFAULT_SENDER));
        vm.setEnv("ETH_WBTX_ADMIN_DELAY", "0");
        vm.setEnv("ETH_WBTX_MAX_SUPPLY", vm.toString(uint256(21_000_000 ether)));
        vm.setEnv("ETH_WBTX_BRIDGE_ID", "1");
        vm.setEnv("ETH_WBTX_BTX_CHAIN_ID", "1001");
        vm.setEnv("ETH_WBTX_RESERVE_STALENESS", vm.toString(uint256(1 days)));
        vm.setEnv("ETH_WBTX_INITIAL_RESERVE", vm.toString(uint256(1000 ether)));
        vm.setEnv("ETH_WBTX_GUARDIAN", vm.toString(DEFAULT_SENDER));
        vm.setEnv("ETH_WBTX_PAUSER", vm.toString(DEFAULT_SENDER));
        vm.setEnv("ETH_WBTX_THRESHOLD", "2");
        for (uint256 i = 0; i < 5; i++) {
            vm.setEnv(string.concat("ETH_WBTX_SIGNER_", vm.toString(i)), vm.toString(address(0)));
            vm.setEnv(string.concat("ETH_WBTX_EVX_VALIDATOR_", vm.toString(i)), vm.toString(address(0)));
        }
        vm.setEnv("ETH_WBTX_EVX_CHAIN_ID", "94212");
        vm.setEnv("ETH_WBTX_EVX_MAX_CHECKPOINT_AGE", vm.toString(uint256(1 days)));
        vm.setEnv("ETH_WBTX_WINDOW_CAP_SAT", "100000000");
        vm.setEnv("ETH_WBTX_WINDOW_DURATION", vm.toString(uint256(1 days)));
        vm.setEnv("ETH_WBTX_OPTIMISTIC_THRESHOLD_SAT", "10000000");
        vm.setEnv("ETH_WBTX_GUARDIAN_DELAY", vm.toString(uint256(1 hours)));
        vm.setEnv("ETH_WBTX_REFUND_TIMEOUT", vm.toString(uint256(7 days)));
        vm.setEnv("ETH_WBTX_ROTATION_DELAY", "0");
        vm.setEnv("ETH_WBTX_RESERVE_QUORUM", "2");
        vm.setEnv("ETH_WBTX_RESERVE_DEVIATION_BPS", "100");
        vm.setEnv("ETH_WBTX_RESERVE_OPERATIONAL_BUFFER", "0");
        vm.setEnv("ETH_WBTX_PILOT", "false");
        vm.setEnv("ETH_WBTX_RESERVE_KIND", "manual");
        vm.setEnv("ETH_WBTX_DEPLOYMENT_OUT", "simulator/.out/readiness-test-default.json");

        // ConfigureEthereumWBTX-specific vars.
        vm.setEnv("ETH_WBTX_TOKEN", vm.toString(address(0)));
        vm.setEnv("ETH_WBTX_BRIDGE", vm.toString(address(0)));
        vm.setEnv("ETH_WBTX_OUTPOINT_REGISTRY", vm.toString(address(0)));
        vm.setEnv("ETH_WBTX_RESERVE_GATE", vm.toString(address(0)));
        vm.setEnv("ETH_WBTX_EVX_VERIFIER", vm.toString(address(0)));
        for (uint256 i = 0; i < 4; i++) {
            vm.setEnv(string.concat("ETH_WBTX_RESERVE_REPORTER_", vm.toString(i)), vm.toString(address(0)));
        }
    }

    /// @dev `vm.expectRevert` arms only the VERY NEXT external call — a bare
    ///      `new DeployEthereumWBTX().run()` is actually TWO calls (the CREATE,
    ///      then `.run()`), so `expectRevert` would arm against the CREATE and
    ///      never see `.run()`'s revert. Precompute the instance first.
    function _expectDeployRevert(string memory reason) internal {
        DeployEthereumWBTX deploy = new DeployEthereumWBTX();
        vm.expectRevert(bytes(reason));
        deploy.run();
    }

    /// @dev See `_expectDeployRevert` — same gotcha, custom-error variant.
    function _expectConfigureRevert(bytes4 selector) internal {
        ConfigureEthereumWBTX configure = new ConfigureEthereumWBTX();
        vm.expectRevert(selector);
        configure.run();
    }

    function _setProductionBaselineEnv(address adminAddr) internal {
        vm.setEnv("ETH_WBTX_MODE", "production");
        vm.setEnv("ETH_WBTX_ADMIN", vm.toString(adminAddr));
        vm.setEnv("ETH_WBTX_ADMIN_DELAY", vm.toString(uint256(2 days)));
        vm.setEnv("ETH_WBTX_ROTATION_DELAY", vm.toString(uint256(2 days)));
        vm.setEnv("ETH_WBTX_THRESHOLD", "3");
        vm.setEnv("ETH_WBTX_SIGNER_0", vm.toString(vm.addr(0xC1)));
        vm.setEnv("ETH_WBTX_SIGNER_1", vm.toString(vm.addr(0xC2)));
        vm.setEnv("ETH_WBTX_SIGNER_2", vm.toString(vm.addr(0xC3)));
        // EVXValidatorLightClient requires a STRICTLY ascending validator set.
        (, address[] memory validators) = _sortedValidatorSet(4, "deploy-baseline");
        vm.setEnv("ETH_WBTX_EVX_VALIDATOR_0", vm.toString(validators[0]));
        vm.setEnv("ETH_WBTX_EVX_VALIDATOR_1", vm.toString(validators[1]));
        vm.setEnv("ETH_WBTX_EVX_VALIDATOR_2", vm.toString(validators[2]));
        vm.setEnv("ETH_WBTX_EVX_VALIDATOR_3", vm.toString(validators[3]));
        vm.setEnv("ETH_WBTX_DEPLOYMENT_OUT", "simulator/.out/test-production-baseline.json");
    }

    // =====================================================================
    // Signing / sorting helpers
    // =====================================================================

    function _sortedValidatorSet(uint256 n, string memory salt)
        internal
        pure
        returns (uint256[] memory pks, address[] memory addrs)
    {
        pks = new uint256[](n);
        addrs = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            pks[i] = uint256(keccak256(abi.encode("readiness-test-validator", salt, i)));
            addrs[i] = vm.addr(pks[i]);
        }
        for (uint256 i = 0; i < n; i++) {
            for (uint256 j = i + 1; j < n; j++) {
                if (addrs[j] < addrs[i]) {
                    (addrs[i], addrs[j]) = (addrs[j], addrs[i]);
                    (pks[i], pks[j]) = (pks[j], pks[i]);
                }
            }
        }
    }

    function _knownDevCommitteeSigner(uint256 i) internal pure returns (address) {
        if (i == 0) return vm.addr(uint256(keccak256("eth-wbtx-dev-signer-1")));
        if (i == 1) return vm.addr(uint256(keccak256("eth-wbtx-dev-signer-2")));
        return vm.addr(uint256(keccak256("eth-wbtx-dev-signer-3")));
    }

    function _knownDevEvxValidatorSet() internal pure returns (uint256[] memory pks, address[] memory addrs) {
        pks = new uint256[](4);
        addrs = new address[](4);
        pks[0] = uint256(keccak256("eth-wbtx-dev-evx-validator-1"));
        pks[1] = uint256(keccak256("eth-wbtx-dev-evx-validator-2"));
        pks[2] = uint256(keccak256("eth-wbtx-dev-evx-validator-3"));
        pks[3] = uint256(keccak256("eth-wbtx-dev-evx-validator-4"));
        for (uint256 i = 0; i < 4; i++) {
            addrs[i] = vm.addr(pks[i]);
        }
        for (uint256 i = 0; i < 4; i++) {
            for (uint256 j = i + 1; j < 4; j++) {
                if (addrs[j] < addrs[i]) {
                    (addrs[i], addrs[j]) = (addrs[j], addrs[i]);
                    (pks[i], pks[j]) = (pks[j], pks[i]);
                }
            }
        }
    }

    function _sign(bytes32 digest, uint256[] memory pks, uint256 count) internal pure returns (bytes[] memory sigs) {
        sigs = new bytes[](count);
        for (uint256 i = 0; i < count; i++) {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(pks[i], digest);
            sigs[i] = abi.encodePacked(r, s, v);
        }
    }

    function _sortAddrs(address[] memory addrs) internal pure {
        for (uint256 i = 0; i < addrs.length; i++) {
            for (uint256 j = i + 1; j < addrs.length; j++) {
                if (addrs[j] < addrs[i]) (addrs[i], addrs[j]) = (addrs[j], addrs[i]);
            }
        }
    }
}
