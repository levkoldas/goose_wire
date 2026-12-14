#!/usr/bin/env python3
"""Linux native validation bridge: real compiler checks and OS isolation."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", type=Path)
    parser.add_argument("--cc", default=os.environ.get("CC", "cc"))
    parser.add_argument("--output", type=Path, default=Path("artifacts/native-validation-conformance.json"))
    args = parser.parse_args()
    if not sys.platform.startswith("linux"):
        raise SystemExit("native validation bridge conformance is supported only on Linux")
    compiler = args.compiler.resolve(strict=True)
    source = Path(__file__).resolve().with_name("validation_native.c")
    runtime = source.parent.parent / "compiler" / "src" / "runtime"
    report = {"passed": False, "compiler_sha256": hashlib.sha256(compiler.read_bytes()).hexdigest(),
              "sources": {str(path.relative_to(source.parent.parent)): hashlib.sha256(path.read_bytes()).hexdigest()
                          for path in (source, runtime / "runtime_os.h", runtime / "runtime_ext.h")},
              "commands": []}

    def run(command):
        command = [str(item) for item in command]
        result = subprocess.run(command, capture_output=True, text=True, timeout=180)
        report["commands"].append({"command": command, "returncode": result.returncode,
                                   "stdout": result.stdout, "stderr": result.stderr})
        if result.returncode:
            raise RuntimeError(f"native validation conformance failed: {command}\n{result.stdout}{result.stderr}")
        return result

    try:
        with tempfile.TemporaryDirectory(prefix="goose native validation ") as temporary:
            root = Path(temporary)
            package = root / "package with spaces"
            package.mkdir()
            executable = root / "validation native"
            run(shlex.split(args.cc) + ["-O2", source, "-o", executable, "-lm", "-pthread", "-ldl"])
            result = run([executable, compiler, package, executable])
            if result.stdout.strip() != "native validation conformance passed":
                raise AssertionError("native validation conformance did not finish")
        report["passed"] = True
    finally:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    print("native validation conformance passed")


if __name__ == "__main__":
    main()
