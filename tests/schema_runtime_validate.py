#!/usr/bin/env python3
"""Compare emitted schemas with actual native typed-decoder observations."""
import json
import sys

from jsonschema import Draft202012Validator


def main():
    expected = {
        "runtime_bool": ("exact", 7),
        "runtime_text_bytes": ("over-approximation", 6),
        "runtime_float": ("over-approximation", 6),
        "runtime_numeric_budget": ("over-approximation", 3),
        "runtime_integer_lexeme": ("over-approximation", 8),
    }
    seen = set()
    comparisons = 0
    witnesses = {}
    for line in sys.stdin:
        record = json.loads(line)
        name = record["name"]
        if name in seen or name not in expected:
            raise AssertionError(f"unexpected or repeated native record: {name}")
        seen.add(name)
        fidelity, count = expected[name]
        schema = record["schema"]
        Draft202012Validator.check_schema(schema)
        if schema["$schema"] != "https://json-schema.org/draft/2020-12/schema":
            raise AssertionError(f"incorrect schema dialect: {name}")
        if schema["x-goose_wire-fidelity"] != fidelity:
            raise AssertionError(f"incorrect declared fidelity: {name}")
        root = schema["$defs"][schema["$ref"].removeprefix("#/$defs/")]
        checks = root["x-goose_wire-runtime-only"]
        if name == "runtime_integer_lexeme" and (
            not root["x-goose_wire-reasons"] & 512 or not any("integer lexemes" in check for check in checks)
        ):
            raise AssertionError("integer lexeme policy must be declared, not inferred from witnesses")
        if name in {"runtime_float", "runtime_numeric_budget"} and (
            not root["x-goose_wire-reasons"] & 1 or not any("IEEE target rounding" in check for check in checks)
        ):
            raise AssertionError("float rounding policy must be declared, not inferred from witnesses")
        if len(record["instances"]) != count:
            raise AssertionError(f"incomplete native comparison set: {name}")
        validator = Draft202012Validator(schema)
        runtime_accepts = runtime_rejects = 0
        witnesses[name] = set()
        for observation in record["instances"]:
            wire = observation["wire"]
            instance = json.loads(wire)
            runtime = observation["runtime"]
            if type(runtime) is not bool:
                raise AssertionError("native acceptance must be a Boolean")
            schema_accepts = validator.is_valid(instance)
            if fidelity == "exact" and runtime != schema_accepts:
                raise AssertionError(f"runtime/schema disagreement: {name}: {wire}")
            if runtime and not schema_accepts:
                raise AssertionError(f"schema excludes a runtime value: {name}: {wire}")
            if runtime:
                runtime_accepts += 1
                if observation["category"] != "None":
                    raise AssertionError(f"successful native result has error: {name}: {wire}")
            else:
                runtime_rejects += 1
                if observation["category"] in {"None", "InternalInvariant"}:
                    raise AssertionError(f"invalid native rejection category: {name}: {wire}")
                if schema_accepts:
                    witnesses[name].add((wire, observation["category"]))
            comparisons += 1
        if not runtime_accepts or not runtime_rejects:
            raise AssertionError(f"comparison lacks actual acceptance/rejection: {name}")
        if fidelity != "exact" and not witnesses[name]:
            raise AssertionError(f"no runtime-only rejection witness: {name}")
        if fidelity != "exact" and not schema["x-goose_wire-runtime-only"]:
            raise AssertionError(f"runtime-only contract not disclosed: {name}")
    if seen != set(expected):
        raise AssertionError(f"missing native records: {set(expected) - seen}")
    required_witnesses = {
        "runtime_text_bytes": {('"aa"', "InvalidLength"), ('"☃☃"', "InvalidLength")},
        "runtime_float": {("1e100", "Range")},
        "runtime_numeric_budget": {("123", "LimitExceeded"), ("1e0", "LimitExceeded")},
        "runtime_integer_lexeme": {("1.0", "Range"), ("1e0", "Range")},
    }
    for name, required in required_witnesses.items():
        if not required <= witnesses[name]:
            raise AssertionError(f"missing concrete runtime-only rejection: {name}: {required - witnesses[name]}")
    print(f"{comparisons} actual native runtime/schema comparisons passed")


if __name__ == "__main__":
    main()
