#!/usr/bin/env python3
"""Construct the inline manifest from the actual compiler export identities."""
import json
from pathlib import Path
import sys

metadata = json.loads(Path(sys.argv[1]).read_text())
operations = ["begin", "position", "boolean", "unsigned", "signed", "signed128", "float32", "float64", "character", "text", "bytes", "unit", "none", "begin_compound", "end_compound", "identity", "finish", "abort", "complete", "scalar"]
result = next(t["spelling"] for t in metadata["types"] if t.get("origin") == "external_count::Result" and t.get("storage") == "variable")
policy = {
    "roots": ["external_count::Record", "external_count::Unsupported"],
    "types": {
        "external_count::Record": {"derive": ["serialize"]},
        "external_count::Unsupported": {"derive": ["serialize"]},
    },
    "backends": [{
        "schema": "goose.goose_wire-backend/1",
        "name": "count",
        "compiler_commit": metadata["compiler_commit"],
        "encoder": "external_count::Encoder",
        "completion": result,
        "functions": {op: f"external_count::{op}" for op in operations},
        "capabilities": {"model": [1, 7, 15, 26], "formats": ["count"], "directions": ["serialize"], "profiles": ["events-v1"]},
        "selection": {"types": ["external_count::Record"], "format": "count", "direction": "serialize", "profile": "events-v1"},
        "ownership": {"completion": "owned", "input": "transient", "transient": "call", "owner": "caller"},
        "chunks": "none",
        "readable": False,
        "canonical": None,
    }],
}
print(json.dumps(policy, indent=2))
