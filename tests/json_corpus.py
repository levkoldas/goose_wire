#!/usr/bin/env python3
"""Run native strict JSON against unchanged upstream classifications."""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

REVISION = "1ef36fa01286573e846ac449e8683f8833c5b26a"
OVERRIDES = {
    "y_object_duplicated_key.json": "strict decoded-name duplicates are rejected even with different values",
    "y_object_duplicated_key_and_value.json": "strict decoded-name duplicates are rejected even with identical values",
}


class PolicyError(ValueError):
    pass


def pairs(items):
    result = {}
    for key, value in items:
        if key in result:
            raise PolicyError("DuplicateField")
        result[key] = value
    return result


def reject_constant(text):
    raise PolicyError("Syntax")


def number(text):
    if len(text) > 1024:
        raise PolicyError("LimitExceeded")
    # Preserve the token without converting through binary64 or huge powers.
    return None


def strict_expected(data):
    try:
        text = data.decode("utf-8", errors="strict")
        if text.startswith("\ufeff"):
            return False
        value = json.loads(text, object_pairs_hook=pairs, parse_int=number,
                           parse_float=number, parse_constant=reject_constant)
        pending = [(value, 0)]
        while pending:
            item, depth = pending.pop()
            if isinstance(item, str):
                item.encode("utf-8", errors="strict")
                if len(item.encode("utf-8")) > 16777216:
                    return False
            elif isinstance(item, (list, dict)):
                if depth >= 128:
                    return False
                if isinstance(item, dict):
                    if len(item) > 100000:
                        return False
                    pending.extend((key, depth + 1) for key in item)
                    pending.extend((value, depth + 1) for value in item.values())
                else:
                    if len(item) > 1000000:
                        return False
                    pending.extend((value, depth + 1) for value in item)
        return True
    except (UnicodeError, json.JSONDecodeError, PolicyError, RecursionError):
        return False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--driver", required=True, type=Path)
    parser.add_argument("--corpus", type=Path, default=Path("fixtures/JSONTestSuite"))
    parser.add_argument("--output", type=Path, default=Path("artifacts/json-corpus.json"))
    args = parser.parse_args()
    files = sorted((args.corpus / "test_parsing").glob("[yni]_*.json"))
    if not files:
        raise SystemExit("JSONTestSuite parsing corpus is empty")
    completed = subprocess.run([str(args.driver.resolve()), *(str(p) for p in files)],
                               check=True, text=True, capture_output=True)
    rows = completed.stdout.splitlines()
    if len(rows) != len(files):
        raise AssertionError(("native driver output count", len(rows), len(files), completed.stdout))
    records = []
    failures = []
    for path, row in zip(files, rows):
        returned_path, category, offset = row.split("\t")
        if returned_path != str(path):
            raise AssertionError(("native driver path mismatch", path, returned_path))
        data = path.read_bytes()
        label = path.name[0]
        expected = (path.name not in OVERRIDES) if label == "y" else False if label == "n" else strict_expected(data)
        passed = (category == "ok") == expected
        if path.name in OVERRIDES:
            passed = passed and category == "DuplicateField"
        record = {"corpus": "JSONTestSuite", "revision": REVISION,
                  "path": str(path.relative_to(args.corpus)), "sha256": hashlib.sha256(data).hexdigest(),
                  "upstream_classification": label, "profile": "json.strict",
                  "expected_syntax_acceptance": expected, "actual_category": category,
                  "actual_offset": int(offset), "passed": passed,
                  "typed_result": "not exercised by syntax corpus"}
        if label == "i":
            record["policy_decision"] = "scalar UTF-8, strict grammar, duplicates rejected, bounded exact numeric lexemes"
        if path.name in OVERRIDES:
            record["policy_override"] = OVERRIDES[path.name]
        records.append(record)
        if not passed:
            failures.append(record)
    report = {"profile": "json.strict", "upstream_revision": REVISION,
              "classification_counts": dict(Counter(row["upstream_classification"] for row in records)),
              "passed": not failures, "fixtures": records}
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", dir=args.output.parent, delete=False) as handle:
        json.dump(report, handle, indent=2, sort_keys=True)
        handle.write("\n")
        temporary = handle.name
    os.replace(temporary, args.output)
    for failure in failures:
        print(json.dumps(failure, sort_keys=True))
    if failures:
        raise SystemExit(f"JSON corpus: {len(failures)}/{len(records)} mismatches")
    print(f"JSON strict policy corpus passed: {len(records)} fixtures, {len(OVERRIDES)} explicit duplicate overrides")


if __name__ == "__main__":
    main()
