#!/usr/bin/env python3
"""
Gate check script for Base Mainnet MIZAN Singularity Stack:
1. Parses compiled runtime bytecode of MizanOmnibusV3Hook, strips Solidity CBOR metadata footer,
   walks EVM opcodes (skipping PUSH1..PUSH32 immediate bytes), and asserts ZERO occurrences of
   GASPRICE (0x3a), BASEFEE (0x48), ORIGIN (0x32), and COINBASE (0x41).
2. Verifies EIP-170 runtime bytecode size <= 24576 bytes for all Base production contracts.
3. Counts non-empty source lines in contracts/MizanAlphaVaultV2.sol and asserts < 300.
4. Inspects MizanAlphaVaultV2 ABI to confirm zero admin/owner/upgrade selectors.
"""

from __future__ import annotations

import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
OUT = ROOT / "out"

FORBIDDEN_OPCODES = {
    0x3A: "GASPRICE",
    0x48: "BASEFEE",
    0x32: "ORIGIN",
    0x41: "COINBASE",
}

FORBIDDEN_VAULT_FN_NAMES = {
    "owner",
    "admin",
    "upgradeTo",
    "upgradeToAndCall",
    "pause",
    "unpause",
    "setPaused",
    "setFeeRecipient",
    "setPerfFeeBps",
    "setHook",
    "setKeeper",
    "transferOwnership",
    "renounceOwnership",
    "emergencyWithdraw",
}

PRODUCTION_CONTRACTS = [
    ("MizanOmnibusV3Hook.sol", "MizanOmnibusV3Hook"),
    ("MizanCloneFactory.sol", "MizanCloneFactory"),
    ("MizanCloneFactory.sol", "MizanPOLTaxDiversionSplitter"),
    ("MizanZeroCapUnlockExecutor.sol", "MizanZeroCapUnlockExecutor"),
    ("MizanAlphaVaultV2.sol", "MizanAlphaVaultV2"),
]


def strip_cbor_metadata(bytecode: bytes) -> tuple[bytes, int]:
    if len(bytecode) < 4:
        return bytecode, 0
    cbor_len = int.from_bytes(bytecode[-2:], "big")
    if 0 < cbor_len < len(bytecode) - 2:
        header_byte = bytecode[-2 - cbor_len]
        # Solidity appends a CBOR map (major type 5: 0xa0..0xbf) followed by 2-byte length
        if 0xA0 <= header_byte <= 0xBF:
            return bytecode[: -2 - cbor_len], cbor_len + 2
    return bytecode, 0


def scan_opcodes(code: bytes) -> list[tuple[int, int, str]]:
    hits: list[tuple[int, int, str]] = []
    pc = 0
    n = len(code)
    while pc < n:
        op = code[pc]
        if op in FORBIDDEN_OPCODES:
            hits.append((pc, op, FORBIDDEN_OPCODES[op]))
        if 0x60 <= op <= 0x7F:
            push_bytes = op - 0x5F
            pc += 1 + push_bytes
        else:
            pc += 1
    return hits


def main() -> int:
    # 1. Runtime sizes for all Base production contracts
    for sol_file, contract_name in PRODUCTION_CONTRACTS:
        artifact_path = OUT / sol_file / f"{contract_name}.json"
        if not artifact_path.exists():
            print(f"FAIL: Missing compiled artifact {artifact_path}", file=sys.stderr)
            return 1
        data = json.loads(artifact_path.read_text(encoding="utf-8"))
        hex_obj = data["deployedBytecode"]["object"]
        if hex_obj.startswith("0x"):
            hex_obj = hex_obj[2:]
        raw = bytes.fromhex(hex_obj)
        if len(raw) == 0 or len(raw) > 24_576:
            print(
                f"FAIL: {contract_name} runtime bytecode size {len(raw)} outside (0, 24576]",
                file=sys.stderr,
            )
            return 1
        print(f"[PASS] {contract_name} runtime size = {len(raw)} B (<= 24576 B)")

    # 2. MizanOmnibusV3Hook opcode disassembly gate
    hook_artifact = json.loads(
        (OUT / "MizanOmnibusV3Hook.sol" / "MizanOmnibusV3Hook.json").read_text(encoding="utf-8")
    )
    hook_hex = hook_artifact["deployedBytecode"]["object"]
    if hook_hex.startswith("0x"):
        hook_hex = hook_hex[2:]
    hook_raw = bytes.fromhex(hook_hex)
    code_only, meta_bytes = strip_cbor_metadata(hook_raw)
    if meta_bytes == 0:
        print("FAIL: Could not locate Solidity CBOR metadata trailer in MizanOmnibusV3Hook", file=sys.stderr)
        return 1
    hits = scan_opcodes(code_only)
    if hits:
        for pc, op, name in hits:
            print(f"FAIL: Forbidden opcode {name} (0x{op:02x}) found at pc={pc}", file=sys.stderr)
        return 1
    print(
        f"[PASS] MizanOmnibusV3Hook opcode scan clean "
        f"(code={len(code_only)} B, metadata={meta_bytes} B, 0x3a/0x48/0x32/0x41 count = 0)"
    )

    # 3. MizanAlphaVaultV2 LOC gate (< 300 non-empty source lines)
    vault_src_path = ROOT / "contracts" / "MizanAlphaVaultV2.sol"
    vault_lines = vault_src_path.read_text(encoding="utf-8").splitlines()
    non_empty_loc = sum(1 for ln in vault_lines if ln.strip())
    if non_empty_loc >= 300:
        print(
            f"FAIL: MizanAlphaVaultV2.sol non-empty LOC = {non_empty_loc} (must be < 300)",
            file=sys.stderr,
        )
        return 1
    print(f"[PASS] MizanAlphaVaultV2.sol non-empty LOC = {non_empty_loc} (< 300)")

    # 4. MizanAlphaVaultV2 zero admin/owner/upgrade ABI check
    vault_artifact = json.loads(
        (OUT / "MizanAlphaVaultV2.sol" / "MizanAlphaVaultV2.json").read_text(encoding="utf-8")
    )
    abi_fns = [item.get("name", "") for item in vault_artifact["abi"] if item.get("type") == "function"]
    bad_fns = [fn for fn in abi_fns if fn in FORBIDDEN_VAULT_FN_NAMES]
    if bad_fns:
        print(f"FAIL: MizanAlphaVaultV2 ABI exposes forbidden admin/upgrade functions: {bad_fns}", file=sys.stderr)
        return 1
    print(f"[PASS] MizanAlphaVaultV2 ABI zero-admin verified ({len(abi_fns)} functions)")

    return 0


if __name__ == "__main__":
    sys.exit(main())
