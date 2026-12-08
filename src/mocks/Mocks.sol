// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Attestation} from "eas-contracts/IEAS.sol";
import {ISanctionsList} from "../verified/interfaces/ISanctionsList.sol";
import {IAttestationIndexer} from "coinbase/verifications/interfaces/IAttestationIndexer.sol";

contract MockERC20 is ERC20 {
    constructor(string memory n, string memory s) ERC20(n, s) {}
    function mint(address to, uint256 amt) external { _mint(to, amt); }
}

contract MockWETH9 is ERC20 {
    constructor() ERC20("Wrapped Ether", "WETH") {}
    function deposit() external payable { _mint(msg.sender, msg.value); }
    function withdraw(uint256 amt) external { _burn(msg.sender, amt); payable(msg.sender).transfer(amt); }
    receive() external payable {}
}

contract MockSanctionsList is ISanctionsList {
    mapping(address => bool) public sanctioned;
    function setSanctioned(address a, bool v) external { sanctioned[a] = v; }
    function isSanctioned(address a) external view returns (bool) { return sanctioned[a]; }
}

contract MockIndexer is IAttestationIndexer {
    mapping(address => mapping(bytes32 => bytes32)) public uids;
    function index(bytes32) external {}
    function setUid(address recipient, bytes32 schema, bytes32 uid) external { uids[recipient][schema] = uid; }
    function getAttestationUid(address recipient, bytes32 schemaUid) external view returns (bytes32) {
        return uids[recipient][schemaUid];
    }
}

contract MockEAS {
    mapping(bytes32 => Attestation) internal _atts;
    function setAttestation(Attestation calldata a) external { _atts[a.uid] = a; }
    function getAttestation(bytes32 uid) external view returns (Attestation memory) { return _atts[uid]; }
}

/// @dev CREATE2 deployer used to mine a hook address with the required permission flags.
contract HookDeployer {
    function deploy(bytes32 salt, bytes memory initCode) external returns (address addr) {
        assembly {
            addr := create2(0, add(initCode, 0x20), mload(initCode), salt)
        }
        require(addr != address(0), "create2 failed");
    }
    function compute(bytes32 salt, bytes32 initCodeHash) external view returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, initCodeHash)))));
    }
}
