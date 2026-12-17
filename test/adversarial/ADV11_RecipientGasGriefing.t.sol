// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {RouteEscrow} from "../../src/RouteEscrow.sol";
import {BaseTest} from "../Base.t.sol";

/// @notice Expands its memory to `n` bytes on receive, then either returns all of it or returns nothing.
contract BombRecipient {
    uint256 public immutable n;
    bool public immutable returnIt;

    constructor(uint256 n_, bool r) {
        n = n_;
        returnIt = r;
    }

    receive() external payable {
        uint256 size = n;
        bool r = returnIt;
        assembly {
            mstore(sub(size, 32), 1)
            if r { return(0, size) }
            return(0, 0)
        }
    }
}

/// @notice ADV-11 regression. The ETH payout no longer copies return data into the escrow frame, so a recipient that
///         returns a large buffer costs the relayer no more than one that returns nothing.
contract ADV11_RecipientGasGriefing is BaseTest {
    function _run(address payable to) internal returns (uint256 gasUsed) {
        RouteEscrow.Order memory o = _order(0, 0, address(0), to, 1 ether);
        bytes memory sig = _sign(bare, o, signerPk);
        uint256 g = gasleft();
        vm.prank(relayer);
        bare.execute(o, sig);
        gasUsed = g - gasleft();
    }

    function test_ADV11_returnDataIsNotCopied() public {
        _fund(bare, _routeId(signer, salt), address(0), 1 ether);
        uint256 snap = vm.snapshotState();
        uint256 quiet = _run(payable(address(new BombRecipient(320_000, false))));
        vm.revertToState(snap);
        uint256 loud = _run(payable(address(new BombRecipient(320_000, true))));
        assertLt(loud > quiet ? loud - quiet : 0, 2_000, "no copy charged to the escrow frame");
    }
}
