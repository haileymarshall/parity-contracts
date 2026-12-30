// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Base64} from "@openzeppelin/contracts/utils/Base64.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {ParityBook, IRenderer} from "./ParityBook.sol";

/// @notice Draws a position as an on-chain image, and lists what someone holds. Holds nothing and decides nothing.
contract PositionRenderer is IRenderer {
    using Strings for uint256;

    /// @notice Someone's positions in a book, among numbers `from` to `to`, with what each pays now. For wallets and the site.
    function positionsOf(ParityBook book, address owner, uint256 from, uint256 to)
        external
        view
        returns (uint256[] memory ids, ParityBook.Position[] memory list, uint256[] memory values)
    {
        to = to > book.nextId() ? book.nextId() : to;
        uint256 n;
        for (uint256 i = from; i < to; ++i) {
            if (_owns(book, owner, i)) ++n;
        }
        ids = new uint256[](n);
        list = new ParityBook.Position[](n);
        values = new uint256[](n);
        n = 0;
        for (uint256 i = from; i < to; ++i) {
            if (!_owns(book, owner, i)) continue;
            ids[n] = i;
            list[n] = book.position(i);
            if (block.timestamp >= list[n].maturity) {
                values[n] = book.settleValue(i);
            } else {
                try book.closeValue(i) returns (uint256 v) {
                    values[n] = v;
                } catch {}
            }
            ++n;
        }
    }

    function _owns(ParityBook book, address owner, uint256 id) private view returns (bool) {
        try book.ownerOf(id) returns (address a) {
            return a == owner;
        } catch {
            return false;
        }
    }

    function tokenURI(ParityBook book, uint256 id) external view returns (string memory) {
        ParityBook.Position memory p = book.position(id);
        IERC20Metadata a = IERC20Metadata(address(book.asset()));
        string memory kind = p.kind == ParityBook.Kind.LOCK ? "Rate lock" : p.kind == ParityBook.Kind.EARN ? "Fixed deposit" : "Rate cap";
        string memory rate = _pct(p.kind == ParityBook.Kind.CAP ? p.strike : p.rate);
        string memory size = string.concat((uint256(p.notional) / 10 ** a.decimals()).toString(), " ", a.symbol());
        string memory svg = string.concat(
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 400 400" font-family="Georgia,serif"><rect width="400" height="400" fill="#f4f1ea"/><rect x="0" y="196" width="400" height="8" fill="#1b2a6b"/><text x="28" y="58" font-size="22" fill="#1b2a6b">',
            kind,
            '</text><text x="28" y="168" font-size="84" fill="#14161f">',
            rate,
            '</text><text x="28" y="252" font-size="24" fill="#14161f">',
            size,
            '</text><text x="28" y="366" font-size="16" fill="#565b6e">Parity no. ',
            id.toString(),
            "</text></svg>"
        );
        return string.concat(
            "data:application/json;base64,",
            Base64.encode(
                bytes(
                    string.concat(
                        '{"name":"Parity ', kind, " #", id.toString(), '","description":"', kind, " at ", rate, " on ", size,
                        '. Paid for in full: it cannot be liquidated.","attributes":[{"trait_type":"Rate","value":"', rate,
                        '"},{"display_type":"date","trait_type":"Matures","value":', uint256(p.maturity).toString(),
                        '}],"image":"data:image/svg+xml;base64,', Base64.encode(bytes(svg)), '"}'
                    )
                )
            )
        );
    }

    function _pct(uint256 wad) internal pure returns (string memory) {
        uint256 bp = (wad + 0.5e14) / 1e14;
        uint256 d = bp % 100;
        return string.concat((bp / 100).toString(), d < 10 ? ".0" : ".", d.toString(), "%");
    }
}
