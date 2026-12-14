#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
compiler=$(realpath "${1:?usage: integration.sh /path/to/goose}")
"$compiler" "$root/tests/cancellation_contracts.goose"
