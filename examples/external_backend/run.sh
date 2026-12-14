#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
exec bash "$root/derive/backend_integration.sh" "${1:?usage: bash examples/external_backend/run.sh /path/to/exporter-enabled/goose}"
