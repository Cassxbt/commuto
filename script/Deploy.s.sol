// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script, console} from "forge-std/Script.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {Commuto} from "../src/Commuto.sol";
import {CommutoReactive} from "../src/CommutoReactive.sol";
import {IMorpho, MarketParams} from "../src/interfaces/IMorpho.sol";

/// Deploys both halves in the only order that works: the Reactive contract first, then Commuto
/// pinned to it, then the Reactive contract pointed at Commuto. Funds both with plain transfers,
/// which their owners can `withdraw`. Settings come from the environment; see deploy/*.env.example.
///
/// forge script script/Deploy.s.sol --broadcast --slow --account <keystore name>
contract Deploy is Script {
    function run() external returns (CommutoReactive rc, Commuto commuto) {
        MarketParams memory mp = MarketParams({
            loanToken: vm.envAddress("USDC"),
            collateralToken: vm.envAddress("COLLATERAL"),
            oracle: vm.envAddress("ORACLE"),
            irm: vm.envAddress("IRM"),
            lltv: vm.envUint("LLTV")
        });
        bytes32 marketId = keccak256(abi.encode(mp));
        address morpho = vm.envAddress("MORPHO");
        address proxy = vm.envAddress("CALLBACK_PROXY");

        uint256 reactiveFork = vm.createFork(vm.envString("REACTIVE_RPC"));
        uint256 destFork = vm.createFork(vm.envString("DEST_RPC"));

        // Not `block.chainid`: via-IR may move that read past a fork switch and record the wrong chain.
        uint256 destChainId = vm.envUint("DEST_CHAIN_ID");
        vm.selectFork(destFork);
        require(vm.getChainId() == destChainId, "DEST_RPC is not DEST_CHAIN_ID");
        require(proxy.code.length > 0, "no callback proxy at CALLBACK_PROXY");
        (,,,, uint128 lastUpdate,) = IMorpho(morpho).market(marketId);
        require(lastUpdate != 0, "market not created on Morpho");

        vm.selectFork(reactiveFork);
        require(vm.getChainId() == vm.envUint("REACTIVE_CHAIN_ID"), "REACTIVE_RPC is not REACTIVE_CHAIN_ID");
        vm.startBroadcast();
        rc = new CommutoReactive{value: vm.envUint("RC_FUNDING")}(
            vm.envAddress("COMMUTO_OWNER"),
            destChainId,
            morpho,
            marketId,
            vm.envUint("RATE_STEP_BPS"),
            vm.envUint("MIN_GAP_BLOCKS")
        );
        vm.stopBroadcast();

        vm.selectFork(destFork);
        MarketParams[] memory listed = new MarketParams[](1);
        listed[0] = mp;
        vm.startBroadcast();
        commuto = new Commuto(
            morpho,
            vm.envAddress("COMET"),
            mp.loanToken,
            listed,
            IPayable(payable(proxy)),
            address(rc),
            vm.envAddress("COMMUTO_OWNER")
        );
        (bool funded,) = address(commuto).call{value: vm.envUint("COMMUTO_FUNDING")}("");
        require(funded, "funding Commuto failed");
        vm.stopBroadcast();
        require(commuto._CALLBACK_SENDER() == address(rc), "Commuto pinned to the wrong sender");

        vm.selectFork(reactiveFork);
        vm.startBroadcast();
        rc.setTarget(address(commuto));
        vm.stopBroadcast();
        require(rc.destinationChainId() == destChainId && rc.commuto() == address(commuto), "miswired");
        require(rc.owner() == vm.envAddress("COMMUTO_OWNER"), "Reactive contract has the wrong owner");

        console.log("CommutoReactive", address(rc));
        console.log("Commuto", address(commuto));
        console.logBytes32(marketId);
    }
}
