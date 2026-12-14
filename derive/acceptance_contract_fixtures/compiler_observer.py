#!/usr/bin/env python3
"""Record real child invocations, then exec the unchanged selected compiler.

This observer supplies no compiler result and rewrites no argument or stream.
The actual compiler performs every format/check operation and owns its exit.
"""
import hashlib
import json
import os
from pathlib import Path
import sys
import re

configuration = json.loads(Path(__file__).with_suffix(".json").read_text())
record = {"argv": sys.argv[1:], "pid": os.getpid(), "parent": os.getppid(), "cwd": os.getcwd()}
if record["argv"] and record["argv"][0] == "check":
    record["validation_sources"] = []
    for argument in record["argv"][1:]:
        if not argument.endswith(".goose"):
            continue
        source = Path(argument)
        for module in re.findall(r"^import \.([A-Za-z_][A-Za-z0-9_]*)\.codecs;$", source.read_text(), re.MULTILINE):
            stage = source.parent / module
            alias_stat, staged_stat = source.stat(), (stage / "check.goose").stat()
            record["validation_sources"].append({
                "root_alias": str(source), "stage": str(stage),
                "alias_identity": [alias_stat.st_dev, alias_stat.st_ino],
                "staged_identity": [staged_stat.st_dev, staged_stat.st_ino],
                "source_sha256": hashlib.sha256((stage / "codecs.goose").read_bytes()).hexdigest(),
            })
descriptor = os.open(configuration["log"], os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
try:
    data = (json.dumps(record, separators=(",", ":")) + "\n").encode()
    if os.write(descriptor, data) != len(data):
        raise RuntimeError("incomplete compiler invocation observation")
finally:
    os.close(descriptor)
os.execv(configuration["compiler"], [configuration["compiler"], *sys.argv[1:]])
