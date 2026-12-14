#!/usr/bin/env python3
"""Validate native Goose JSONL output, never implement schema export in Python.

Prerequisites: jsonschema (Draft202012Validator), referencing, and a checkout of
https://github.com/json-schema-org/JSON-Schema-Test-Suite (current validation/
layout). This checks the independent validator against its anyOf, required and
additionalProperties corpus before checking every emitted schema/metaschema and
fixture instance. It is not a claim of full JSON Schema Test Suite coverage or
of runtime Goose codec acceptance for approximate/opaque nodes.

Example, from the repository root (bash pipefail prevents hidden Goose failure):
  set -o pipefail
  goose-v2026.4-linux-x64/goose goose_wire/schema_test.goose \
    --stdlib goose-v2026.4-linux-x64/stdlib | \
    python tests/schema_validate.py --suite /path/to/JSON-Schema-Test-Suite
"""

import argparse
import importlib.metadata
import json
from pathlib import Path
import re
import sys

from jsonschema import Draft202012Validator
from referencing import Registry, Resource
from referencing.jsonschema import DRAFT202012


def compatible(constraints: str) -> bool:
    """The suite's published compatibility algorithm, for draft 2020-12."""
    result = True
    for constraint in constraints.split(","):
        match = re.fullmatch(r"(<=|=)?(\d+)", constraint)
        if match is None:
            raise ValueError(f"unknown suite compatibility constraint: {constraint}")
        operator, version_text = match.groups()
        version = int(version_text)
        if operator == "<=":
            result = 2020 <= version
        elif operator == "=":
            result = 2020 == version
        else:
            result = 2020 >= version
        if 2020 <= version:
            break
    return result


def check_oracle(suite: Path) -> int:
    total = 0
    for keyword in ("anyOf", "required", "additionalProperties"):
        path = suite / "validation" / "tests" / f"{keyword}.json"
        collection = json.loads(path.read_text(encoding="utf-8"))
        for case in collection["tests"]:
            if not compatible(case.get("compatibility", "0")):
                continue
            # These three structural-keyword collections need no format mode.
            # Reject new requirements instead of silently ignoring a suite tag.
            if case.get("tags"):
                raise ValueError(f"unsupported oracle mode in {path}: {case['tags']}")
            registry = Registry()
            for uri, contents in case.get("externalSchemas", {}).items():
                registry = registry.with_resource(
                    uri, Resource(contents=contents, specification=DRAFT202012)
                )
            Draft202012Validator.check_schema(case["schema"])
            validator = Draft202012Validator(case["schema"], registry=registry)
            for test in case["tests"]:
                observed = validator.is_valid(test["data"])
                if observed != test["valid"]:
                    raise AssertionError(
                        f"oracle disagreement: {path}: {case['description']}: "
                        f"{test['description']}: expected {test['valid']}, got {observed}"
                    )
                total += 1
    if total == 0:
        raise AssertionError("no independent-validator corpus cases ran")
    return total


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--suite", required=True, type=Path)
    args = parser.parse_args()
    oracle_cases = check_oracle(args.suite)
    names = set()
    instances = 0
    expected = {
        "ordinary_input", "ordinary_output", "recursive_input", "untagged_overlap",
        "default_no_execution", "custom_opaque", "custom_supplied_schema",
        "flatten_known", "flatten_dynamic", "enum_internal", "enum_adjacent", "enum_external",
        "escaped_names", "wide_range",
        "sequence_bounds", "sequence_empty_bound", "sequence_fixed_bound",
        "bytes_bounds", "map_bounds", "text_byte_bounds",
        "type_conversion_input", "type_conversion_output",
        "type_conversion_propagation", "type_conversion_opaque",
        "conditional_presence_output", "conditional_presence_input",
        "capture_bag", "capture_object",
        "enum_internal_fallback", "enum_adjacent_fallback", "enum_fallback_output", "enum_external_fallback",
        "struct_tag_input", "struct_tag_output", "flatten_struct_tag",
        "flatten_internal_input", "flatten_internal_output", "flatten_internal_capture", "flatten_internal_pair",
    }
    for line in sys.stdin:
        record = json.loads(line)
        name = record["name"]
        if name in names:
            raise AssertionError(f"duplicate fixture: {name}")
        names.add(name)
        schema = record["schema"]
        Draft202012Validator.check_schema(schema)
        if schema["$schema"] != "https://json-schema.org/draft/2020-12/schema":
            raise AssertionError(f"wrong dialect in {name}")
        if schema["x-goose_wire-fidelity"] not in {"exact", "over-approximation", "opaque"}:
            raise AssertionError(f"missing fidelity in {name}")
        for key, node in schema["$defs"].items():
            if not key.startswith(("serialize_strict_json_", "deserialize_strict_json_")):
                raise AssertionError(f"unstable definition key in {name}: {key}")
            if node["x-goose_wire-fidelity"] not in {"exact", "over-approximation", "opaque"}:
                raise AssertionError(f"missing per-node fidelity in {name}: {key}")
            checks = node.get("x-goose_wire-runtime-only", [])
            if not checks or "identical duplicate property occurrences" not in checks:
                raise AssertionError(f"missing parser/runtime limitations in {name}: {key}")
            reasons = node["x-goose_wire-reasons"]
            if reasons & 512:
                if node["x-goose_wire-fidelity"] == "exact" or not any("integer lexemes" in check for check in checks):
                    raise AssertionError(f"integer lexical overapproximation hidden in {name}: {key}")
            if reasons & 1 and not any("IEEE target rounding" in check for check in checks):
                raise AssertionError(f"float rounding limitation hidden in {name}: {key}")
            if reasons & (4 | 16 | 256) and not any("effects" in check for check in checks):
                raise AssertionError(f"hook effects limitation hidden in {name}: {key}")
            if reasons & 1024 and not any("immutable source leases" in check for check in checks):
                raise AssertionError(f"borrow lease limitation hidden in {name}: {key}")
            # No pure annotation provider is configured in these fixtures.
            # Do not invent defaults or imply annotations are validation.
            if any(annotation in node for annotation in ("default", "format", "readOnly", "writeOnly", "contentEncoding")):
                raise AssertionError(f"unconfigured annotation invented in {name}: {key}")
        if name == "default_no_execution":
            root = schema["$defs"][schema["$ref"].removeprefix("#/$defs/")]
            if "default" in root or "default" in root["properties"]["value"]:
                raise AssertionError("factory result was invented as a schema default")
        if name == "untagged_overlap":
            root = schema["$defs"][schema["$ref"].removeprefix("#/$defs/")]
            if "oneOf" in root or len(root["anyOf"]) != 2:
                raise AssertionError("overlapping alternatives must use anyOf")
        if name in {"capture_bag", "capture_object"}:
            root = schema["$defs"][schema["$ref"].removeprefix("#/$defs/")]
            if root["additionalProperties"] != {} or not root["x-goose_wire-reasons"] & 2048:
                raise AssertionError("dynamic capture must remain an explicitly approximate open object")
            if name == "capture_object" and "bag" in root["properties"]:
                raise AssertionError("capture storage field leaked into named wire properties")
        validator = Draft202012Validator(schema)
        if name == "text_byte_bounds":
            root = schema["$defs"][schema["$ref"].removeprefix("#/$defs/")]
            if (
                schema["x-goose_wire-fidelity"] != "over-approximation"
                or root["x-goose_wire-fidelity"] != "over-approximation"
                or root["minLength"] != 2
                or root["maxLength"] != 5
                or root["x-goose_wire-minBytes"] != 5
                or root["x-goose_wire-maxBytes"] != 5
                or not root["x-goose_wire-runtime-only"]
            ):
                raise AssertionError("UTF-8 byte bounds must not claim exact scalar lengths")
            for instance in ("abcde", "é☃"):
                if len(instance.encode("utf-8")) != 5 or not validator.is_valid(instance):
                    raise AssertionError("byte-valid input excluded by approximate text schema")
            for instance in ("aa", "☃☃"):
                if len(instance.encode("utf-8")) == 5 or not validator.is_valid(instance):
                    raise AssertionError("missing documented runtime-only byte-length witness")
        for label, accepted in (("valid", True), ("invalid", False)):
            for instance in record[label]:
                if validator.is_valid(instance) != accepted:
                    errors = [error.message for error in validator.iter_errors(instance)]
                    raise AssertionError(f"{name}/{label}: {instance!r}: {errors}")
                instances += 1
    if names != expected:
        raise AssertionError(f"fixture set differs: missing={expected - names}, extra={names - expected}")
    print(
        f"jsonschema {importlib.metadata.version('jsonschema')}: "
        f"{oracle_cases} oracle cases, {len(names)} native schemas, {instances} instances passed"
    )


if __name__ == "__main__":
    main()
