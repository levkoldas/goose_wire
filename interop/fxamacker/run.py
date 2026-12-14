#!/usr/bin/env python3
"""Independent pinned CBOR mapping oracle, with classified policy differences."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent


def sha(data):
    return hashlib.sha256(data).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--driver", required=True, type=Path, help="built tests/exact_corpus")
    parser.add_argument("--output", type=Path, default=ROOT / "artifacts/fxamacker.json")
    args = parser.parse_args()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    work = args.output.parent / (args.output.stem + "-wires")
    work.mkdir(exist_ok=True)
    config = json.loads((HERE / "configuration.json").read_text())
    report = {"status": "running", "configuration": config, "commands": [], "fixtures": [],
              "classifications": [], "sources": {str(p.relative_to(ROOT)): sha(p.read_bytes())
                  for p in [HERE / "go.mod", HERE / "go.sum", HERE / "main.go", HERE / "configuration.json",
                            ROOT / "fixtures/exact/vectors.json", ROOT / "tests/exact_corpus.goose"]},
              "driver_sha256": sha(args.driver.read_bytes())}

    def run(argv):
        result = subprocess.run([str(a) for a in argv], cwd=HERE, text=True, capture_output=True)
        report["commands"].append({"argv": [str(a) for a in argv], "cwd": str(HERE),
                                   "returncode": result.returncode, "stdout": result.stdout, "stderr": result.stderr})
        if result.returncode:
            raise RuntimeError(f"command failed: {argv}: {result.stderr}")
        return result.stdout

    def native(source, target, profile="deterministic"):
        target.unlink(missing_ok=True)
        result = run([args.driver.resolve(), "cbor", profile, "wire", source.resolve(), target.resolve()])
        category, offset, a, b = result.strip().split("\t")
        return {"category": category, "offset": int(offset), "a": int(a), "b": int(b)}

    try:
        report["go_version"] = run(["go", "version"])
        report["modules"] = run(["go", "list", "-m", "-json", "all"])
        oracle = work.resolve() / "fxamacker-oracle"
        run(["go", "build", "-mod=readonly", "-trimpath", "-o", oracle, "."])
        report["oracle_sha256"] = sha(oracle.read_bytes())
        foreign = work.resolve() / "foreign"
        run([oracle, "emit", foreign])
        emitted = {row["id"]: row for row in json.loads((foreign / "index.json").read_text())}
        for case in config["shared_cases"]:
            case = dict(case)
            expected = bytes.fromhex(case["expected_hex"])
            # Foreign -> native, and independent specification bytes -> native -> foreign.
            # These are dynamic wire mappings, not generated arbitrary typed bindings.
            foreign_path = foreign / (case["id"] + ".cbor")
            if foreign_path.read_bytes() != expected:
                raise AssertionError("independent fxamacker bytes differ from golden: " + case["id"])
            golden = work / (case["id"] + ".golden")
            golden.write_bytes(expected)
            case["paths"] = {}
            for direction, source in [("fxamacker-to-native", foreign_path), ("native-to-fxamacker", golden)]:
                target = work / (case["id"] + "." + direction)
                observation = native(source, target)
                if observation["category"] != "None" or target.read_bytes() != expected:
                    raise AssertionError((case["id"], direction, observation))
                run([oracle, "check", case["id"], target.resolve()])
                case["paths"][direction] = dict(observation, sha256=sha(target.read_bytes()),
                                                 semantic_result="passed", deterministic_bytes="passed")
            case.update(status="passed", source_sha256=sha(expected), declaration=emitted[case["id"]]["type_declaration"])
            report["fixtures"].append(case)
        vectors = json.loads((ROOT / "fixtures/exact/vectors.json").read_text())["vectors"]
        for vector in vectors:
            if vector["backend"] != "cbor":
                continue
            source = work / (vector["id"] + ".classification")
            data = bytes.fromhex(vector["input_hex"])
            if sha(data) != vector["sha256"]:
                raise AssertionError("classification fixture hash mismatch: " + vector["id"])
            source.write_bytes(data)
            result = json.loads(run([oracle, "classify", source.resolve()]))
            observation = native(source, work / (vector["id"] + ".native"), vector["profile"])
            if observation["category"] != vector["expected_category"]:
                raise AssertionError((vector["id"], observation, vector["expected_category"]))
            report["classifications"].append({"id": vector["id"], "sha256": vector["sha256"],
                "source_classification": vector["expected_category"], "source_profile": vector["profile"],
                "failure_stage": vector.get("failure_stage", "syntax-or-semantic-input"),
                "native": observation, "fxamacker": result, "status": "classified",
                "policy": config["classification_policy"],
                "original_float_keys": vector.get("original_float_keys", [])})
        report["status"] = "passed"
        print(f"{len(report['fixtures'])} bidirectional mappings; {len(report['classifications'])} policy classifications; {args.output}")
    except BaseException as error:
        report["status"] = "failed"
        report["failure"] = str(error)
        raise
    finally:
        args.output.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main()
