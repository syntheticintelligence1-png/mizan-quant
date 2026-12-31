#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/$1"
shift
"${FORGE:-forge}" test --offline --use "${SOLC:-0.8.26}" -vv "$@"
