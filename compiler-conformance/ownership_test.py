#!/usr/bin/env python3
"""Native ownership and suspended-source lifetime/type/const compiler fixtures.

Const-view rejection is not an exclusive-borrow proof: the caller must keep
transport bytes unchanged through mutable aliases while an operation is active.
Same-type source identity and epoch mismatches remain runtime API checks.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", type=Path)
    parser.add_argument("--output", type=Path, default=Path("artifacts/ownership-conformance.json"))
    args = parser.parse_args()
    compiler = args.compiler.resolve()
    directory = Path(__file__).resolve().parent / "ownership"
    cases = [
        ("positive.goose", True, []),
        ("../../compiler/test/lifetimes/storage_size_linear.goose", True, []),
        ("../../compiler/test/errors_tc/storage_size_linear_dropped.goose", False, [
            r"this linear u64 is dropped"]),
        ("../../compiler/test/errors_tc/empty_array_storage_size.goose", False, [
            r"cannot infer the element type of \[\]: storage_size gives it none"]),
        ("../../compiler/test/errors_tc/storage_size_function.goose", False, [
            r"storage_size requires a value with a runtime storage type"]),
        ("../../compiler/test/errors_tc/store_source_recursive_slot.goose", False, [
            r"cannot clear a while bx is still used: a reference into it was stored there"]),
        ("../../compiler/test/errors_tc/growshrink_merged_slot_load.goose", False, [
            r"storing a reference that may point into G, which holds a grow-shrink array"]),
        ("../../compiler/test/errors_tc/implicit_growshrink_ref_to_slice.goose", False, [
            r"storing a reference into items, which holds a grow-shrink array"]),
        ("../../compiler/test/lifetimes/defer_shrink_exits.goose", True, []),
        ("../../compiler/test/errors_tc/defer_shrink_return_callee.goose", False, [
            r"cannot return a value that may point into xs: the defer at"]),
        ("../../compiler/test/errors_tc/defer_shrink_return_ref.goose", False, [
            r"cannot return a value that may point into xs: the defer at"]),
        ("../../compiler/test/errors_tc/defer_shrink_return_global.goose", False, [
            r"cannot return a value that may point into g: the defer at"]),
        ("../../compiler/test/errors_tc/defer_shrink_block_tail.goose", False, [
            r"cannot end a block with a value that may point into xs: the defer at"]),
        ("../../compiler/test/errors_tc/defer_shrink_break_value.goose", False, [
            r"cannot break with a value that may point into xs: the defer at"]),
        ("scratch_escape.goose", False, [r"returning a reference rooted in scratch", r"dies with this function"]),
        ("stored_grow_shrink.goose", False, [
            r"storing a reference into ws\.bytes", r"grow-shrink array",
            r"never stored", r"stored_grow_shrink\.goose:5"]),
        ("../../compiler/test/lifetimes/root_stored_reference_shrink.goose", True, []),
        ("../../compiler/test/errors_tc/root_stored_reference_growshrink.goose", False, [
            r"storing a reference", r"scratch", r"grow-shrink array",
            r"root_stored_reference_growshrink\.goose:5"]),
        ("../../compiler/test/lifetimes/literal_sequence_shrink.goose", True, []),
        ("../../compiler/test/errors_tc/literal_sequence_growonly_shrink.goose", False, [
            r"cannot clear scratch", r"while text is still used", r"reference or slice into it"]),
        ("../../compiler/test/errors_tc/literal_sequence_mutated_growonly_shrink.goose", False, [
            r"cannot clear scratch"]),
        ("../../compiler/test/errors_tc/shrink_elem_refs_for_temp.goose", False, [
            r"cannot pop arr", r"while h is still used", r"reference into it was stored there"]),
        ("../../compiler/test/lifetimes/root_projection_source.goose", True, []),
        ("../../compiler/test/errors_tc/root_projection_rebound.goose", False, [
            r"(?:cannot clear|shrinks) state\.owned", r"still used",
            r"root_projection_rebound\.goose:"]),
        ("../../compiler/test/errors_tc/root_projection_incoming_source.goose", False, [
            r"(?:cannot clear|shrinks) state\.owned", r"still used",
            r"root_projection_incoming_source\.goose:"]),
        ("../../compiler/test/errors_tc/root_projection_incoming_holder.goose", False, [
            r"(?:cannot clear|shrinks) state\.owned", r"still used",
            r"root_projection_incoming_holder\.goose:"]),
        ("root_return.goose", False, [r"root struct.*Owner", r"local or global|returned|return a reference"]),
        ("root_field.goose", False, [r"root struct.*Owner|root.*field", r"local|field|contain"]),
        ("../suspension/source_positive.goose", True, []),
        ("../suspension/input_escape.goose", False, [
            r"returning a reference rooted in bytes", r"dies with this function",
            r"input_escape\.goose"]),
        ("../suspension/wrong_resume_owner.goose", False, [
            r"no matching overload for call to .*resume", r"argument 3: cannot pass",
            r"SourceLease", r"OtherInput", r"wrong_resume_owner\.goose"]),
        ("../suspension/const_input_write.goose", False, [
            r"cannot assign through this path", r"const.*read-only",
            r"const_input_write\.goose"]),
    ]
    records = []
    for filename, accepted, expected_diagnostics in cases:
        source = directory / filename
        command = [str(compiler), "check", str(source), "--offline"]
        result = subprocess.run(command, capture_output=True, text=True)
        passed = (result.returncode == 0) == accepted
        for expression in expected_diagnostics:
            passed = passed and re.search(expression, result.stderr, flags=re.IGNORECASE) is not None
        records.append({"fixture": filename, "source_sha256": hashlib.sha256(source.read_bytes()).hexdigest(),
                        "expected_acceptance": accepted, "expected_diagnostics": expected_diagnostics,
                        "command": command, "returncode": result.returncode,
                        "stdout": result.stdout, "stderr": result.stderr, "passed": passed})
    common = directory.parent / "suspension" / "common.goose"
    report = {"compiler_sha256": hashlib.sha256(compiler.read_bytes()).hexdigest(),
              "shared_sources": {"suspension/common.goose": hashlib.sha256(common.read_bytes()).hexdigest()},
              "passed": all(item["passed"] for item in records), "fixtures": records}
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    for item in records:
        if not item["passed"]:
            print(json.dumps(item, indent=2))
    if not report["passed"]:
        raise SystemExit("ownership compiler conformance failed")
    print(f"ownership compiler conformance passed: {len(records)} diagnostic-checked fixtures")


if __name__ == "__main__":
    main()
