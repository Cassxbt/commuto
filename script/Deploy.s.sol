// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script, console} from "forge-std/Script.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {Commuto} from "../src/Commuto.sol";
import {CommutoReactive} from "../src/CommutoReactive.sol";
import {MarketParams} from "../src/interfaces/IMorpho.sol";

interface ICallbackProxy {
    function depositTo(address recipient) external payable;
}

/// Deploys both halves in the only order that works: the Reactive contract first, then Commuto
/// pinned to it, then the Reactive contract pointed at Commuto. Funds both from the deployer.
///
/// forge script script/Deploy.s.sol --broadcast --slow
/// with REACTIVE_RPC, REACTIVE_CHAIN_ID, DEST_RPC, DEST_CHAIN_ID, DEPLOYER_KEY, COMMUTO_OWNER, MORPHO, COMET, USDC, CALLBACK_PROXY,
/// COLLATERAL, ORACLE, IRM, LLTV, RATE_STEP_BPS, MIN_GAP_BLOCKS, RC_FUNDING, COMMUTO_FUNDING.
contract Deploy is Script {
    function run() external returns (CommutoReactive rc, Commuto commuto) {
        uint256 key = vm.envUint("DEPLOYER_KEY");
        MarketParams memory mp = MarketParams({
            loanToken: vm.envAddress("USDC"),
            collateralToken: vm.envAddress("COLLATERAL"),
            oracle: vm.envAddress("ORACLE"),
            irm: vm.envAddress("IRM"),
            lltv: vm.envUint("LLTV")
        });
        bytes32 marketId = keccak256(abi.encode(mp));

        uint256 reactiveFork = vm.createFork(vm.envString("REACTIVE_RPC"));
        uint256 destFork = vm.createFork(vm.envString("DEST_RPC"));
        // Not `block.chainid`: via-IR may move that read past a fork switch and record the wrong chain.
        uint256 destChainId = vm.envUint("DEST_CHAIN_ID");
        vm.selectFork(destFork);
        require(vm.getChainId() == destChainId, "DEST_RPC is not DEST_CHAIN_ID");

        vm.selectFork(reactiveFork);
        require(vm.getChainId() == vm.envUint("REACTIVE_CHAIN_ID"), "REACTIVE_RPC is not REACTIVE_CHAIN_ID");
        vm.startBroadcast(key);
        rc = new CommutoReactive{value: vm.envUint("RC_FUNDING")}(
            destChainId, vm.envAddress("MORPHO"), marketId, vm.envUint("RATE_STEP_BPS"), vm.envUint("MIN_GAP_BLOCKS")
        );
        vm.stopBroadcast();

        vm.selectFork(destFork);
        MarketParams[] memory listed = new MarketParams[](1);
        listed[0] = mp;
        address proxy = vm.envAddress("CALLBACK_PROXY");
        vm.startBroadcast(key);
        commuto = new Commuto(
            vm.envAddress("MORPHO"),
            vm.envAddress("COMET"),
            mp.loanToken,
            listed,
            IPayable(payable(proxy)),
            address(rc),
            vm.envAddress("COMMUTO_OWNER")
        );
        ICallbackProxy(proxy).depositTo{value: vm.envUint("COMMUTO_FUNDING")}(address(commuto));
        vm.stopBroadcast();

        vm.selectFork(reactiveFork);
        vm.startBroadcast(key);
        rc.setTarget(address(commuto));
        vm.stopBroadcast();
        require(rc.destinationChainId() == destChainId && rc.commuto() == address(commuto), "miswired");

        console.log("CommutoReactive", address(rc));
        console.log("Commuto", address(commuto));
        console.logBytes32(marketId);
    }
}
