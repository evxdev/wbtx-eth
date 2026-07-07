// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Test } from "forge-std/Test.sol";
import { BTXOutpointRegistry } from "../contracts/BTXOutpointRegistry.sol";
import { EthereumWBTX } from "../contracts/EthereumWBTX.sol";
import { EthereumWBTXBridge } from "../contracts/EthereumWBTXBridge.sol";
import { IEthereumWBTX } from "../contracts/interfaces/IEthereumWBTX.sol";
import { IEthereumWBTXBridgeReader } from "../contracts/interfaces/IEthereumWBTXBridgeReader.sol";
import { IEthereumWBTXProofVerifier } from "../contracts/interfaces/IEthereumWBTXProofVerifier.sol";
import { ManualReserveGate } from "../contracts/reserve/ManualReserveGate.sol";
import { EVXValidatorLightClient } from "../contracts/verifiers/EVXValidatorLightClient.sol";
import { EthereumWBTXCommitteeVerifier } from "../contracts/verifiers/EthereumWBTXCommitteeVerifier.sol";
import { EthereumWBTXEVXVerifier } from "../contracts/verifiers/EthereumWBTXEVXVerifier.sol";

/// @notice ETH-WBTX-R7: a verifier being set/staged into a proof mode must
///         report the trust class the bridge requires for that mode
///         (`VERIFIER_CLASS_COMMITTEE` for `PROOF_MODE_COMMITTEE`,
///         `VERIFIER_CLASS_EVX_LC` for `PROOF_MODE_EVX_LC`). A wrong-class
///         verifier, or a wrongly-typed/no-code contract, cannot be selected
///         for a mode it was never designed to secure.
contract EthereumWBTXClassPinningTest is Test {
    EthereumWBTX internal token;
    BTXOutpointRegistry internal registry;
    ManualReserveGate internal reserve;
    EthereumWBTXCommitteeVerifier internal committeeVerifier;
    EVXValidatorLightClient internal lightClient;
    EthereumWBTXEVXVerifier internal evxVerifier;
    EthereumWBTXBridge internal bridge;

    address internal admin = address(0xA11CE);

    uint64 internal constant BTX_CHAIN_ID = 1001;
    uint256 internal constant BRIDGE_ID = 55;
    uint64 internal constant EVX_CHAIN_ID = 94212;
    uint64 internal constant MAX_CHECKPOINT_AGE = 1 days;

    bytes32 internal committeeMode;
    bytes32 internal evxLcMode;

    function setUp() public {
        token = new EthereumWBTX(admin, 0, 10_000 ether);
        registry = new BTXOutpointRegistry(admin, 0);
        reserve = new ManualReserveGate(admin, 0, 1 days);

        address[] memory signers = new address[](3);
        signers[0] = vm.addr(0x1111);
        signers[1] = vm.addr(0x2222);
        signers[2] = vm.addr(0x3333);
        _sort(signers);
        committeeVerifier = new EthereumWBTXCommitteeVerifier(admin, 0, signers, 2);

        bridge = new EthereumWBTXBridge(
            IEthereumWBTX(address(token)), committeeVerifier, reserve, registry, BRIDGE_ID, BTX_CHAIN_ID, admin, 0
        );
        committeeMode = bridge.PROOF_MODE_COMMITTEE();
        evxLcMode = bridge.PROOF_MODE_EVX_LC();

        address[] memory validators = new address[](4);
        validators[0] = vm.addr(uint256(keccak256("class-pin-validator-1")));
        validators[1] = vm.addr(uint256(keccak256("class-pin-validator-2")));
        validators[2] = vm.addr(uint256(keccak256("class-pin-validator-3")));
        validators[3] = vm.addr(uint256(keccak256("class-pin-validator-4")));
        _sort(validators);
        lightClient = new EVXValidatorLightClient(admin, 0, EVX_CHAIN_ID, 1, validators, 1);
        evxVerifier = new EthereumWBTXEVXVerifier(
            IEthereumWBTXBridgeReader(address(bridge)), lightClient, MAX_CHECKPOINT_AGE, BTX_CHAIN_ID
        );

        vm.startPrank(admin);
        token.setBridge(address(bridge));
        registry.grantRole(registry.CLAIMER_ROLE(), address(bridge));
        reserve.grantRole(reserve.REPORTER_ROLE(), admin);
        reserve.reportReserve(1_000 ether);
        vm.stopPrank();
    }

    // -------------------------------------------------------------------
    // Trust class sanity
    // -------------------------------------------------------------------

    function test_verifiersReportExpectedTrustClass() public view {
        assertEq(committeeVerifier.proofTrustClass(), bridge.VERIFIER_CLASS_COMMITTEE());
        assertEq(evxVerifier.proofTrustClass(), bridge.VERIFIER_CLASS_EVX_LC());
        assertTrue(bridge.VERIFIER_CLASS_COMMITTEE() != bridge.VERIFIER_CLASS_EVX_LC());
    }

    function test_constructorEvxClassIntoCommitteeSlotReverts() public {
        vm.expectRevert(EthereumWBTXBridge.WrongVerifierClass.selector);
        new EthereumWBTXBridge(
            IEthereumWBTX(address(token)), evxVerifier, reserve, registry, BRIDGE_ID + 1, BTX_CHAIN_ID, admin, 0
        );
    }

    // -------------------------------------------------------------------
    // setVerifier: wrong class into either slot reverts, state unchanged
    // -------------------------------------------------------------------

    function test_setVerifierEvxClassIntoCommitteeSlotReverts_stateUnchanged() public {
        vm.prank(admin);
        vm.expectRevert(EthereumWBTXBridge.WrongVerifierClass.selector);
        bridge.setVerifier(committeeMode, evxVerifier);

        assertEq(address(bridge.verifiers(committeeMode)), address(committeeVerifier));
    }

    function test_setVerifierCommitteeClassIntoEvxSlotReverts_stateUnchanged() public {
        vm.prank(admin);
        vm.expectRevert(EthereumWBTXBridge.WrongVerifierClass.selector);
        bridge.setVerifier(evxLcMode, committeeVerifier);

        assertEq(address(bridge.verifiers(evxLcMode)), address(0));
    }

    // -------------------------------------------------------------------
    // stageVerifierRotation: same class-pinning applies at stage time
    // -------------------------------------------------------------------

    function test_stageVerifierRotationEvxClassIntoCommitteeSlotReverts_stateUnchanged() public {
        uint256 nonceBefore = bridge.rotationNonce();

        vm.prank(admin);
        vm.expectRevert(EthereumWBTXBridge.WrongVerifierClass.selector);
        bridge.stageVerifierRotation(committeeMode, evxVerifier);

        assertEq(bridge.rotationNonce(), nonceBefore);
        assertEq(address(bridge.verifiers(committeeMode)), address(committeeVerifier));
    }

    function test_stageVerifierRotationCommitteeClassIntoEvxSlotReverts_stateUnchanged() public {
        uint256 nonceBefore = bridge.rotationNonce();

        vm.prank(admin);
        vm.expectRevert(EthereumWBTXBridge.WrongVerifierClass.selector);
        bridge.stageVerifierRotation(evxLcMode, committeeVerifier);

        assertEq(bridge.rotationNonce(), nonceBefore);
        assertEq(address(bridge.verifiers(evxLcMode)), address(0));
    }

    // -------------------------------------------------------------------
    // A no-code address cannot satisfy the class check
    // -------------------------------------------------------------------

    function test_setVerifierNoCodeAddressReverts_stateUnchanged() public {
        IEthereumWBTXProofVerifier eoa = IEthereumWBTXProofVerifier(address(0xBEEF));

        vm.prank(admin);
        vm.expectRevert(EthereumWBTXBridge.WrongVerifierClass.selector);
        bridge.setVerifier(committeeMode, eoa);

        assertEq(address(bridge.verifiers(committeeMode)), address(committeeVerifier));
    }

    function test_stageVerifierRotationNoCodeAddressReverts_stateUnchanged() public {
        IEthereumWBTXProofVerifier eoa = IEthereumWBTXProofVerifier(address(0xBEEF));
        uint256 nonceBefore = bridge.rotationNonce();

        vm.prank(admin);
        vm.expectRevert(EthereumWBTXBridge.WrongVerifierClass.selector);
        bridge.stageVerifierRotation(evxLcMode, eoa);

        assertEq(bridge.rotationNonce(), nonceBefore);
    }

    // -------------------------------------------------------------------
    // Correct-class verifier succeeds
    // -------------------------------------------------------------------

    function test_setVerifierCorrectClassSucceeds() public {
        vm.prank(admin);
        bridge.setVerifier(evxLcMode, evxVerifier);
        assertEq(address(bridge.verifiers(evxLcMode)), address(evxVerifier));

        address[] memory signers = new address[](3);
        signers[0] = vm.addr(0xAAA1);
        signers[1] = vm.addr(0xAAA2);
        signers[2] = vm.addr(0xAAA3);
        _sort(signers);
        EthereumWBTXCommitteeVerifier freshCommittee = new EthereumWBTXCommitteeVerifier(admin, 0, signers, 2);

        vm.prank(admin);
        bridge.setVerifier(committeeMode, freshCommittee);
        assertEq(address(bridge.verifiers(committeeMode)), address(freshCommittee));
    }

    function test_stageThenExecuteVerifierRotationCorrectClassSucceeds() public {
        vm.prank(admin);
        uint256 id = bridge.stageVerifierRotation(evxLcMode, evxVerifier);

        vm.prank(admin);
        bridge.executeStagedRotation(id);
        assertEq(address(bridge.verifiers(evxLcMode)), address(evxVerifier));
    }

    // -------------------------------------------------------------------
    // address(0) disable skips the class check (subject to at-least-one-mode)
    // -------------------------------------------------------------------

    function test_disablingToZeroSkipsClassCheckButRespectsAtLeastOneMode() public {
        // Enable EVX_LC first so COMMITTEE can be safely disabled afterwards.
        vm.prank(admin);
        bridge.setVerifier(evxLcMode, evxVerifier);

        vm.prank(admin);
        bridge.setVerifier(committeeMode, IEthereumWBTXProofVerifier(address(0)));
        assertEq(address(bridge.verifiers(committeeMode)), address(0));

        // EVX_LC is now the only enabled mode; disabling it too must revert
        // the at-least-one-mode invariant (ZeroAddress), not WrongVerifierClass.
        vm.prank(admin);
        vm.expectRevert(EthereumWBTXBridge.ZeroAddress.selector);
        bridge.setVerifier(evxLcMode, IEthereumWBTXProofVerifier(address(0)));
        assertEq(address(bridge.verifiers(evxLcMode)), address(evxVerifier));
    }

    function _sort(address[] memory addrs) internal pure {
        for (uint256 i = 0; i < addrs.length; i++) {
            for (uint256 j = i + 1; j < addrs.length; j++) {
                if (addrs[j] < addrs[i]) (addrs[i], addrs[j]) = (addrs[j], addrs[i]);
            }
        }
    }
}
