#!/usr/bin/env python3
"""Verify current native build manifests and execute preserved upstream vectors."""
import argparse
import copy
import json
from pathlib import Path
import shutil
import subprocess
import sys

import provenance

ROOT = provenance.ROOT
REQUIREMENTS = {
    "build.compiler-lock", "build.generator-lock", "build.package-manifest", "build.mapping-manifest",
    "build.ownership-manifest", "build.effects-manifest", "build.capabilities-manifest",
    "build.algorithm-manifest", "build.golden-metadata", "build.source-attribution", "build.upstream-vectors",
}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--goose", type=Path, required=True)
    parser.add_argument("--build-provenance", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True, help="JSON evidence report file")
    args = parser.parse_args()
    goose, output = args.goose.resolve(), args.out.resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    work = output.parent / (output.stem + "-artifacts")
    work.mkdir(parents=True, exist_ok=True)
    report = {"schema": "goose.build-conformance/1", "status": "running", "commands": [], "checks": [],
              "sources": {}, "artifacts": [], "unproven": []}
    provenance.save(output, report)
    check_ids = set()

    def check(identity, condition, expected, observed, refs=()):
        if identity in check_ids:
            raise ValueError("duplicate build conformance check: " + identity)
        check_ids.add(identity)
        report["checks"].append({"id": identity, "passed": bool(condition), "expected": expected,
                                 "observed": observed, "artifact_refs": list(refs)})
        if not condition:
            raise AssertionError(identity + ": " + str(observed))

    def run(identity, argv, *, diagnostic=None, absent=None):
        command = {"id": identity, "argv": [str(value) for value in argv], "cwd": str(ROOT),
                   "expected_outcome": {"returncode": "nonzero" if diagnostic else 0,
                                        "diagnostic": diagnostic, "absent_output": str(absent) if absent else None}}
        report["commands"].append(command)
        result = subprocess.run(command["argv"], cwd=ROOT, text=True, capture_output=True, check=False)
        command.update(returncode=result.returncode, stdout=result.stdout, stderr=result.stderr)
        if diagnostic:
            accepted = result.returncode != 0 and diagnostic in result.stdout + result.stderr and (absent is None or not absent.exists())
            check("negative." + identity, accepted, command["expected_outcome"],
                  {"returncode": result.returncode, "stdout": result.stdout, "stderr": result.stderr,
                   "output_exists": absent.exists() if absent else False})
        elif result.returncode != 0:
            raise RuntimeError(f"native conformance command {identity} failed ({result.returncode}): {result.stderr}")
        return result.stdout

    def rejects(identity, operation, diagnostic):
        try:
            operation()
        except provenance.PrerequisiteError as error:
            check(identity, diagnostic in str(error), diagnostic, str(error))
        else:
            check(identity, False, diagnostic, "invalid input was accepted")

    try:
        report["compiler"] = provenance.file_record(goose)
        report["build_provenance"] = provenance.file_record(args.build_provenance)
        build = json.loads(provenance.required(args.build_provenance).read_text())
        current = provenance.inputs()
        for name, inventory in {**current["libraries"], **current["build_sources"], "compiler": current["compiler"]}.items():
            for item in inventory["files"]:
                report["sources"][name + "/" + item["path"]] = item["sha256"]
        for name in ("requirements.lock.json", "toolchain.lock.json", "README.md", "docs/codecs.md", "fixtures/exact/vectors.json", "fixtures/exact/declarations.json"):
            report["sources"][name] = provenance.sha256(ROOT / name)
        manifests = provenance.validate_build_manifests(build, goose, current)
        package, mapping = manifests["package"], manifests["mapping"]
        lock = json.loads((ROOT / "requirements.lock.json").read_text())
        target_lock = json.loads((ROOT / "toolchain.lock.json").read_text())["target"]
        compile_database = build["compile_commands"]
        check("build.compiler-lock", package["compiler"]["base_commit"] == lock["compiler"]["base_commit"]
              and package["compiler"]["local_source_sha256"] == current["compiler"]["local_source_sha256"]
              and package["compiler"]["target"] == target_lock
              and package["compiler"]["runtime"]["inline_sha256"] == provenance.sha256(ROOT / "compiler/src/runtime_inline.h")
              and package["compiler"]["runtime"]["sha256"] == provenance.inventory(ROOT / "compiler/src/runtime")["sha256"]
              and package["compiler"]["c_compiler"] == current["toolchain"]["cc"]
              and package["compiler"]["actual_compile_commands"] == compile_database
              and any(str(item["file"]).endswith(".c") for item in compile_database)
              and any(str(item["file"]).endswith("main.cpp") for item in compile_database),
              "Exact base+local/runtime/target/C compiler and actual C/C++ compile flags", package["compiler"],
              [build["manifests"]["package"], build["compile_commands_file"]])
        check("build.generator-lock", package["generator"]["source_tree_revision"] == current["libraries"]["derive"]["sha256"]
              and package["generator"]["revision"] == build["generation"]["manifest"]["generator_source_revision"]
              and len(package["generator"]["revision"]) == 64
              and package["metadata_schema"]["digest"] == lock["metadata_schemas"]["resolved_types_digest"]
              and package["metadata_schema"]["exporter_source"]["sha256"] == provenance.sha256(ROOT / "compiler/src/describe_types.h"),
              "Exact actual generator source revision and locked schema digest", {"generator": package["generator"]["revision"],
              "schema": package["metadata_schema"]}, [build["manifests"]["package"]])
        check("build.package-manifest", mapping["package_identity"] == provenance.digest(package)
              and package["generation"]["source_sha256"] == build["generation"]["source_sha256"],
              "Package joins compiler/generator/runtime/target/schema/generated identities", mapping["package_identity"],
              list(build["manifests"].values()))

        probe_text = run("native-build-probe", [goose, ROOT / "tools/build_probe.goose"])
        probe = json.loads(probe_text)
        probe_path = work / "native-probe.json"
        provenance.save(probe_path, probe)
        check("probe.current", probe == build["native_probe"]["observed"],
              "Native capability/lookup observations equal build-time manifest", probe, [provenance.file_record(probe_path)])
        cases = probe["lookup"]
        successful_tables = [case for case in cases if case["algorithm_id"] == 2]
        forced = next(case for case in cases if case["long_names"])
        check("build.algorithm-manifest", len(cases) == 6 and bool(successful_tables)
              and all(case["slot_mapping_checked"] and case["displacement_count"] == case["accepted_names"]
                      and case["table_size"] >= 2 * case["accepted_names"] for case in successful_tables)
              and forced["fallback"] and forced["algorithm_id"] == 1
              and all(case["seed1"] == 14695981039346656037 and case["seed2"] == 7809847782465536322
                      and case["construction_work"] <= 262144 for case in cases)
              and manifests["algorithm"]["probe_cases"] == cases,
              "Native linear/tree/displacement thresholds, dimensions/seeds/work, and forced exact fallback", cases,
              [build["manifests"]["algorithm"], provenance.file_record(probe_path)])

        # Exercise a current generated mapping containing all effect classes,
        # resolved adapter signatures, owned captures and an explicit borrow.
        shutil.copyfile(ROOT / "tools/build_fixture.goose", work / "models.goose")
        entry = work / "export.goose"
        entry.write_text(f'import goose_wire from {json.dumps(str(ROOT / "goose_wire"))};\nimport .models;\n')
        roots = ["build_manifest_fixture::" + name for name in ("Plain", "Flat", "Presence", "Captured", "Borrowed")]
        roots.append("goose_wire_capture::OwnedMembers")
        export_command = [goose, "describe-types", entry, "--offline", "--schema", "goose.describe-types/1"]
        for name in roots:
            export_command += ["--type", name]
        for name in ("encode_value", "decode_value", "omit"):
            export_command += ["--callable", "build_manifest_fixture::" + name]
        exported = work / "types.json"
        exported.write_text(run("fixture-export", export_command))
        fixture_policy = {"formats": ["json"], "roots": [roots[0], roots[3], roots[4]],
                          "lookup": {"linear_max": 1, "tree_max": 9},
                          "effects": {"build_manifest_fixture::encode_value": "contextual",
                                      "build_manifest_fixture::decode_value": "replayable",
                                      "build_manifest_fixture::omit": "transactional"},
                          "adapters": {"build_manifest_fixture::paired": {
                              "serialize": "build_manifest_fixture::encode_value",
                              "deserialize": "build_manifest_fixture::decode_value", "wire_type": "u16", "fidelity": "exact"}},
                          "types": {roots[0]: {"fields": {"value": {"with": "build_manifest_fixture::paired", "skip_serializing_if": "build_manifest_fixture::omit"}}},
                                    roots[3]: {"fields": {"members": {"capture": True}}},
                                    roots[4]: {"fields": {"text": {"wire": "text", "borrow": True}}}}}
        policy = work / "goose_wire.json"
        provenance.save(policy, fixture_policy)
        facade = work / "codecs.goose"
        generate = [goose, ROOT / "derive/main.goose", "--", exported, policy, facade, "models", ROOT / "goose_wire", goose]
        run("fixture-generation", generate)
        run("fixture-generation-check", [goose, ROOT / "derive/main.goose", "--", "--check", *generate[3:]])
        generated = provenance.generated(goose, facade, exported)
        fixture_build = {**build, "generation": generated}
        fixture_manifests = provenance.package_manifests(fixture_build, policy, probe, compile_database)
        for name, value in fixture_manifests.items():
            provenance.save(work / ("fixture-" + name + ".json"), value)
        fixture_mapping = fixture_manifests["mapping"]
        expected_calls = {"build_manifest_fixture::" + name for name in ("encode_value", "decode_value", "omit")}
        check("build.mapping-manifest", fixture_mapping["policy"]["digest"] == generated["manifest"]["policy_digest"]
              and fixture_mapping["exports"]["sha256"] == provenance.sha256(exported)
              and all(member["sha256"] and len(member["digest"]) == 16 for member in fixture_mapping["imports"])
              and fixture_mapping["compiler_import_digest_algorithm"] == "fnv1a64"
              and all(len(member["digest"]) == 64 for member in fixture_mapping["source_dependencies"])
              and fixture_mapping["input_digest"] == generated["manifest"]["input_digest"]
              and len(fixture_mapping["input_digest"]) == 64
              and fixture_mapping["settings"] == {"model_module": "models", "runtime_directory": str(ROOT / "goose_wire"),
                                                  "lookup": fixture_policy["lookup"]}
              and fixture_manifests["algorithm"]["thresholds"]["linear_max_names"] == 1
              and fixture_manifests["algorithm"]["thresholds"]["decision_tree_max_names"] == 9
              and generated["manifest"]["compiler_executable_digest"] == report["compiler"]["sha256"]
              and expected_calls <= {callable_record["name"] for callable_record in fixture_mapping["adapter_signatures"]}
              and all(callable_record["argument_types"] for callable_record in fixture_mapping["adapter_signatures"])
              and {root["type"] for root in fixture_mapping["roots"]} == set(fixture_policy["roots"]),
              "Generated roots/import/export/policy, concrete type signatures, selected formats/directions/profiles/adapters",
              fixture_mapping, [provenance.file_record(work / "fixture-mapping.json")])
        ownership = fixture_manifests["ownership"]
        borrowed = next(root for root in ownership["roots"] if root["type"] == roots[4])
        owned = next(root for root in ownership["roots"] if root["type"] == roots[0])
        check("build.ownership-manifest", borrowed["result_contains_native_borrows"] and borrowed["input_owner_required"]
              and borrowed["retained_owner_required_for_transformation"] and not borrowed["owned_output"]
              and owned["owned_output"] and not owned["input_owner_required"]
              and ownership["buffering"]["binary_output_retention"] == "complete-encoded-root-spool"
              and ownership["buffering"]["atomic_typed_decode_retention"] == "validated-root",
              "Owned/input/retained output and atomic/prefix/spool buffering summaries", ownership,
              [provenance.file_record(work / "fixture-ownership.json")])
        effects = fixture_manifests["effects"]
        check("effects.declarations", set(effects["declarations"].values()) == {"replayable", "contextual", "transactional"}
              and any(field["capture"] for field in effects["fields"])
              and all(name in effects["classifications"] for name in ("replayable", "contextual", "transactional", "synchronous_capture")),
              "Every effect class plus synchronous dynamic capture is recorded", effects)
        emitted_roots = {root["type"]: root for root in generated["manifest"]["roots"]}
        plain, captured, borrow = (emitted_roots[roots[index]] for index in (0, 3, 4))
        consumer = work / "consumer.goose"
        consumer.write_text(f'''import std;
import os;
import goose_wire from {json.dumps(str(ROOT / "goose_wire"))};
import goose_wire.api;
import goose_wire.model;
import goose_wire.workspace;
import goose_wire.descriptor;
import goose_wire.schema;
import goose_wire.error;
import goose_wire.tape;
import goose_wire.json_format;
import goose_wire.direct_json;
import .models;
import .codecs;
fn main() {{
    var graph = goose_wire_descriptor::DescriptorGraph {{}};
    var options = goose_wire_schema::Options {{}};
    var graph_ws = goose_wire_workspace::DecodeWorkspace {{}};
    assert(goose_wire_generated::describe(graph, options, goose_wire_schema::Direction.Deserialization, graph_ws,
        goose_wire_descriptor::MappingContext {{ goose_wire_model::Format.JSON, goose_wire_descriptor::JSON_NORMAL }}));
    var value = build_manifest_fixture::Plain {{ 7 }};
    var backend = goose_wire_direct_json::Encoder {{}};
    var encode_ws = goose_wire_workspace::DecodeWorkspace {{}};
    let encoded = goose_wire_api::to_bytes_with_backend(value, backend, encode_ws,
        goose_wire_model::Limits {{}}, goose_wire_generated::{plain['encode']});
    var parse_ws = goose_wire_workspace::DecodeWorkspace {{}};
    var decode_ws = goose_wire_workspace::DecodeWorkspace {{}};
    match encoded {{
        Error failed => abort(failed.error.detail),
        Value bytes => {{
            assert(bytes.value == "{{\\"value\\":7}}");
            let result = goose_wire_api::decode_exact<goose_wire_generated::{plain['outcome']}>(bytes.value,
                goose_wire_model::Format.JSON, graph, goose_wire_generated::{plain['descriptor']}(), parse_ws, decode_ws,
                goose_wire_api::Options {{}}, goose_wire_generated::{plain['decode']});
            assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(decode_ws));
            match result {{ Value item => assert(item.value.value == 7), Error failed => abort(failed.error.detail), }}
        }},
    }}
    let captured = goose_wire_api::decode_exact<goose_wire_generated::{captured['outcome']}>("{{\\"extra\\":[true]}}",
        goose_wire_model::Format.JSON, graph, goose_wire_generated::{captured['descriptor']}(), parse_ws, decode_ws,
        goose_wire_api::Options {{}}, goose_wire_generated::{captured['decode']});
    assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(decode_ws));
    match captured {{
        Value item => {{
            assert(item.value.members.entries.len == 1);
            for entry in item.value.members.entries {{ assert(entry.key.bytes == "extra"); }}
        }},
        Error failed => abort(failed.error.detail),
    }}
    var document = goose_wire_tape::DocumentOwner {{}};
    assert(goose_wire_json::parse_document("{{\\"text\\":\\"borrow\\"}}", document, parse_ws));
    let denied = goose_wire_generated::{borrow['decode']}(goose_wire_tape::root(document), decode_ws);
    match denied {{ Error failed => assert(failed.error.category == goose_wire_error::Category.UnsupportedCapability), Value => assert(false), }}
    assert(build_manifest_fixture::omit_calls == 1 && build_manifest_fixture::encode_calls == 1 && build_manifest_fixture::decode_calls == 1);
    ::write_stdout("{{\\"callbacks\\":3,\\"captured_members\\":1,\\"borrow_without_owner\\":\\"UnsupportedCapability\\"}}\\n");
}}
''')
        consumer_result = json.loads(run("fixture-native-consumer", [goose, consumer]))
        check("build.effects-manifest", consumer_result == {"callbacks": 3, "captured_members": 1, "borrow_without_owner": "UnsupportedCapability"},
              "Actual generated contextual/replayable/transactional callbacks run once, capture is synchronous, and owner omission rejects",
              consumer_result, [provenance.file_record(consumer), provenance.file_record(work / "fixture-effects.json")])

        # Every combination in the static Postcard omission rule is rejected
        # for its intended capability diagnostic, with no facade publication.
        positional_diagnostic = "Postcard requires a fixed shared positional mapping"
        negatives = [("skip-serialize", roots[0], {"value": {"skip_serializing": True}}, positional_diagnostic),
                     ("skip-deserialize", roots[0], {"value": {"skip_deserializing": True}}, positional_diagnostic),
                     ("skip-both", roots[0], {"value": {"skip": True}}, positional_diagnostic),
                     ("presence", roots[2], {}, positional_diagnostic),
                     ("flatten", roots[1], {"inner": {"flatten": True}}, positional_diagnostic),
                     ("conditional", roots[0], {"value": {"skip_serializing_if": "build_manifest_fixture::omit"}}, positional_diagnostic),
                     ("serialize-hook", roots[0], {"value": {"serialize_with": "build_manifest_fixture::encode_value"}}, positional_diagnostic),
                     ("deserialize-hook", roots[0], {"value": {"deserialize_with": "build_manifest_fixture::decode_value"}}, positional_diagnostic),
                     ("capture", roots[3], {"members": {"capture": True}}, "Postcard cannot decode arbitrary captured values"),
                     ("capture-bag", roots[5], {}, "Postcard cannot decode an arbitrary captured-value bag")]
        root_exports = {}
        for name, root, fields, diagnostic in negatives:
            negative_policy, negative_facade = work / (name + ".json"), work / (name + ".goose")
            if negative_facade.exists():
                raise provenance.PrerequisiteError("conformance output directory is not fresh: " + str(negative_facade))
            if root not in root_exports:
                root_export = work / ("root-" + str(len(root_exports)) + ".json")
                command = [goose, "describe-types", entry, "--offline", "--schema", "goose.describe-types/1", "--type", root]
                for callable_name in ("encode_value", "decode_value", "omit"):
                    command += ["--callable", "build_manifest_fixture::" + callable_name]
                root_export.write_text(run("static-root-export-" + str(len(root_exports)), command))
                root_exports[root] = root_export
            provenance.save(negative_policy, {"formats": ["postcard"], "roots": [root], "types": {root: {"fields": fields}}})
            run(name, [goose, ROOT / "derive/main.goose", "--", root_exports[root], negative_policy,
                       negative_facade, "models", ROOT / "goose_wire", goose], diagnostic=diagnostic, absent=negative_facade)
        control_policy, control_facade = work / "postcard-control.json", work / "postcard-control.goose"
        provenance.save(control_policy, {"formats": ["postcard"], "roots": [roots[0]], "types": {roots[0]: {}}})
        run("postcard-positive-control", [goose, ROOT / "derive/main.goose", "--", root_exports[roots[0]],
            control_policy, control_facade, "models", ROOT / "goose_wire", goose])
        capability_rows = {row["format"]: row for row in probe["capabilities"]}
        formats = {"model", "json", "cbor", "msgpack", "postcard", "toml", "csv", "tsv", "json5", "jsonc",
                   "ndjson", "urlencoded", "ini", "yaml", "xml", "protobuf", "bson", "avro", "bincode", "borsh",
                   "ron", "kdl", "thrift", "flatbuffers", "capnproto", "flexbuffers", "ion", "smile", "ubjson",
                   "arrow-ipc", "parquet", "orc"}
        check("build.capabilities-manifest", set(capability_rows) == formats and len(probe["capabilities"]) == len(formats)
              and all(not capability_rows[name]["self_describing"] for name in
                      ("protobuf", "avro", "bincode", "borsh", "thrift", "flatbuffers", "capnproto"))
              and all(capability_rows[name]["human_readable"] for name in
                      ("toml", "csv", "tsv", "json5", "jsonc", "ndjson", "urlencoded", "ini", "yaml", "xml", "ron", "kdl"))
              and not capability_rows["postcard"]["self_describing"] and capability_rows["msgpack"]["integer_bits"] == 64
              and capability_rows["json"]["raw_spans"] and not capability_rows["json"]["tags"]
              and capability_rows["cbor"]["tags"] and capability_rows["msgpack"]["extensions"]
              and manifests["capabilities"]["native_capabilities"] == probe["capabilities"]
              and manifests["capabilities"]["native_rejections"] == probe["rejections"]
              and probe["rejections"] == {"postcard_read_any": "UnsupportedCapability", "postcard_callback_calls": 0,
                                          "postcard_cursor_unchanged": True, "msgpack_i128": "UnsupportedCapability",
                                          "msgpack_u128": "UnsupportedCapability"},
              "All native backend flags, actual read_any/integer128 diagnostics, static Postcard rejections and positive control",
              {"capabilities": probe["capabilities"], "rejections": probe["rejections"]},
              [build["manifests"]["capabilities"]])

        golden = provenance.golden_metadata()
        check("build.golden-metadata", golden["count"] > 0 and all(vector["generation_command"] and vector["reference_invocation"]
              and vector["resolved_type_declaration"] and vector["reference"]["revision"] and vector["limits"]
              and isinstance(vector["options"], dict) for vector in golden["vectors"]),
              "Every locked golden vector has generation/type/reference revision/options/limits metadata", {"count": golden["count"]},
              [golden["manifest"], golden["declarations"]])

        # Missing, incompatible and stale inputs exercise real validator guards;
        # the original sources and authoritative generated files stay untouched.
        wrong_build = {**build, "compiler_binary": {**build["compiler_binary"], "sha256": "0" * 64}}
        rejects("guard.compiler", lambda: provenance.validate_build_manifests(wrong_build, goose, current), "compiler identity")
        incompatible = json.loads(exported.read_text())
        incompatible["schema_digest"] = "0" * 16
        incompatible_path = work / "incompatible-types.json"
        provenance.save(incompatible_path, incompatible)
        rejects("guard.schema", lambda: provenance.generated(goose, facade, incompatible_path), "incompatible metadata schema")
        stale_policy = work / "stale-policy.json"
        stale_policy.write_bytes(policy.read_bytes() + b"\n")
        rejects("guard.policy", lambda: provenance.package_manifests(fixture_build, stale_policy, probe, compile_database), "policy does not belong")
        wrong_manifest = copy.deepcopy(package)
        wrong_manifest["compiler"]["target"]["pointer_bits"] = 32
        wrong_manifest_path = work / "wrong-package.json"
        provenance.save(wrong_manifest_path, wrong_manifest)
        wrong_records = {**build["manifests"], "package": provenance.file_record(wrong_manifest_path)}
        rejects("guard.manifest", lambda: provenance.validate_build_manifests({**build, "manifests": wrong_records}, goose, current),
                "manifest contents do not match")
        attribution_names = lock["source_attribution_locks"]
        for name in attribution_names:
            altered = json.loads((ROOT / name).read_text())
            altered["components"][0]["upstream"][0]["sha256"] = "0" * 64
            altered_path = work / (Path(name).parent.name + "-bad-attribution.json")
            provenance.save(altered_path, altered)
            rejects("guard.attribution." + Path(name).parent.name, lambda path=altered_path: provenance.source_attribution([path]), "preserved upstream source/vector changed")
        check("build.source-attribution", all(item["components"] and item["preserved_inventory"]["file_count"] > 0
              for item in current["source_attribution"].values()), "Exact source/license/revision/local modification and vector pins are consumed",
              {name: item["sha256"] for name, item in current["source_attribution"].items()})
        upstream_results = []
        for group in ("numeric", "utf8-hash"):
            upstream_report = work / (group + "-conformance.json")
            run("upstream-" + group, [sys.executable, ROOT / "source-attribution" / group / "runner.py",
                                      "--goose", goose, "--out", upstream_report])
            result = json.loads(provenance.required(upstream_report).read_text())
            if result["status"] != "passed":
                raise AssertionError("upstream native conformance did not pass: " + group)
            upstream_results.append({"group": group, "report": provenance.file_record(upstream_report), "observed": result})
        check("build.upstream-vectors", len(upstream_results) == 2, "Both preserved-vector native runners pass with actual command evidence",
              upstream_results, [item["report"] for item in upstream_results])
        if provenance.inputs() != current:
            raise provenance.PrerequisiteError("source/dependency inputs changed during build conformance")
        missing = sorted(REQUIREMENTS - check_ids)
        if missing:
            raise AssertionError("missing build conformance checks: " + ", ".join(missing))
        report["status"] = "passed"
    except (OSError, ValueError, KeyError, TypeError, AssertionError, RuntimeError, subprocess.SubprocessError) as error:
        report["status"] = "failed"
        report["unproven"].append(f"{type(error).__name__}: {error}")
    finally:
        report["artifacts"] = [provenance.file_record(path) for path in sorted(work.rglob("*")) if path.is_file()]
        report["unproven"].extend(sorted(REQUIREMENTS - check_ids))
        provenance.save(output, report)
        print(json.dumps({"status": report["status"], "report": str(output), "checks": len(report["checks"])}))
    return 0 if report["status"] == "passed" and not report["unproven"] else 1


if __name__ == "__main__":
    sys.exit(main())
