#!/usr/bin/env python3
"""Generate actual Plod codecs, execute native HTTP proofs, validate both schemas.

Run with the exporter-enabled native compiler and the pinned Python environment:
  .venv/bin/python integrations/plod/run.py --goose compiler/build/reproducible/goose \
      --out artifacts/plod-generated

Every run exports the model and invokes the real six-argument generation CLI;
no checked-in generated codec, retained executable, or previous passing report
is used as a substitute. Framework routing/framing remain in pinned Plod.
"""
import argparse
import hashlib
import importlib.metadata
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

from jsonschema import Draft202012Validator

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
MODEL = "goose_wire_plod_fixture::Payload"
EXPECTED = {
    "plod_request_deserialize": ("deserialization", 2, 7),
    "plod_response_serialize": ("serialization", 2, 4),
}


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def inputs():
    paths = list((ROOT / "derive").glob("*.goose"))
    paths.extend((ROOT / "goose_wire").glob("*.goose"))
    paths.extend(p for p in HERE.iterdir() if p.suffix in {".goose", ".json", ".py"})
    return {str(p.relative_to(ROOT)): sha256(p) for p in sorted(paths)}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def validate_schemas(text):
    records = [json.loads(line) for line in text.splitlines() if line.strip()]
    names = [record["name"] for record in records]
    require(len(names) == 2 and set(names) == set(EXPECTED), "expected exactly the two routed directional schemas")
    witnesses = 0
    for record in records:
        name = record["name"]
        direction, accepted_count, rejected_count = EXPECTED[name]
        schema = record["schema"]
        Draft202012Validator.check_schema(schema)
        require(schema["$schema"] == "https://json-schema.org/draft/2020-12/schema", f"{name}: wrong dialect")
        require(schema["x-goose_wire-direction"] == direction, f"{name}: wrong directional contract")
        # JSON Schema compares mathematical integers, while native integer
        # codecs additionally constrain number lexemes. Never label this exact.
        require(schema["x-goose_wire-fidelity"] == "over-approximation", f"{name}: integer lexical constraint was advertised as exact")
        require(len(record["valid"]) == accepted_count and len(record["invalid"]) == rejected_count,
                f"{name}: routed witness set changed")
        validator = Draft202012Validator(schema)
        for label, expected in (("valid", True), ("invalid", False)):
            for instance in record[label]:
                actual = validator.is_valid(instance)
                require(actual == expected,
                        f"{name}/{label}: {instance!r}: {[e.message for e in validator.iter_errors(instance)]}")
                witnesses += 1
    require(witnesses == 15, "expected 15 independently validated routed witnesses")
    return {"schemas": len(records), "witnesses": witnesses,
            "validator": "jsonschema.Draft202012Validator",
            "version": importlib.metadata.version("jsonschema"),
            "directions": {record["name"]: record["schema"]["x-goose_wire-direction"] for record in records}}


def bindings(root):
    symbols = {}
    for operation in ("encode", "decode", "descriptor"):
        symbol = root[operation]
        require(isinstance(symbol, str) and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", symbol),
                f"invalid generated {operation} symbol: {symbol!r}")
        symbols[operation] = symbol
    # This module contains only typed forwarding and owned outcome translation.
    # Field dispatch, alias handling, construction, range checks, and writing
    # execute the actual public generated callbacks selected by the manifest.
    return f'''namespace goose_wire_plod_bindings;
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.descriptor;
import goose_wire.schema;
import .models;
import .codecs;

fn payload_descriptor() -> u32 {{ return goose_wire_generated::{symbols["descriptor"]}(); }}
fn describe(graph: goose_wire_descriptor::DescriptorGraph&, options: goose_wire_schema::Options&,
            direction: goose_wire_schema::Direction, ws: goose_wire_workspace::DecodeWorkspace&,
            context: goose_wire_descriptor::MappingContext) -> bool {{
    return goose_wire_generated::describe(graph, options, direction, ws, context);
}}
fn read_payload(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_plod_fixture::Outcome {{
    match goose_wire_generated::{symbols["decode"]}(value, ws) {{
        Value item => {{ return goose_wire_plod_fixture::Outcome.Value {{ item.value }}; }},
        Error failed => {{ return goose_wire_plod_fixture::Outcome.Error {{ failed.error }}; }},
    }}
}}
fn write_payload(value: const goose_wire_plod_fixture::Payload&, model: goose_wire_tape::DocumentOwner&,
                 ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits) -> bool {{
    return goose_wire_generated::{symbols["encode"]}(value, model, ws, limits);
}}
'''


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--goose", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    goose = args.goose.resolve(strict=True)
    out = args.out.resolve()
    require(out != HERE and HERE not in out.parents, "output must be separate from checked-in integration sources")
    out.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="run-", dir=out))
    report_path = out / "manifest.json"
    report = {"schema": "goose.plod-generated/1", "status": "running", "work": str(work),
              "commands": [], "sources": inputs(),
              "compiler": {"path": str(goose), "sha256": sha256(goose)}}

    def save():
        report_path.write_text(json.dumps(report, indent=2) + "\n")

    def run(command):
        entry = {"argv": [str(arg) for arg in command], "cwd": str(ROOT)}
        report["commands"].append(entry)
        save()
        result = subprocess.run(entry["argv"], cwd=ROOT, text=True, capture_output=True)
        entry.update(returncode=result.returncode, stdout=result.stdout, stderr=result.stderr)
        save()
        if result.returncode:
            sys.stderr.write(result.stdout + result.stderr)
            raise subprocess.CalledProcessError(result.returncode, entry["argv"], result.stdout, result.stderr)
        return result.stdout

    try:
        save()
        report["compiler"]["version"] = run([goose, "version"])
        for name in ("models.goose", "descriptors.goose", "goose_wire_plod.goose", "goose_wire.json"):
            shutil.copyfile(HERE / name, work / name)
        export = work / "export.goose"
        export.write_text(f'import goose_wire from {json.dumps(str(ROOT / "goose_wire"))};\nimport .models;\n')
        types = work / "types.json"
        # i8 is a compiler-resolved wire identity used by checked_numeric, not
        # an invented descriptor or an unchecked narrowing cast in the bridge.
        types.write_text(run([goose, "describe-types", export, "--type", MODEL, "--type", "i8"]))
        facade = work / "codecs.goose"
        arguments = [types, work / "goose_wire.json", facade, "models", ROOT / "goose_wire", goose]
        run([goose, ROOT / "derive/main.goose", "--", *arguments])
        run([goose, ROOT / "derive/main.goose", "--", "--check", *arguments])
        generation_text = run([goose, ROOT / "derive/main.goose", "--", "--manifest", facade])
        generation_path = work / "generation-manifest.json"
        generation_path.write_text(generation_text)
        generation = json.loads(generation_text)
        require(generation["schema"] == "goose.goose_wire-generation/1", "unsupported generation manifest")
        selected = [root for root in generation["roots"] if root["type"] == MODEL]
        require(len(selected) == 1, "Payload must have exactly one generated root")
        root = selected[0]
        require(root["serialize"] and root["deserialize"], "Payload must generate both directions")
        require(not root["result_contains_native_borrows"] and not root["decode_requires_borrow_context"],
                "HTTP reader must publish an owned Payload")
        source = Path(run([goose, ROOT / "derive/main.goose", "--", "--source", facade]).strip()).resolve(strict=True)
        report["generation"] = {"manifest": generation, "manifest_path": str(generation_path),
                                "manifest_sha256": sha256(generation_path), "types_sha256": sha256(types),
                                "facade": str(facade), "facade_sha256": sha256(facade),
                                "source": str(source), "source_sha256": sha256(source),
                                "root": root}
        bridge = work / "bindings.goose"
        bridge.write_text(bindings(root))
        program = work / "integration_test.goose"
        text = (HERE / program.name).read_text()
        declaration = 'import goose_wire from "../../goose_wire";'
        require(text.count(declaration) == 1, "integration root runtime package declaration changed")
        program.write_text(text.replace(declaration, f'import goose_wire from {json.dumps(str(ROOT / "goose_wire"))};'))
        run([goose, "build", program])
        executable = program.with_suffix("")
        report["executable"] = {"path": str(executable), "sha256": sha256(executable),
                                "program_sha256": sha256(program), "bindings_sha256": sha256(bridge)}
        schema_text = run([executable])
        schema_path = work / "schemas.jsonl"
        schema_path.write_text(schema_text)
        report["schemas_path"] = str(schema_path)
        report["schemas_sha256"] = sha256(schema_path)
        report["schema_validation"] = validate_schemas(schema_text)
        require(report["sources"] == inputs(), "generation/runtime/integration sources changed during this run")
        report["status"] = "passed"
        save()
        print(f"Generated Plod HTTP proofs and 2 schemas / 15 witnesses passed: {report_path}")
    except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as error:
        report["status"] = "failed"
        report["error"] = str(error)
        save()
        raise


if __name__ == "__main__":
    main()
