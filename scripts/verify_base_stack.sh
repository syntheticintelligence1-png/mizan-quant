#!/usr/bin/env bash
set -euo pipefail

export PATH="$HOME/.foundry/bin:$HOME/.cargo/bin:$PATH"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

ANVIL_PID=""
cleanup() {
  if [[ -n "${ANVIL_PID}" ]]; then
    kill "${ANVIL_PID}" >/dev/null 2>&1 || true
    wait "${ANVIL_PID}" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

echo "=== [1/7] Forge Build & Contract Sizes ==="
forge build
forge build --sizes || true

echo "=== [2/7] Baseline Unit & Challenger Regression Tests ==="
forge test --match-contract "MizanDynamicFeeHookTest|MizanV2HookTest|MizanV4InverseRoutingTest|MizanChallengerProbesTest" -vv

echo "=== [3/7] Base Mainnet (8453) Fork, Fuzz & Invariant Suites ==="
PRIMARY_RPC="${BASE_RPC_URL:-https://base-rpc.publicnode.com}"
FORK_CONTRACTS="MizanOmnibusV3BaseForkTest|MizanZeroCapBaseForkTest|MizanAlphaVaultV2Test|MizanBaseStackInvariantTest"

pick_working_rpc() {
  for candidate in "$@"; do
    if [[ -n "$candidate" ]] && BLK=$(cast block-number --rpc-url "$candidate" 2>/dev/null); then
      echo "$candidate|$BLK"
      return 0
    fi
  done
  return 1
}

RPC_AND_BLK="$(pick_working_rpc "$PRIMARY_RPC" "https://mainnet.base.org" "https://base.drpc.org")"
RPC_URL="${RPC_AND_BLK%|*}"
FORK_BLOCK="${RPC_AND_BLK#*|}"
echo "Using Base fork RPC: $RPC_URL @ block $FORK_BLOCK"

if ! forge test --match-contract "$FORK_CONTRACTS" --fork-url "$RPC_URL" --fork-block-number "$FORK_BLOCK" -vv; then
  echo "WARN: Primary Base RPC failed or rate-limited; starting local Anvil fork fallback..."
  FALLBACK_AND_BLK="$(pick_working_rpc "https://mainnet.base.org" "https://base.drpc.org" "$PRIMARY_RPC")"
  FALLBACK_RPC="${FALLBACK_AND_BLK%|*}"
  anvil --fork-url "$FALLBACK_RPC" --fork-block-number "$FORK_BLOCK" --chain-id 8453 --port 18545 --silent &
  ANVIL_PID=$!
  for _ in $(seq 1 30); do
    if cast block-number --rpc-url "http://127.0.0.1:18545" >/dev/null 2>&1; then
      break
    fi
    sleep 1
  done
  forge test --match-contract "$FORK_CONTRACTS" --fork-url "http://127.0.0.1:18545" -vv
fi

echo "=== [4/7] Bytecode Opcode, EIP-170 Size, LOC & Zero-Admin ABI Gate ==="
python3 scripts/check_bytecode_and_loc.py

echo "=== [5/7] Rust Workspace Build & Release Tests ==="
(cd rust_engine2 && cargo build --workspace && cargo test --workspace --release)

echo "=== [6/7] Bounded Live Base Shadow Run (Zero Broadcasts) ==="
(cd rust_engine2 && cargo run --release -p mizan-base-arb -- --shadow --max-ticks 6 --timeout-sec 25)

echo "=== [7/7] Secret Hygiene Check (.env.local untouched) ==="
GIT_STATUS_OUT="$(git status --short)"
echo "$GIT_STATUS_OUT"
if echo "$GIT_STATUS_OUT" | grep -q '\.env\.local'; then
  echo "FAIL: .env.local appears modified or untracked in git status!" >&2
  exit 1
fi

echo "=== ALL BASE STACK GATES PASSED ==="
