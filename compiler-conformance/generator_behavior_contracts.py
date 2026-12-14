#!/usr/bin/env python3
"""Consume real compiler exports in native ownership and remote-codec programs.

Usage: python3 compiler-conformance/generator_behavior_contracts.py COMPILER
       --output artifacts/generator-behavior-contracts.json

Goose declarations are public (compiler/docs/design/namespaces.md:144-153).
The visibility contract is accessibility under that language, not invented
private-field syntax. DOCX section 7 requires an accessible constructor/getter
plan and forbids bypassing visibility; it does not add a privacy feature.
"""
import argparse
import json
from pathlib import Path
import shutil
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "derive"))
from acceptance_contracts import Campaign, require, sha

FIXTURES = Path(__file__).resolve().with_name("generator_behavior")
NS = "generator_behavior::"


def edges(record):
    kind = record["kind"]
    if kind == "struct":
        return [field["type"] for field in record["fields"] if field["type"] is not None]
    if kind == "enum":
        return [field["type"] for variant in record["variants"] for field in variant["fields"]
                if field["type"] is not None]
    key = {"array": "element", "slice": "element", "reference": "pointee", "variant": "enum"}.get(kind)
    return [record[key]] if key else []


def ownership_oracle(graph):
    """Independent repeated whole-graph joins, not the native transpose worklist."""
    types = graph["types"]
    facts = [4 if row["kind"] == "slice" else 2 if row["kind"] == "reference"
             else 8 if row["placement"] == "root" else 1 for row in types]
    for _ in range(4 * len(types) + 1):
        updated = [facts[row["id"]] for row in types]
        for row in types:
            for child in edges(row):
                updated[row["id"]] |= facts[child]
        if updated == facts:
            return facts
        facts = updated
    raise AssertionError("finite four-bit ownership lattice did not converge")


def render(work, template, *, graph=False, prefix=""):
    source = work / template.replace(".in", "")
    packages = f'import goose_wire from {json.dumps(str(ROOT / "goose_wire"))};\n'
    if graph:
        packages += f'import derive from {json.dumps(str(ROOT / "derive"))};\n'
    source.write_text(packages + prefix + (FIXTURES / template).read_text())
    return source


def export(campaign, work):
    entry = work / "export.goose"
    entry.write_text("import .models;\n")
    command = [campaign.compiler, "describe-types", entry, "--offline", "--schema", "goose.describe-types/1"]
    for name in ("Alpha", "Beta", "Clean", "Leaf", "Owner", "Conflict", "Remote", "Wire"):
        command += ["--type", NS + name]
    for name in ("remote_get", "remote_construct", "wrong_get", "wrong_construct"):
        command += ["--callable", NS + name]
    result = campaign.run(command, cwd=work)
    metadata = work / "types.json"
    metadata.write_text(result.stdout)
    graph = json.loads(result.stdout)
    require(graph["schema"] == "goose.describe-types/1", "real exporter schema required")
    require(graph["compiler_commit"] not in ("", "unknown"), "pinned exporter revision required")
    return metadata, graph


def recursive_summary(campaign, work, metadata, graph):
    source = render(work, "graph.goose.in", graph=True)
    executable = work / "graph-native"
    campaign.build(source, executable)
    observed = json.loads(campaign.run([executable, metadata], cwd=work).stdout)
    expected = ownership_oracle(graph)
    require(len(observed) == len(graph["types"]), "native consumer lost exported type identities")
    for row in observed:
        require(row["ownership_bits"] == expected[row["id"]],
                f"recursive ownership differs from independent lattice oracle: {row}")
    campaign.report["observations"]["recursive_ownership"] = observed
    return {"export_sha256": sha(metadata), "native_type_count": len(observed),
            "oracle": "independent repeated whole-graph joins over four-bit lattice",
            "native_assertions": ["Alpha == Beta == 7 in one recursive component",
                                  "Clean == 3 in a distinct recursive component",
                                  "Leaf == 1 and Owner == 9, both acyclic"]}


def remote_policy():
    return {"formats": ["json"], "roots": [NS + "Remote"], "types": {
        NS + "Remote": {"remote": NS + "Wire", "constructor": NS + "remote_construct",
                         "fields": {"visible": {"getter": NS + "remote_get"}}}}}


def remote_consumer(campaign, work, generator, metadata, graph):
    callables = {row["name"]: row for row in graph["callables"]}
    types = {row["id"]: row for row in graph["types"]}
    remote = next(row for row in types.values() if row.get("origin") == NS + "Remote" and not row["const"])
    require([(field["name"], types[field["type"]]["storage"]) for field in remote["fields"]] ==
            [("storage", "u8")], "actual public remote storage must be compiler-exported")
    for name in ("remote_get", "remote_construct"):
        function = callables[NS + name]
        require(len(function["arguments"]) == len(function["results"]) == 1,
                "remote plan must use compiler-resolved public callable signatures")
        require(function["source"] is not None, "callable must retain real declaration location")
    policy = work / "remote.json"
    policy.write_text(json.dumps(remote_policy()))
    facade = work / "codecs.goose"
    campaign.generate(generator, metadata, policy, facade)
    manifest, _ = campaign.committed(generator, facade)
    root = next(row for row in manifest["roots"] if row["type"] == NS + "Remote")
    prefix = ("fn decode_remote(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) {\n"
              f"    return goose_wire_generated::{root['decode']}(value, ws);\n}}\n")
    source = render(work, "remote.goose.in", prefix=prefix)
    executable = work / "remote-native"
    campaign.build(source, executable)
    result = campaign.run([executable], cwd=work)
    require(result.stdout.strip() == "native remote callable and nonmutation assertions passed",
            "native remote consumer must complete all value/counter/nonmutation assertions")
    before = campaign.snapshot(generator, facade)
    rejected = []
    require(NS + "unexported_get" not in callables and NS + "unexported_construct" not in callables,
            "unselected public callables must not appear in compiler export")
    for key, function in (("getter", "missing_get"), ("getter", "wrong_get"), ("getter", "unexported_get"),
                          ("constructor", "missing_construct"), ("constructor", "wrong_construct"),
                          ("constructor", "unexported_construct")):
        invalid = remote_policy()
        rule = invalid["types"][NS + "Remote"]
        if key == "getter":
            rule["fields"]["visible"][key] = NS + function
        else:
            rule[key] = NS + function
        policy.write_text(json.dumps(invalid))
        failure = campaign.generate(generator, metadata, policy, facade, success=False)
        require("missing/inaccessible callable or incompatible compiler argument/result/effect signature" in
                failure.stdout + failure.stderr, "invalid plan must reject by resolved callable accessibility/signature")
        require(campaign.snapshot(generator, facade) == before,
                "rejected remote callable plan changed authoritative generation")
        rejected.append(NS + function)
    campaign.run([executable], cwd=work)
    return {"export_sha256": sha(metadata), "rejected_callables": rejected,
            "native_assertions": ["public storage access compiles across namespace/module boundary",
                "getter emits 73 without mutating source", "constructor decodes 9 exactly once",
                "invalid wire never invokes constructor or changes source"],
            "visibility_applicability": {
                "language": "all declarations public; no inaccessible/private state exists",
                "language_contract": "compiler/docs/design/namespaces.md:144-153",
                "specification": "docs/Goose_Serialization_Design_v2.docx section 7, Sidecar safety and code generation invariants",
                "private_negative": "inapplicable under actual Goose language, not claimed as tested"}}


def shortest_conflict(campaign, work, generator, metadata):
    summary = next(row for row in campaign.report["cases"]
                   if row["id"] == "compiler-export.recursive-ownership-native")
    require(summary["status"] == "passed", "native recursive fixed-point assertions must pass before conflict proof")
    policy = work / "conflict.json"
    policy.write_text(json.dumps({"formats": ["json"], "roots": [NS + "Conflict"],
                                  "types": {NS + "Conflict": {"derive": ["deserialize"]}}}))
    facade = work / "codecs.goose"
    before = campaign.snapshot(generator, facade)
    failure = campaign.generate(generator, metadata, policy, facade, success=False)
    diagnostic = failure.stdout + failure.stderr
    require("Conflict.short_route" in diagnostic,
            "ownership conflict must report shortest field path Conflict.short_route, not merely a type/category")
    require("Conflict.long_route.middle.borrowed" not in diagnostic,
            "earlier declaration's longer route must not win shortest explanatory path")
    require(campaign.snapshot(generator, facade) == before,
            "ownership conflict replaced authoritative source or manifest")
    return {"shortest": "Conflict.short_route", "longer_declared_first": "Conflict.long_route.middle.borrowed",
            "terminal": "same compiler-exported const byte slice identity", "publication_preserved": True,
            "recursive_summary": summary["finding"]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", type=Path)
    parser.add_argument("--output", type=Path, default=Path("artifacts/generator-behavior-contracts.json"))
    args = parser.parse_args()
    campaign = Campaign(args.compiler.resolve(strict=True), args.output.resolve())
    campaign.report["sources"] = {str(path.relative_to(ROOT)): sha(path)
                                  for path in (Path(__file__), *sorted(FIXTURES.iterdir())) if path.is_file()}
    try:
        with tempfile.TemporaryDirectory(prefix="goose-generator-behavior-") as directory:
            work = Path(directory)
            shutil.copyfile(FIXTURES / "models.goose", work / "models.goose")
            metadata, graph = export(campaign, work)
            generator = work / "derive-native"
            campaign.build(ROOT / "derive/main.goose", generator)
            campaign.case("compiler-export.recursive-ownership-native", lambda:
                          recursive_summary(campaign, work, metadata, graph))
            campaign.case("generator.remote-visibility", lambda:
                          remote_consumer(campaign, work, generator, metadata, graph))
            remote = next(row for row in campaign.report["cases"] if row["id"] == "generator.remote-visibility")
            campaign.report["cases"].append({**remote, "id": "derive-policy.remote"})
            if remote["status"] == "passed":
                campaign.case("compiler-export.ownership-fixed-point", lambda:
                              shortest_conflict(campaign, work, generator, metadata))
            else:
                campaign.report["cases"].append({"id": "compiler-export.ownership-fixed-point", "status": "failed",
                    "failure": "remote baseline generation required to observe conflict publication preservation"})
        campaign.report["status"] = "passed" if all(row["status"] == "passed" for row in campaign.report["cases"]) else "failed"
    except (AssertionError, OSError, ValueError) as error:
        campaign.report["status"] = "failed"
        campaign.report["failure"] = str(error)
        raise
    finally:
        campaign.save()
    require(campaign.report["status"] == "passed", "generator behavior contracts failed; inspect report")
    print("generator behavior contracts passed")


if __name__ == "__main__":
    main()
