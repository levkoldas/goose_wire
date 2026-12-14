#!/usr/bin/env python3
"""Exercise real acceptance joins and finite terminal closure with protocol fixtures.

These closed-ledger fixtures test the acceptance mechanism, not application capability
implementation. Commands really execute; no runner, return status or hash is mocked.
"""
import argparse
import copy
import json
from pathlib import Path
import shutil
import sys

import accept as acceptance
import build as native_build
import provenance

ROOT = acceptance.ROOT
WITNESS = """import hashlib, json, pathlib, subprocess, sys
def main():
    observed = hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest()
    assert observed == sys.argv[3], 'source fingerprint differs'
    if len(sys.argv) == 5:
        assert sys.argv[4] == 'check-only'
        return
    failure = subprocess.run([sys.executable, __file__, __file__, sys.argv[2], '0' * 64, 'check-only'],
                             capture_output=True, text=True, check=False)
    rejected = failure.returncode != 0 and 'source fingerprint differs' in failure.stderr
    assert rejected, 'wrong fingerprint failed without the intended diagnostic'
    pathlib.Path(sys.argv[2]).write_text(json.dumps({
        'sha256': observed, 'wrong_fingerprint_rejected': rejected,
        'failure_returncode': failure.returncode, 'failure_stderr': failure.stderr}) + '\\n')
main()
"""
COVERAGE = {key: "Executable closed-ledger protocol fixture; no application capability is inferred."
            for key in acceptance.COVERAGE_OBLIGATIONS}
CASES = (
    "current-evidence", "missing-review", "missing-command", "old-artifact-without-current-command",
    "stale-source", "stale-contract", "stale-report", "missing-artifact", "failed-command",
    "unmapped-failed-command", "missing-stage", "missing-row", "duplicate-row",
    "preapproved-terminal-review", "preapproved-terminal-result",
    "missing-coverage-bindings", "missing-coverage-obligation", "required-without-proof",
    "invalid-coverage-index", "duplicate-coverage-index", "boolean-coverage-index",
    "unknown-applicability", "nonstring-applicability", "empty-applicability-reason", "unreferenced-bad-proof",
    "explicit-not-applicable", "coverage-index-preserved",
    "merged-coverage-indices", "historical-review-bindings",
    "contradictory-coverage-reviews", "contradictory-proof-reviews",
)
POSITIVE_CASES = {"current-evidence", "explicit-not-applicable", "coverage-index-preserved",
                  "merged-coverage-indices", "historical-review-bindings"}
IDENTITY_CASES = {"fresh-generation-receipt-independence", "changed-raw-samples-invalidate-manual", "missing-measured-input"}


def source_inventory(witness):
    paths = [witness, ROOT / "tools/accept.py", Path(__file__).resolve()]
    rows = [{"path": str(path), "sha256": provenance.sha256(path)} for path in sorted(paths)]
    return {"sha256": provenance.digest(rows), "files": rows}


def fixture(witness):
    original = acceptance.load(ROOT / "acceptance/requirements.json")
    leaf = {"id": "guard.fixture.observation", "required": True,
            "specification": "Acceptance conformance fixture, not the application specification",
            "expected": "The current command asserts its source fingerprint and specifically rejects a wrong fingerprint.",
            "public_entrypoint": str(witness), "module": str(witness),
            "backends": ["fixture"], "profile": "source-fingerprint", "fixtures": [str(witness)]}
    rows = [leaf] + [copy.deepcopy(row) for row in original["requirements"]
                     if row["id"] in acceptance.TERMINAL_REQUIREMENTS]
    for row in rows[1:]:
        row.update(specification="Synthetic terminal-construction fixture, not the application contract",
                   expected="Observe and construct this fixture's closed result table: " + row["id"],
                   public_entrypoint="tools/acceptance_test.py", module="tools/acceptance_test.py",
                   backends=["fixture"], profile="terminal-construction", fixtures=["tools/acceptance_test.py"])
    ledger = {"specification": original["specification"], "requirement_count": len(rows), "requirements": rows}
    proof = [{"kind": "assertion", "command": "witness", "path": str(witness),
              "sha256": provenance.sha256(witness),
              "anchors": [{"text": "assert observed == sys.argv[3]", "occurrences": 1}],
              "execution_reason": "The real Python child hashes its source and asserts the supplied current fingerprint."},
             {"kind": "json", "command": "witness", "artifact": "report", "pointer": "/sha256",
              "equals": provenance.sha256(witness)},
             {"kind": "json", "command": "witness", "artifact": "report",
              "pointer": "/wrong_fingerprint_rejected", "equals": True}]
    mapping = {"schema": "goose.acceptance-evidence/1", "requirements": []}
    for row in rows:
        terminal = row["id"] in acceptance.TERMINAL_REQUIREMENTS
        bindings = {
            "behavior": {"applicability": "required", "reason": "Actual constructor observation." if terminal else
                         "The actual child asserts its source SHA and reports the identical bytes' digest.",
                         "proofs": [0] if terminal else [0, 1]},
            "failure": {"applicability": "not-applicable" if terminal else "required",
                        "reason": "This synthetic row states only a positive constructor invariant; sibling fixtures test rejection, not an application API."
                                  if terminal else "An actual nested wrong-fingerprint process fails with the specific assertion diagnostic.",
                        "proofs": [] if terminal else [2]},
            "interoperability": {"applicability": "not-applicable",
                                 "reason": "Protocol fixtures do not implement or claim any foreign wire representation.", "proofs": []},
            "format_restrictions": {"applicability": "not-applicable",
                                    "reason": "The declared fixture backend is a source-hash protocol, not JSON/CBOR/MessagePack/Postcard.",
                                    "proofs": []}}
        review = {"contract_sha256": acceptance.contract_digest(row),
                  "status": acceptance.TERMINAL_STATUS if terminal else "implemented-and-passed",
                  "unproven": [acceptance.TERMINAL_REASON] if terminal else [],
                  "rationale": "Isolated protocol fixture, with real subprocess and file observations.",
                  "coverage": copy.deepcopy(COVERAGE),
                  "coverage_bindings": bindings,
                  "proof": [{"kind": "terminal", "check": row["id"]}] if terminal else proof}
        mapping["requirements"].append({"id": row["id"], "review": review,
                                         "candidates": [{"path": str(witness), "scope": "fixture only"}]})
    return ledger, mapping


def exercise(identity, root, old_artifact):
    work = root / identity
    work.mkdir()
    witness, output = work / "witness.py", work / "witness.json"
    witness.write_text(WITNESS)
    ledger, mapping = fixture(witness)
    runner = acceptance.Runner(work, 30)
    expected_hash = provenance.sha256(witness)
    if identity == "old-artifact-without-current-command":
        shutil.copyfile(old_artifact, output)
    else:
        expected = "0" * 64 if identity == "failed-command" else expected_hash
        runner.run("witness", [sys.executable, witness, witness, output, expected], artifacts=(("report", output),))
    if identity == "unmapped-failed-command":
        runner.run("unexpected-failure", [sys.executable, witness, witness, work / "failed.json", "0" * 64])
    review = mapping["requirements"][0]["review"]
    merge_error, merge_inputs = None, None
    if identity == "missing-review":
        mapping["requirements"][0]["review"] = None
    elif identity == "missing-command":
        for proof in review["proof"]:
            proof["command"] = "never-executed"
    elif identity == "stale-contract":
        ledger["requirements"][0]["expected"] += " Changed after review."
    elif identity == "preapproved-terminal-review":
        for item in mapping["requirements"][1:]:
            item["review"].update(status="implemented-and-passed", unproven=[])
    elif identity == "missing-coverage-bindings":
        del review["coverage_bindings"]
    elif identity == "missing-coverage-obligation":
        del review["coverage_bindings"]["failure"]
    elif identity == "required-without-proof":
        review["coverage_bindings"]["behavior"]["proofs"] = []
    elif identity == "invalid-coverage-index":
        review["coverage_bindings"]["behavior"]["proofs"] = [len(review["proof"])]
    elif identity == "duplicate-coverage-index":
        review["coverage_bindings"]["behavior"]["proofs"] = [0, 0]
    elif identity == "boolean-coverage-index":
        review["coverage_bindings"]["behavior"]["proofs"] = [True]
    elif identity == "unknown-applicability":
        review["coverage_bindings"]["interoperability"]["applicability"] = "unknown"
    elif identity == "nonstring-applicability":
        review["coverage_bindings"]["interoperability"]["applicability"] = []
    elif identity == "empty-applicability-reason":
        review["coverage_bindings"]["interoperability"]["reason"] = " "
    elif identity == "unreferenced-bad-proof":
        review["proof"].append({"kind": "json", "command": "never-executed", "pointer": "", "equals": True})
    elif identity == "explicit-not-applicable":
        review["coverage_bindings"]["interoperability"]["proofs"] = [2]
        review["coverage_bindings"]["interoperability"]["reason"] += " Linked rejection evidence is not a foreign-codec equivalence claim."
    elif identity == "coverage-index-preserved":
        for item in mapping["requirements"][1:]:
            item["review"]["proof"].append(copy.deepcopy(review["proof"][1]))
            item["review"]["coverage_bindings"]["format_restrictions"]["proofs"] = [1]
    elif identity in {"merged-coverage-indices", "historical-review-bindings"}:
        left = copy.deepcopy(review)
        left["proof"] = [left["proof"][index] for index in (2, 0, 1)]
        left["coverage_bindings"]["behavior"]["proofs"] = [1, 2]
        left["coverage_bindings"]["failure"]["proofs"] = [0]
        if identity == "historical-review-bindings":
            del left["coverage_bindings"]
        merge_inputs = [left, copy.deepcopy(review)]
        review = acceptance.combine_reviews(*merge_inputs, ledger["requirements"][0]["id"])
        mapping["requirements"][0]["review"] = review
    elif identity in {"contradictory-coverage-reviews", "contradictory-proof-reviews"}:
        left, right = copy.deepcopy(review), copy.deepcopy(review)
        if identity == "contradictory-coverage-reviews":
            left["coverage_bindings"]["interoperability"] = {
                "applicability": "required", "reason": "Intentionally contradictory fixture review", "proofs": [2]}
            expected_error = "contradictory complete coverage applicability"
        else:
            right["proof"][2]["equals"] = False
            expected_error = "contradictory complete proof assertions"
        merge_inputs = [left, right]
        try:
            acceptance.combine_reviews(left, right, ledger["requirements"][0]["id"])
        except ValueError as error:
            assert expected_error in str(error), str(error)
            merge_error = str(error)
        else:
            raise AssertionError("contradictory complete reviews were accepted")
    inventory = source_inventory(witness)
    current = {"design": ledger["specification"]["sha256"], "sources": inventory["sha256"],
               "compiler_binary": acceptance.file_record(sys.executable)}
    paths = {name: work / (name + ".json") for name in ("ledger", "mapping", "sources", "build")}
    provenance.save(paths["ledger"], ledger)
    provenance.save(paths["mapping"], mapping)
    provenance.save(paths["sources"], inventory)
    provenance.save(paths["build"], {"scope": "Acceptance protocol fixture, not a native package build",
                                    "compiler_binary": current["compiler_binary"],
                                    "commands": list(runner.commands.values())})
    if identity == "stale-source":
        witness.write_text(WITNESS + "# changed after current execution and inventory\n")
    elif identity == "stale-report":
        output.write_text('{"sha256":"changed after command receipt"}\n')
    elif identity == "missing-artifact":
        output.unlink()
    sources = {row["path"]: row["sha256"] for row in inventory["files"]}
    benchmark = {"status": "not-supplied"}
    results = acceptance.join_requirements(ledger, mapping, runner, current, sources, [], benchmark)
    joined_leaf = results[0]["status"]
    if identity == "missing-row":
        results = results[1:]
    elif identity == "duplicate-row":
        results.append(copy.deepcopy(results[0]))
    elif identity == "preapproved-terminal-result":
        for row in results[1:]:
            row.update(status="implemented-and-passed", unproven=[])
    input_id = provenance.digest(current)
    if identity in POSITIVE_CASES:
        manual = {"schema": "goose.acceptance-manual/1", "input_id": input_id,
                  "reviewer": "acceptance-conformance-fixture",
                  "requirements": [{"id": item["id"], **item["review"]} for item in mapping["requirements"]]}
        validator = acceptance.Draft202012Validator(acceptance.load(ROOT / "acceptance/manual.schema.json"))
        schema_errors = list(validator.iter_errors(manual))
        assert not schema_errors, "; ".join(error.message for error in schema_errors)
    after = {**current, "sources": source_inventory(witness)["sha256"]}
    report = {"schema": "goose.acceptance/1", "scope": "Acceptance protocol fixture only",
              "inputs": current, "input_id": input_id, "requirements": results, "commands": [],
              "failures": [] if merge_error is None else ["Rejected contradictory review inputs: " + merge_error],
              "benchmark": benchmark, "run_directory": str(work),
              "invocation": {"argv": [str(Path(__file__).resolve()), *sys.argv[1:]], "cwd": str(Path.cwd())},
              "input_comparison": {"before": input_id, "after": provenance.digest(after)},
              "requirements_ledger": acceptance.file_record(paths["ledger"]),
              "evidence_mapping": acceptance.file_record(paths["mapping"]),
              "source_inventory": acceptance.file_record(paths["sources"]),
              "build_provenance": acceptance.file_record(paths["build"])}
    expected_commands = {"witness"}
    if identity == "missing-stage":
        expected_commands.add("required-but-never-executed")
    unresolved = acceptance.finalize_report(report, ledger, runner, sources, expected_commands,
                                            entrypoint=Path(__file__).resolve())
    provenance.save(work / "report.json", report)
    provenance.save(work / "unresolved.json", {"requirements": unresolved})
    if identity in POSITIVE_CASES:
        assert joined_leaf == "implemented-and-passed"
        assert report["complete_seal"] is True and report["status"] == "complete"
        assert len(report["requirements"]) == ledger["requirement_count"] == 1 + len(acceptance.TERMINAL_REQUIREMENTS)
        assert all(row["status"] in acceptance.FINAL_STATUSES and not row["unproven"] for row in report["requirements"])
        assert all(item["passed"] for item in acceptance.load(report["terminal_observations"]["path"])["checks"])
        observed = acceptance.load(report["terminal_observations"]["path"])["postcondition"]
        assert observed["all_rows_final"] is True and observed["terminal_rows_final"] == len(acceptance.TERMINAL_REQUIREMENTS)
        assert len(observed["result_projection"]) == ledger["requirement_count"]
        assert observed["result_projection_sha256"] == provenance.digest(observed["result_projection"])
        assert all(row["status"] in acceptance.FINAL_STATUSES for row in observed["result_projection"])
        assert "seal_sha256" in report and not unresolved
        basis = acceptance.load(report["terminal_basis"]["path"])
        assert all(row["status"] == acceptance.TERMINAL_STATUS for row in basis["requirements"][1:])
        assert "seal_sha256" not in basis
        coverage = acceptance.load(report["terminal_observations"]["path"])["coverage"]
        assert len(coverage) == ledger["requirement_count"]
        assert all(set(row["obligations"]) == set(acceptance.COVERAGE_OBLIGATIONS) for row in coverage)
        merged = identity in {"merged-coverage-indices", "historical-review-bindings"}
        assert coverage[0]["obligations"]["behavior"]["proofs"] == ([1, 2] if merged else [0, 1])
        assert coverage[0]["obligations"]["failure"]["observations"][0]["index"] == (0 if merged else 2)
        assert coverage[0]["obligations"]["interoperability"]["applicability"] == "not-applicable"
        if identity == "explicit-not-applicable":
            assert coverage[0]["obligations"]["interoperability"]["observations"][0]["index"] == 2
        else:
            assert not coverage[0]["obligations"]["interoperability"]["observations"]
        if identity == "coverage-index-preserved":
            for row in report["requirements"][1:]:
                assert row["evidence"][0]["kind"] == "terminal" and row["evidence"][1]["kind"] == "json"
            assert all(row["obligations"]["format_restrictions"]["observations"][0]["index"] == 1 for row in coverage[1:])
    else:
        assert report["complete_seal"] is False and report["status"] == "unresolved", identity
        assert "seal_sha256" not in report, identity
        assert unresolved or report["failed_commands"] or report["failures"], identity
        if identity in {"missing-review", "missing-command", "old-artifact-without-current-command",
                        "stale-source", "stale-contract", "stale-report", "missing-artifact",
                        "missing-coverage-bindings", "missing-coverage-obligation", "required-without-proof",
                        "invalid-coverage-index", "duplicate-coverage-index", "boolean-coverage-index",
                        "unknown-applicability", "nonstring-applicability", "empty-applicability-reason", "unreferenced-bad-proof"}:
            assert joined_leaf == "unresolved", identity
        if identity == "failed-command":
            assert joined_leaf == "failed" and "witness" in report["failed_commands"]
        if identity == "unmapped-failed-command":
            assert joined_leaf == "implemented-and-passed" and "unexpected-failure" in report["failed_commands"]
        if identity == "missing-stage":
            checks = acceptance.load(report["terminal_observations"]["path"])["checks"]
            assert "required-but-never-executed" in checks[2]["missing_commands"]
        if identity in {"preapproved-terminal-review", "preapproved-terminal-result"}:
            assert all(row["status"] not in acceptance.FINAL_STATUSES for row in report["requirements"][1:])
    return {"id": identity, "passed": True, "fixture_complete_seal": report["complete_seal"],
            "joined_leaf_status": joined_leaf, "unresolved_ids": [row["id"] for row in unresolved],
            "merge_rejection": merge_error, "merge_inputs": merge_inputs,
            "commands": list(runner.commands.values()), "report": acceptance.file_record(work / "report.json")}, output


def identity_guards(root, compiler):
    work = root / "semantic-identity"
    work.mkdir()
    measurements = [work / "measured-a", work / "measured-b"]
    for directory in measurements:
        directory.mkdir()
        for name in acceptance.BENCHMARK_FILENAMES:
            (directory / name).write_text(json.dumps({
                "scope": "Opaque hash-input fixture, not benchmark measurements or threshold approval",
                "file": name, "compiler_sha256": provenance.sha256(compiler)}, sort_keys=True) + "\n")
    states, receipts, commands = [], [], []
    build = work / "generation-context"
    for index, directory in enumerate(measurements):
        receipt = work / ("receipt-" + str(index))
        receipt.mkdir()
        runner = acceptance.Runner(receipt, 600)

        def execute(argv, *, stdout=None):
            name = "generate:" + str(len(runner.commands) + 1)
            record = runner.run(name, argv)
            if record["status"] != "passed":
                raise RuntimeError("actual generation guard failed; inspect " + str(receipt / "commands.json"))
            if stdout is not None:
                with runner.stdout(name).open("rb") as stream:
                    shutil.copyfileobj(stream, stdout)

        inputs = provenance.inputs()
        generation = native_build.generate_example(compiler, build, inputs["compiler"]["head"], execute)
        sources = acceptance.source_snapshot(root)
        files = acceptance.benchmark_input_files(directory)
        current = acceptance.binding(inputs, sources, compiler, runner.environment, generation, files)
        states.append({"input_id": provenance.digest(current), "inputs": current, "generation": generation,
                       "sources": sources, "locked_inputs": inputs, "measured_files": files})
        path = receipt / "observations.json"
        provenance.save(path, {"scope": "Actual export/generation observation; no compiler build is claimed",
                               "receipt_directory": str(receipt), "generation": generation,
                               "commands": list(runner.commands.values())})
        receipts.append(acceptance.file_record(path))
        commands.extend(runner.commands.values())
    first, second = states
    assert first["generation"]["facade"] == second["generation"]["facade"]
    assert Path(first["generation"]["facade"]).parent == native_build.generation_directory(build)
    assert first["inputs"]["generation"] == second["inputs"]["generation"]
    assert first["generation"]["manifest"] == second["generation"]["manifest"]
    assert acceptance.benchmark_identity(first["measured_files"]) == acceptance.benchmark_identity(second["measured_files"])
    assert first["input_id"] == second["input_id"]
    assert receipts[0]["path"] != receipts[1]["path"] and receipts[0]["sha256"] != receipts[1]["sha256"]
    identity_case = {"id": "fresh-generation-receipt-independence", "passed": True,
                     "input_ids": [first["input_id"], second["input_id"]], "receipts": receipts,
                     "actual_generated_byte_hashes": first["inputs"]["generation"], "commands": commands}

    samples = measurements[1] / "samples.jsonl"
    with samples.open("a") as stream:
        stream.write(json.dumps({"changed_raw_input": provenance.sha256(compiler)}) + "\n")
    changed_files = acceptance.benchmark_input_files(measurements[1])
    assert changed_files["samples.jsonl"]["sha256"] != second["measured_files"]["samples.jsonl"]["sha256"]
    assert all(changed_files[name]["sha256"] == second["measured_files"][name]["sha256"]
               for name in acceptance.BENCHMARK_FILENAMES if name != "samples.jsonl")
    changed = acceptance.binding(second["locked_inputs"], second["sources"], compiler, runner.environment,
                                 second["generation"], changed_files)
    assert provenance.digest(changed) != first["input_id"]
    witness = work / "manual-witness.py"
    witness.write_text(WITNESS)
    output = work / "manual-witness.json"
    ledger, mapping = fixture(witness)
    manual_runner = acceptance.Runner(work / "manual-commands", 30)
    record = manual_runner.run("witness", [sys.executable, witness, witness, output, provenance.sha256(witness)],
                               artifacts=(("report", output),))
    assert record["status"] == "passed"
    manual = work / "review-before-raw-change.json"
    provenance.save(manual, {"schema": "goose.acceptance-manual/1", "input_id": first["input_id"],
        "reviewer": "raw-input identity conformance fixture",
        "requirements": [{"id": mapping["requirements"][0]["id"], **mapping["requirements"][0]["review"]}]})
    try:
        acceptance.join_requirements(ledger, mapping, manual_runner, changed,
                                     {str(witness): provenance.sha256(witness)}, [manual], {"status": "not-supplied"})
    except ValueError as error:
        assert "manual evidence is not bound to current acceptance inputs" in str(error), str(error)
        rejection = str(error)
    else:
        raise AssertionError("changed raw samples accepted an earlier manual-review input identity")
    mutation_case = {"id": "changed-raw-samples-invalidate-manual", "passed": True,
                     "before_input_id": first["input_id"], "after_input_id": provenance.digest(changed),
                     "manual_rejection": rejection, "before_files": second["measured_files"],
                     "after_files": changed_files, "manual": acceptance.file_record(manual),
                     "commands": list(manual_runner.commands.values())}
    missing = work / "missing-measured-input"
    shutil.copytree(measurements[0], missing)
    (missing / "thresholds.json").unlink()
    try:
        acceptance.benchmark_input_files(missing)
    except provenance.PrerequisiteError as error:
        assert "thresholds.json" in str(error), str(error)
        omission = str(error)
    else:
        raise AssertionError("a provided measured-input directory silently omitted a required file")
    missing_case = {"id": "missing-measured-input", "passed": True, "observed_rejection": omission}
    return [identity_case, mutation_case, missing_case]


def main():
    if not __debug__:
        raise RuntimeError("acceptance guard assertions require Python without optimization")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    compiler = args.compiler.resolve(strict=True)
    output = args.output.resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    work = output.parent / (output.stem + "-artifacts")
    work.mkdir()
    report = {"schema": "goose.acceptance-guards/1", "status": "running", "cases": [],
              "scope": "Closed-ledger protocol fixtures; not application acceptance",
              "sources": {str(path.relative_to(ROOT)): provenance.sha256(path)
                          for path in (Path(__file__).resolve(), ROOT / "tools/accept.py", ROOT / "tools/build.py")}}
    old_artifact = None
    try:
        for identity in CASES:
            observation, artifact = exercise(identity, work, old_artifact)
            report["cases"].append(observation)
            if old_artifact is None:
                old_artifact = artifact
            provenance.save(output, report)
        report["cases"].extend(identity_guards(work, compiler))
        expected = set(CASES) | IDENTITY_CASES
        assert len(report["cases"]) == len(expected) and {case["id"] for case in report["cases"]} == expected
        assert all(case["passed"] for case in report["cases"])
        report["status"] = "passed"
    finally:
        if report["status"] == "running":
            report["status"] = "failed"
        provenance.save(output, report)
    print(f"{len(report['cases'])} real join/terminal/identity guard fixtures passed; {output}")


if __name__ == "__main__":
    main()
