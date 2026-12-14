#!/usr/bin/env python3
"""Compare native build-embedded source hashes with actual compiler dependencies."""
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import sys

root = Path(__file__).resolve().parent.parent
compiler = str(Path(sys.argv[1]).resolve(strict=True))

def invoke(*args):
    result = subprocess.run([compiler, *map(str, args)], cwd=root, check=True, stdout=subprocess.PIPE, text=True)
    return json.loads(result.stdout)

inventory = invoke(root / "derive/source_identity_test.goose")
metadata = invoke("describe-types", root / "derive/main.goose", "--type", "goose_wire_derive_source_identity::Dependency")
registered = {}
revision = hashlib.sha256()

def frame(value):
    revision.update(struct.pack(">Q", len(value)))
    revision.update(value)

frame(b"goose.goose_wire-generator-source/2")
for source in inventory["sources"]:
    name = source["module"]
    path = root / ("compiler/" + name if name.startswith("stdlib/") else name)
    path = path.resolve(strict=True)
    digest = hashlib.sha256(path.read_bytes()).digest()
    assert digest.hex() == source["digest"], f"embedded implementation bytes differ: {name}"
    assert path not in registered, f"duplicate implementation source: {name}"
    registered[path] = digest
    frame(name.encode())
    frame(digest)
assert revision.hexdigest() == inventory["revision"], "native revision does not hash actual framed implementation inputs"
stdlib = {path.name: digest for path, digest in registered.items() if path.parent == root / "compiler/stdlib"}
for dependency in metadata["dependencies"]:
    if dependency.get("kind") == "build_configuration":
        continue
    path = Path(dependency["module"]).resolve(strict=True)
    if path in registered:
        continue
    # Compiler-selected stdlib directories may be extracted copies of this build's sources.
    if path.name in stdlib and hashlib.sha256(path.read_bytes()).digest() == stdlib[path.name]:
        continue
    raise AssertionError(f"generator dependency missing from compiled source identity: {path}")
print("source identity: native SHA-256 values, framed revision, compiler-resolved dependency closure")
