#!/bin/sh
# Keep Cargo's registry, build directory and lockfile out of the checkout.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export CARGO_HOME="$tmp/cargo"
cp interop/ron_reference.rs "$tmp/reference.rs"
cat > "$tmp/Cargo.toml" <<'TOML'
[package]
name = "ron_oracle"
version = "0.1.0"
edition = "2021"
[[bin]]
name = "ron_oracle"
path = "reference.rs"
[dependencies]
ron = {version = "=0.12.3", features = ["integer128"]}
serde = {version = "1", features = ["derive"]}
serde_bytes = "0.11"
TOML
cargo run --manifest-path "$tmp/Cargo.toml" -- "$tmp" "${1:-compiler/build/reproducible/goose}"
