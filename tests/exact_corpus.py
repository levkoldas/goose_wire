#!/usr/bin/env python3
"""Execute locked wire vectors through native APIs; never rewrite expectations."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parent.parent


def digest(data):
    return hashlib.sha256(data).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--driver", required=True, type=Path)
    parser.add_argument("--manifest", type=Path, default=ROOT / "fixtures/exact/vectors.json")
    parser.add_argument("--output", type=Path, default=ROOT / "artifacts/exact-corpus.json")
    args = parser.parse_args()
    corpus = json.loads(args.manifest.read_text())
    args.output.parent.mkdir(parents=True, exist_ok=True)
    work = args.output.parent / (args.output.stem + "-wires")
    work.mkdir(exist_ok=True)
    report = {"status": "running", "manifest_sha256": digest(args.manifest.read_bytes()),
              "driver_sha256": digest(args.driver.read_bytes()), "commands": [], "fixtures": [],
              "references": corpus["references"], "reused_evidence": corpus["reused_evidence"]}
    failures = []
    try:
        for vector in corpus["vectors"]:
            data = bytes.fromhex(vector["input_hex"])
            if digest(data) != vector["sha256"]:
                raise ValueError("fixture hash mismatch: " + vector["id"])
            source = work / (vector["id"] + ".input")
            target = work / (vector["id"] + ".output")
            source.write_bytes(data)
            target.unlink(missing_ok=True)
            command = [str(args.driver.resolve()), vector["backend"], vector["profile"],
                       vector["type"], str(source.resolve()), str(target.resolve())]
            result = subprocess.run(command, cwd=ROOT, text=True, capture_output=True)
            report["commands"].append({"argv": command, "returncode": result.returncode,
                                       "stdout": result.stdout, "stderr": result.stderr})
            row = dict(vector, status="failed")
            if result.returncode == 0:
                category, offset, a, b = result.stdout.strip().split("\t")
                row.update(actual_category=category, actual_offset=int(offset), actual_a=int(a), actual_b=int(b))
                matches = category == vector["expected_category"]
                if "expected_offset" in vector:
                    matches = matches and int(offset) == vector["expected_offset"]
                if "expected_a" in vector:
                    matches = matches and int(a) == vector["expected_a"]
                if "expected_b" in vector:
                    matches = matches and int(b) == vector["expected_b"]
                if "expected_hex" in vector:
                    actual = target.read_bytes()
                    row.update(actual_hex=actual.hex(), actual_sha256=digest(actual))
                    matches = matches and actual.hex() == vector["expected_hex"]
                if category != "None":
                    matches = matches and not target.exists()
                row["status"] = "passed" if matches else "failed"
            if row["status"] != "passed":
                failures.append(vector["id"])
            report["fixtures"].append(row)
        report["status"] = "failed" if failures else "passed"
        report["failures"] = failures
        if failures:
            raise SystemExit("exact fixture failures: " + ", ".join(failures))
        print(f"{len(report['fixtures'])} exact vectors passed; {args.output}")
    except BaseException as error:
        report["status"] = "failed"
        report["failure"] = str(error)
        raise
    finally:
        args.output.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main()
