#!/usr/bin/env python3
"""Exercise compiler exports and native generation/publication contracts.

Every generated declaration is exported by the supplied compiler. Assertions use
public manifests, actual compiled application values, compiler diagnostics and
filesystem publication results, never emitted-source substring membership.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "derive/acceptance_contract_fixtures"
NS = "acceptance_contract_fixture::"
WIDTHS = (64, 65, 129)
SCHEMA_CONTRACT = "goose.describe-types/1:resolved-graph:declaration-field-defaults:typed-native-helpers:fnv1a64"
SEED1 = 14695981039346656037
SEED2 = 7809847782465536322


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def fnv(data, seed=SEED1):
    for byte in data:
        seed = ((seed ^ byte) * 1099511628211) & ((1 << 64) - 1)
    return seed


def literal(value):
    return json.dumps(value, ensure_ascii=False)


def require(condition, message):
    if not condition:
        raise AssertionError(message)


class Campaign:
    def __init__(self, compiler, output):
        self.compiler = compiler
        self.output = output
        self.report = {"schema": "goose.generator-contracts/1", "status": "running",
                       "compiler": {"path": str(compiler), "sha256": sha(compiler)},
                       "commands": [], "cases": [], "observations": {}}
        self.output.parent.mkdir(parents=True, exist_ok=True)

    def save(self):
        self.output.write_text(json.dumps(self.report, indent=2, ensure_ascii=False) + "\n")

    def run(self, argv, *, cwd, success=True):
        command = [str(value) for value in argv]
        result = subprocess.run(command, cwd=cwd, text=True, capture_output=True, timeout=300)
        self.report["commands"].append({"argv": command, "cwd": str(cwd),
            "returncode": result.returncode, "stdout": result.stdout, "stderr": result.stderr,
            "expected_success": success})
        require((result.returncode == 0) == success,
                f"unexpected command exit {result.returncode}: {command}\n{result.stdout}{result.stderr}")
        return result

    def case(self, identity, operation):
        try:
            finding = operation()
        except AssertionError as error:
            self.report["cases"].append({"id": identity, "status": "failed", "failure": str(error)})
        else:
            self.report["cases"].append({"id": identity, "status": "passed", "finding": finding})
        self.save()

    def build(self, source, executable):
        self.run([self.compiler, "build", source, "--offline", "--debug", "--stdlib",
                  ROOT / "compiler/stdlib", "-o", executable], cwd=source.parent)

    def export(self, work, roots, *, filename="types.json"):
        export = work / "export.goose"
        export.write_text(f'import goose_wire from "{ROOT / "goose_wire"}";\nimport .models;\n')
        command = [self.compiler, "describe-types", export]
        for root in roots:
            command += ["--type", root]
        for function in ("good_hook", "bad_hook"):
            command += ["--callable", NS + function]
        result = self.run(command, cwd=work)
        path = work / filename
        path.write_text(result.stdout)
        return path, json.loads(result.stdout)

    def generate(self, generator, metadata, policy, facade, *, check=False, success=True, compiler=None, cwd=None):
        return self.run([generator, *(["--check"] if check else []), metadata, policy,
                         facade, "models", ROOT / "goose_wire", compiler or self.compiler],
                        cwd=cwd or facade.parent, success=success)

    def committed(self, generator, facade):
        manifest = json.loads(self.run([generator, "--manifest", facade], cwd=facade.parent).stdout)
        source = Path(self.run([generator, "--source", facade], cwd=facade.parent).stdout.strip())
        require(source.is_file(), "committed source must be an existing regular file")
        require(manifest["digest_algorithm"] == "sha256" and manifest["generated_source_digest"] == sha(source),
                "authoritative manifest must identify actual complete generated source")
        return manifest, source

    def snapshot(self, generator, facade):
        manifest, source = self.committed(generator, facade)
        return facade.read_bytes(), source.read_bytes(), manifest, (source.parent / "manifest.json").read_bytes()


def collision_names():
    # Independent oracle for derive/lookup.goose's FNV-1a hash and build:
    # primary bucket is hash(SEED1) % 65; secondary is hash(SEED2 ^ d) & 255.
    # Modulo 256, odd multiplication commutes with XOR 128. Replacing C2 A2
    # (UTF-8 cent) by 42 22 (ASCII B+quote) toggles bit 7 twice, so each
    # two-byte pair preserves the low eight hash bits for EVERY incoming seed.
    # Seven independent pairs give 128 distinct legal UTF-8 spellings of equal
    # byte length. Among the first 66, two must share one of 65 primary buckets;
    # no assumption about full-hash differences or random prefixes is needed.
    buckets = {}
    for number in range(66):
        name = "collision-" + "".join('B"' if number & (1 << bit) else "¢"
                                     for bit in range(7))
        encoded = name.encode()
        bucket = fnv(encoded) % 65
        if bucket in buckets:
            known = buckets[bucket]
            known_bytes = known.encode()
            require(known != name and len(known_bytes) == len(encoded),
                    "independent collision names must be distinct and equal byte length")
            require(all((fnv(known_bytes, SEED2 ^ d) & 255) ==
                        (fnv(encoded, SEED2 ^ d) & 255) for d in range(1024)),
                    "independent collision construction must cover every displacement")
            return known, name
        buckets[bucket] = name
    raise AssertionError("pigeonhole collision construction exhausted 65 primary buckets")


def prepare(work):
    for source in FIXTURES.glob("*.goose"):
        shutil.copyfile(source, work / source.name)
    models = (work / "models.goose").read_text()
    for name, width in [(f"Wide{n}", n) for n in WIDTHS] + [("Collision65", 65), ("Fallback65", 65)]:
        models += "\nstruct " + name + " {\n" + "".join(f"    field_{i}: u16,\n" for i in range(width)) + "}\n"
    models += "\nstruct Outer { left: Wide65, right: Wide129 }\n"
    (work / "models.goose").write_text(models)
    known, unknown = collision_names()
    policy = {"formats": ["json"], "types": {
        NS + "Root": {"deny_unknown_fields": True, "fields": {
            "first": {"alias": ["legacy"]}, "hooked": {"serialize_with": NS + "good_hook"}}},
        NS + "Collision65": {"deny_unknown_fields": True, "fields": {"field_0": {"rename": known}}},
        NS + "Fallback65": {"deny_unknown_fields": True, "fields": {
            f"field_{i}": {"rename": "x" * 4029 + f"{i:04d}"} for i in range(65)}}}}
    for width in WIDTHS:
        policy["types"][NS + f"Wide{width}"] = {"deny_unknown_fields": True,
            "fields": {f"field_{width - 1}": {"alias": ["legacy_last"]}}}
    path = work / "policy.json"
    path.write_text(json.dumps(policy, ensure_ascii=False))
    roots = [NS + name for name in ("Root", "Unused", "Box<u8>", "Box<u16>",
             "Wide64", "Wide65", "Wide129", "Collision65", "Fallback65", "Outer")]
    roots += ["identity_left_name::Record", "identity_left::name_Record"]
    return path, policy, roots, known, unknown


def consumer(campaign, work, manifest, policy, known, unknown):
    roots = {row["type"]: row for row in manifest["roots"]}
    code = f'import goose_wire from "{ROOT / "goose_wire"}";\n' + """import std;
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.json_format;
import .models;
import .codecs;
fn parse(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(goose_wire_workspace::reset(ws)); assert(goose_wire_json::parse_document(input, doc, ws));
}
"""
    functions = []
    for label, width in [(f"Wide{n}", n) for n in WIDTHS] + [("Collision65", 65), ("Fallback65", 65)]:
        row = roots[NS + label]
        names = [policy["types"].get(NS + label, {}).get("fields", {}).get(f"field_{i}", {}).get("rename", f"field_{i}")
                 for i in range(width)]
        pairs = list(zip(names, range(width)))
        wire = json.dumps(dict(pairs), ensure_ascii=False, separators=(",", ":"))
        missing = json.dumps(dict(pairs[:-1]), ensure_ascii=False, separators=(",", ":"))
        missing_first_and_last = json.dumps(dict(reversed(pairs[1:-1])), ensure_ascii=False, separators=(",", ":"))
        if label.startswith("Wide"):
            invalid = wire[:-1] + ',"legacy_last":99}'
            category = "DuplicateField"
        else:
            wrong = unknown if label == "Collision65" else names[0][:-1] + "z"
            invalid = json.dumps(dict([(wrong, 0), *pairs[1:]]), ensure_ascii=False, separators=(",", ":"))
            category = "UnknownField"
        functions.append(label)
        code += f"fn check_{label}() -> u64 {{\n    var doc = goose_wire_tape::DocumentOwner {{}}; var parsews = goose_wire_workspace::DecodeWorkspace {{}}; var ws = goose_wire_workspace::DecodeWorkspace {{}};\n"
        code += f"    parse({literal(wire)}, doc, parsews);\n    let result = goose_wire_generated::{row['decode']}(goose_wire_tape::root(doc), ws);\n    match result {{ Value item => {{\n"
        code += "".join(f"        assert(item.value.field_{i} == {i});\n" for i in range(width))
        code += "    }, Error item => abort(item.error.detail) }\n    let peak = ws.accounting.peak_scratch_bytes;\n    assert(peak > 0 && ws.accounting.scratch_bytes == 0 && ws.slots.len == 0);\n"
        mask_bytes = 0 if width <= 64 else ((width + 31) // 32) * 4
        code += f"    assert(ws.accounting.peak_components.duplicate_indexes == {mask_bytes});\n"
        code += f"    parse({literal(missing)}, doc, parsews); assert(goose_wire_workspace::reset(ws));\n    let missing = goose_wire_generated::{row['decode']}(goose_wire_tape::root(doc), ws);\n    match missing {{ Error item => assert(item.error.category == goose_wire_error::Category.MissingField), _ => abort(\"wide last required field was omitted\") }}\n"
        code += f"    parse({literal(missing_first_and_last)}, doc, parsews); assert(goose_wire_workspace::reset(ws));\n    let ordered = goose_wire_generated::{row['decode']}(goose_wire_tape::root(doc), ws);\n    match ordered {{ Error item => assert(item.error.category == goose_wire_error::Category.MissingField && item.error.path.len == 1 && item.error.path[0].kind == goose_wire_error::SegmentKind.Field && item.error.path[0].id == 0 && item.error.path[0].excerpt == \"field_0\"), _ => abort(\"required declaration order followed wire/hash/mask order\") }}\n"
        code += f"    parse({literal(invalid)}, doc, parsews); assert(goose_wire_workspace::reset(ws));\n    let invalid = goose_wire_generated::{row['decode']}(goose_wire_tape::root(doc), ws);\n    match invalid {{ Error item => assert(item.error.category == goose_wire_error::Category.{category}), _ => abort(\"matcher confused full decoded name/presence\") }}\n"
        code += f"    parse({literal(wire)}, doc, parsews); assert(goose_wire_workspace::reset(ws)); ws.limits.scratch_bytes = peak - 1;\n    let denied = goose_wire_generated::{row['decode']}(goose_wire_tape::root(doc), ws);\n    match denied {{ Error item => assert(item.error.category == goose_wire_error::Category.LimitExceeded), _ => abort(\"wide scratch admission bypassed\") }}\n    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);\n    return peak;\n}}\n"
    nested = {"right": {f"field_{i}": i for i in range(129)}, "left": {f"field_{i}": i for i in range(65)}}
    incomplete = json.loads(json.dumps(nested)); del incomplete["right"]["field_128"]
    duplicated = json.loads(json.dumps(nested)); duplicated["left"]["legacy_last"] = 99
    decode = roots[NS + "Outer"]["decode"]
    functions.append("Outer")
    code += "fn check_Outer() -> u64 {\n    var doc=goose_wire_tape::DocumentOwner {}; var parsews=goose_wire_workspace::DecodeWorkspace {}; var ws=goose_wire_workspace::DecodeWorkspace {};\n"
    code += f"    parse({literal(json.dumps(nested, separators=(',', ':')))},doc,parsews);\n    let accepted=goose_wire_generated::{decode}(goose_wire_tape::root(doc),ws);\n"
    code += "    match accepted { Value item => assert(item.value.left.field_0==0 && item.value.left.field_64==64 && item.value.right.field_0==0 && item.value.right.field_128==128), Error item => abort(item.error.detail) }\n"
    code += "    let peak=ws.accounting.peak_scratch_bytes;\n    assert(ws.accounting.peak_components.duplicate_indexes==20 && ws.accounting.scratch_bytes==0);\n"
    for bad, category in ((incomplete, "MissingField"), (duplicated, "DuplicateField")):
        code += f"    parse({literal(json.dumps(bad, separators=(',', ':')))},doc,parsews); assert(goose_wire_workspace::reset(ws));\n    let rejected=goose_wire_generated::{decode}(goose_wire_tape::root(doc),ws);\n    match rejected {{ Error item => assert(item.error.category==goose_wire_error::Category.{category}), _ => abort(\"nested prepared-frame presence was contaminated\") }}\n    assert(ws.accounting.scratch_bytes==0 && ws.accounting.result_bytes==0);\n"
    code += f"    parse({literal(json.dumps(nested, separators=(',', ':')))},doc,parsews); assert(goose_wire_workspace::reset(ws));\n    let recovered=goose_wire_generated::{decode}(goose_wire_tape::root(doc),ws);\n    match recovered {{ Value item => assert(item.value.left.field_64==64 && item.value.right.field_128==128), Error item => abort(item.error.detail) }}\n    return peak;\n}}\n"
    # These identities collide under the common but noninjective :: -> _ scheme.
    for index, spelling in enumerate(("identity_left_name::Record", "identity_left::name_Record", NS + "Box<u8>", NS + "Box<u16>")):
        decode = roots[spelling]["decode"]
        code += f"fn identity_{index}() {{ var doc=goose_wire_tape::DocumentOwner {{}}; var parsews=goose_wire_workspace::DecodeWorkspace {{}}; var ws=goose_wire_workspace::DecodeWorkspace {{}}; parse(\"{{\\\"value\\\":{index + 1}}}\",doc,parsews); let result=goose_wire_generated::{decode}(goose_wire_tape::root(doc),ws); match result {{ Value item => assert(item.value.value == {index + 1}), Error item => abort(item.error.detail) }} }}\n"
    code += "fn main() {\n"
    for label in functions:
        code += f'    print("{{\\"type\\":\\"{label}\\",\\"peak_scratch_bytes\\":", check_{label}(), "}}");\n'
    code += "    identity_0(); identity_1(); identity_2(); identity_3();\n}\n"
    source, executable = work / "consumer.goose", work / "consumer"
    source.write_text(code)
    campaign.build(source, executable)
    result = campaign.run([executable], cwd=work)
    rows = [json.loads(line) for line in result.stdout.splitlines()]
    require({r["type"] for r in rows} == set(functions), "every actual native matcher consumer must execute")
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    compiler = args.compiler.resolve(strict=True)
    campaign = Campaign(compiler, args.output.resolve())
    try:
        with tempfile.TemporaryDirectory(prefix="goose-generator-contracts-") as temporary:
            work = Path(temporary)
            policy_path, policy, selected, known, unknown = prepare(work)
            generator = work / "generator"
            campaign.build(ROOT / "derive/main.goose", generator)
            metadata_path, metadata = campaign.export(work, selected)
            facade = work / "codecs.goose"
            campaign.generate(generator, metadata_path, policy_path, facade)
            manifest, source = campaign.committed(generator, facade)
            types = {row["type"]: row for row in manifest["types"]}
            roots = {row["type"]: row for row in manifest["roots"]}
            original = campaign.snapshot(generator, facade)
            campaign.report["inputs"] = {"metadata_sha256": sha(metadata_path), "policy_sha256": sha(policy_path),
                "native_generator_sha256": sha(generator), "facade_sha256": sha(facade), "source_sha256": sha(source)}

            def header():
                lock = json.loads((ROOT / "requirements.lock.json").read_text())
                require(metadata["compiler_commit"] == lock["compiler"]["base_commit"], "exported exact compiler revision must match locked source base")
                require(metadata["schema"] == "goose.describe-types/1" and metadata["schema_revision"] == 1, "one resolved metadata schema")
                require(metadata["schema_digest"] == f"{fnv(SCHEMA_CONTRACT.encode()):016x}", "schema digest must cover actual resolved contract")
                target = metadata["target"]
                require(target["pointer_bits"] == struct.calcsize("P") * 8 and target["byte_order"] == os.sys.byteorder, "actual host target width/endianness")
                require(target["model"] == "native-c-packed", "native target layout contract")
                require(target["os"] == {"Linux": "linux", "Darwin": "macos", "Windows": "windows"}[platform.system()], "actual OS target")
                require(target["architecture"] == {"x86_64": "x86_64", "aarch64": "aarch64", "arm64": "aarch64", "i386": "x86", "i686": "x86"}[platform.machine()], "actual architecture target")
                exported = {metadata["types"][i]["spelling"] for i in metadata["roots"]}
                require(exported == set(selected), "every selected concrete root and no merged generic identities")
                require(manifest["export_digest"] == sha(metadata_path) and manifest["policy_digest"] == sha(policy_path), "mapping joins exact actual input bytes")
                require(all(t["construction_plan"]["type"] == t["id"] for t in manifest["types"]), "construction plans join concrete compiler identities")
                require(all(t["type"] == metadata["types"][t["id"]]["spelling"] and
                            t["construction_plan"]["ownership"] == t["ownership_bits"] for t in manifest["types"]),
                        "resolved concrete identities and ownership analysis feed the same checked construction output")
                construction = types[NS + "Root"]["construction_plan"]["shapes"][0]
                require([field["name"] for field in construction["fields"]] == ["first", "second", "leaf", "hooked"]
                        and construction["final_steps"] == ["declaration-order-field-evaluation", "native-struct-literal", "return-value"],
                        "same generated manifest carries resolved declaration-order construction")
                return {"compiler_commit": metadata["compiler_commit"], "target": target, "schema_digest": metadata["schema_digest"], "roots": sorted(exported)}
            campaign.case("export-header-and-manifest", header)

            def bounded_type_graph():
                directory = work / "deep-type-graph"; directory.mkdir()
                count = 4096
                models = directory / "models.goose"
                models.write_text("namespace acceptance_contract_fixture;\n" +
                    "".join(f"struct Deep{i} {{ next: Deep{i + 1} }}\n" for i in range(count - 1)) +
                    f"struct Deep{count - 1} {{ value: u8 }}\n")
                entry = directory / "export.goose"; entry.write_text("import .models;\n")
                result = campaign.run([compiler, "describe-types", entry, "--type", NS + "Deep0"], cwd=directory, success=False)
                diagnostic = result.stdout + result.stderr
                require(result.returncode > 0 and "resolved type graph nesting exceeds compiler limit 256" in diagnostic,
                        "distinct-declaration depth admission must be a normal targeted diagnostic, never a host-stack signal")
                origins = re.findall(r"models\.goose:(\d+):\d+", diagnostic)
                require(origins and any(2 <= int(line) <= count + 1 for line in origins) and "Deep" in diagnostic,
                        "bounded graph rejection must retain concrete changing declaration identities and real originating source field locations")
                wide_count = 512
                wide = directory / "wide.goose"
                wide.write_text("namespace acceptance_contract_fixture;\n" +
                    "".join(f"struct WideLeaf{i} {{ value: u8 }}\n" for i in range(wide_count)) +
                    "struct WideRoot {\n" + "".join(f"    field_{i}: WideLeaf{i},\n" for i in range(wide_count)) + "}\n")
                wide_entry = directory / "wide_export.goose"; wide_entry.write_text("import .wide;\n")
                output = campaign.run([compiler, "describe-types", wide_entry, "--type", NS + "WideRoot"], cwd=directory)
                observed = json.loads(output.stdout)
                root_record = observed["types"][observed["roots"][0]]
                require(len(root_record["fields"]) == wide_count and len(observed["types"]) >= wide_count + 2,
                        "admission is a depth bound, not a global rejection of a wide graph with more than 256 distinct concrete types")
                return {"deep_declarations": count, "depth_limit": 256, "deep_source_sha256": sha(models),
                        "normal_failure_exit": result.returncode, "diagnostic": diagnostic,
                        "wide_fields": wide_count, "wide_types": len(observed["types"]), "wide_source_sha256": sha(wide)}
            campaign.case("bounded-distinct-type-graph", bounded_type_graph)

            def expanding_generic():
                source = ROOT / "compiler-conformance/expanding.goose"
                result = campaign.run([compiler, "describe-types", source, "--type", "expanding::Grow<u8>"], cwd=source.parent, success=False)
                diagnostic = result.stdout + result.stderr
                arguments = set(re.findall(r"Grow<[^>]+>", diagnostic))
                require(result.returncode > 0 and "expanding generic type graph" in diagnostic
                        and "originating field" in diagnostic and "expanding.goose:2:" in diagnostic
                        and len(arguments) >= 2 and "u8" in diagnostic,
                        "actual expanding-generic rejection must show changing concrete arguments and originating field location, not merely a generic failure")
                return {"source_sha256": sha(source), "concrete_arguments": sorted(arguments), "diagnostic": diagnostic}
            campaign.case("expanding-generic-field-diagnostic", expanding_generic)

            def bounded_type_constructors():
                directory = work / "constructor-depth"; directory.mkdir()
                source = directory / "models.goose"
                source.write_text("namespace acceptance_contract_fixture;\nstruct Nested { value: u8" + "[1]" * 1024 + " }\n")
                entry = directory / "export.goose"; entry.write_text("import .models;\n")
                result = campaign.run([compiler, "describe-types", entry, "--type", NS + "Nested"], cwd=directory, success=False)
                diagnostic = result.stdout + result.stderr
                require(result.returncode > 0 and "type constructor validation nesting exceeds compiler limit 512" in diagnostic
                        and "models.goose:2:" in diagnostic,
                        "nonnominal array validation must reject normally at its explicit bound with a real source location, not host recursion overflow")
                return {"array_constructors": 1024, "validation_depth_limit": 512,
                        "source_sha256": sha(source), "normal_failure_exit": result.returncode, "diagnostic": diagnostic}
            campaign.case("bounded-nonnominal-type-constructors", bounded_type_constructors)

            def unsupported_construction():
                directory = work / "unsupported-construction"; directory.mkdir()
                for item in FIXTURES.glob("*.goose"): shutil.copyfile(item, directory / item.name)
                models = directory / "models.goose"
                models.write_text(models.read_text() + "\nroot struct UnsupportedOwner { values: u8[>..] = [] }\nstruct RecursiveOwner { value: u8, next: RecursiveOwner? }\n")
                entry = directory / "export.goose"
                entry.write_text(f'import goose_wire from "{ROOT / "goose_wire"}";\nimport .models;\n')
                side = directory / "policy.json"; side.write_text('{"formats":["json"],"types":{}}')
                outcomes = []
                for index, name in enumerate((NS + "UnsupportedOwner", "u8[>..]", NS + "RecursiveOwner")):
                    exported = campaign.run([compiler, "describe-types", entry, "--type", name], cwd=directory)
                    metadata_file = directory / f"types_{index}.json"; metadata_file.write_text(exported.stdout)
                    destination = directory / f"rejected_{index}.goose"
                    result = campaign.generate(generator, metadata_file, side, destination, success=False)
                    expected = ["ordinary decode outcome cannot own root/resizable storage"] if index != 2 else [
                        "recursive borrowed construction requires an explicit caller-owned pool constructor",
                        "reference construction requires an explicit pool/owner adapter"]
                    require(any(message in result.stderr for message in expected) and not destination.exists(),
                            "actual unsupported root/resizable/recursive ordinary outcome must reject with its construction capability diagnostic before publication")
                    outcomes.append({"root": name, "metadata_sha256": sha(metadata_file), "diagnostic": result.stderr})
                require(campaign.snapshot(generator, facade) == original, "unsupported construction cannot modify a prior complete generation")
                return {"rejections": outcomes, "legal_owner_constructor": "integration:derive/conversion_integration.sh"}
            campaign.case("unsupported-owned-construction", unsupported_construction)

            def deterministic():
                second = work / "second.goose"
                campaign.generate(generator, metadata_path, policy_path, second)
                require(campaign.snapshot(generator, second) == original, "two actual generation runs must produce byte-identical facade/source/manifest")
                keys = [t["ordering_key"] for t in manifest["types"]]
                require(keys == sorted(set(keys)), "stable unique qualified concrete ordering")
                return {"runs": 2, "source_sha256": sha(source), "ordering_keys": keys}
            campaign.case("deterministic-two-runs", deterministic)

            def matching():
                collision = types[NS + "Collision65"]["shapes"][0]["lookup"]
                require(collision["algorithm"] == "bounded-displacement-hash" and collision["table_size"] == 256, "adversarial native fixture must use actual hash, not fallback")
                require(int(collision["seed1"], 16) == SEED1 and int(collision["seed2"], 16) == SEED2, "independent collision oracle must match declared construction seeds")
                fallback = types[NS + "Fallback65"]["shapes"][0]["lookup"]
                require(fallback["fallback"] and fallback["fallback_reason"] and 0 < fallback["construction_work"] <= 262144, "forced real bounded construction must report fallback/work cap")
                require(fallback["table_size"] <= 256, "bounded construction space")
                for width in WIDTHS:
                    presence = types[NS + f"Wide{width}"]["construction_plan"]["shapes"][0]["presence"]
                    words = 0 if width <= 64 else (width + 31) // 32
                    require(presence == {"representation": "inline-u64" if width <= 64 else "scratch-u32",
                                        "storage": "inline" if width <= 64 else "workspace.indices-lifo",
                                        "field_count": width, "scratch_words": words, "scratch_bytes": words * 4,
                                        "resource": "DuplicateIndexes"}, "manifest must state exact native-field mask boundary and charge")
                native = consumer(campaign, work, manifest, policy, known, unknown)
                return {"native": native, "collision": {"known": known, "unknown": unknown, "lookup": collision}, "fallback": fallback}
            campaign.case("native-wide-collision-and-fallback", matching)

            def unknown_policies():
                cases = [(lambda p: p["types"].update({NS + "Absent": {}}), "absent from"),
                         (lambda p: p["types"][NS + "Root"].update({"unknown_rule": True}), "unknown goose_wire policy"),
                         (lambda p: p["types"][NS + "Root"]["fields"]["first"].update({"bound": {"deserialize": ["not_a_concrete_export"]}}), "bound")]
                for index, (mutate, message) in enumerate(cases):
                    changed = json.loads(json.dumps(policy)); mutate(changed)
                    path = work / f"unknown-{index}.json"; path.write_text(json.dumps(changed))
                    result = campaign.generate(generator, metadata_path, path, facade, success=False)
                    require(message in result.stderr, "targeted invalid type/rule/bound diagnostic, not arbitrary failure")
                    require(campaign.snapshot(generator, facade) == original, "invalid policy must preserve prior complete generation")
                return {"targeted_rejections": len(cases)}
            campaign.case("unknown-type-rule-and-bound", unknown_policies)

            def nonascii_automatic_name():
                # Native identifiers are ASCII, so malformed metadata must fail
                # admission before rename_all. Exercise the rename primitive in
                # native code, then consume an explicit UTF-8 public wire name.
                changed = json.loads(json.dumps(metadata))
                record = next(row for row in changed["types"] if row.get("spelling") == NS + "Root")
                record["fields"][0]["name"] = "café"
                malformed = work / "nonascii-name.json"; malformed.write_text(json.dumps(changed, ensure_ascii=False))
                naming_policy = {"formats": ["json"], "roots": [NS + "Root"],
                                 "types": {NS + "Root": {"rename_all": "snake_case"}}}
                side = work / "automatic-name.json"; side.write_text(json.dumps(naming_policy))
                result = campaign.generate(generator, malformed, side, facade, success=False)
                require("compiler field name is not an accessible identifier" in result.stderr,
                        "malformed non-ASCII native identifiers must fail compiler metadata admission")
                require(campaign.snapshot(generator, facade) == original, "invalid native identifier cannot overwrite prior source or manifest")
                naming_policy["types"][NS + "Root"]["fields"] = {"first": {"rename": "café"}}
                explicit = work / "explicit-name.json"; explicit.write_text(json.dumps(naming_policy, ensure_ascii=False))
                target = work / "unicode_names.goose"
                campaign.generate(generator, metadata_path, explicit, target)
                observed, unused_source = campaign.committed(generator, target)
                root = observed["roots"][0]
                wire = json.dumps({"café": 42, "second": 7, "leaf": {"number": 9}, "hooked": 11},
                                  ensure_ascii=False, separators=(",", ":"))
                source, executable = work / "unicode_consumer.goose", work / "unicode_consumer"
                source.write_text(f'import goose_wire from "{ROOT / "goose_wire"}";\nimport derive from "{ROOT / "derive"}";\n' + """import std;
import derive.policy;
import goose_wire.model;
import goose_wire.tape;
import goose_wire.workspace;
import goose_wire.json_format;
import goose_wire.direct_json;
import .models;
import .unicode_names;
fn main() {
    for variant in [false, true] {
        for convention in ["lowercase", "UPPERCASE", "PascalCase", "camelCase", "snake_case", "SCREAMING_SNAKE_CASE", "kebab-case", "SCREAMING-KEBAB-CASE"] {
            var renamed: u8[>..] = [];
            assert(!goose_wire_derive_policy::rename(renamed, "café", convention, variant));
            assert(renamed.len == 0);
        }
    }
    var unchanged: u8[>..] = [];
    assert(goose_wire_derive_policy::rename(unchanged, "café", "", false) && unchanged == "café");
    var document = goose_wire_tape::DocumentOwner {};
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var decode_ws = goose_wire_workspace::DecodeWorkspace {};
""" + f"""    assert(goose_wire_json::parse_document({literal(wire)}, document, parse_ws));
    let decoded = goose_wire_generated::{root["decode"]}(goose_wire_tape::root(document), decode_ws);
    match decoded {{
        Value item => {{
            assert(item.value.first == 42 && item.value.second == 7 && item.value.leaf.number == 9 && item.value.hooked == 11);
            var encoder = goose_wire_direct_json::Encoder {{}}; var encode_ws = goose_wire_workspace::DecodeWorkspace {{}};
            assert(goose_wire_generated::{root["encode"]}(item.value, encoder, encode_ws, goose_wire_model::Limits {{}}));
            assert(encoder.output == {literal(wire)});
        }},
        Error item => abort(item.error.detail)
    }}
""" + '    print("{\\"automatic_nonascii_rejections\\":16,\\"explicit_wire_name\\":\\"café\\"}");\n}\n')
                campaign.build(source, executable)
                native = json.loads(campaign.run([executable], cwd=work).stdout)
                require(native == {"automatic_nonascii_rejections": 16, "explicit_wire_name": "café"},
                        "native naming consumer must reject every automatic convention and round-trip the explicit wire name")
                return {"adversarial_metadata": True, "native_nonascii_identifier_claimed": False,
                        "diagnostic": result.stderr, "native": native}
            campaign.case("nonascii-auto-name-rejection", nonascii_automatic_name)

            def schema_rejections():
                for index, (key, value, diagnostic) in enumerate((("schema", "goose.describe-types/2", "expected compiler export schema"), ("schema_revision", 2, "unsupported compiler export schema revision"), ("schema_digest", "0000000000000000", "contract digest differs"))):
                    changed = dict(metadata); changed[key] = value
                    path = work / f"schema-{index}.json"; path.write_text(json.dumps(changed))
                    result = campaign.generate(generator, path, policy_path, facade, success=False)
                    require(diagnostic in result.stderr, "intended metadata contract diagnostic")
                    require(campaign.snapshot(generator, facade) == original, "schema rejection must preserve prior output")
                return {"schema_rejections": 3}
            campaign.case("single-schema-rejections", schema_rejections)

            def stale_inputs():
                changed = json.loads(json.dumps(policy)); changed["types"][NS + "Root"]["fields"]["first"]["rename"] = "changed"
                path = work / "changed-policy.json"; path.write_text(json.dumps(changed))
                campaign.generate(generator, metadata_path, path, facade, check=True, success=False)
                dependency = work / "dependency.goose"; previous = dependency.read_text()
                dependency.write_text(previous + "\n// changed imported bytes\n")
                try:
                    stale = campaign.generate(generator, metadata_path, policy_path, facade, check=True, success=False)
                    require("resolved export is stale for source dependency" in stale.stderr, "unchanged export cannot approve changed actual imported source bytes")
                    changed_meta, observed = campaign.export(work, selected, filename="changed-dependency.json")
                    require(observed["dependencies"] != metadata["dependencies"], "actual imported content changes export dependency digests")
                    campaign.generate(generator, changed_meta, policy_path, facade, check=True, success=False)
                finally:
                    dependency.write_text(previous)
                model = work / "models.goose"; before = model.read_text()
                require(before.count("ws: goose_wire_workspace::DecodeWorkspace&, value: u16") == 1, "concrete exported hook signature mutation anchor")
                model.write_text(before.replace("ws: goose_wire_workspace::DecodeWorkspace&, value: u16", "ws: goose_wire_workspace::DecodeWorkspace&, value: u32", 1))
                try:
                    signature_meta, observed = campaign.export(work, selected, filename="changed-signature.json")
                    require(observed["callables"] != metadata["callables"], "actual typed callable signature must change exported contract")
                    campaign.generate(generator, signature_meta, policy_path, facade, check=True, success=False)
                finally:
                    model.write_text(before)
                require(campaign.snapshot(generator, facade) == original, "all stale checks must be read-only")
                variant = work / "variant"; variant.mkdir()
                os.symlink(ROOT / "goose_wire", variant / "goose_wire", target_is_directory=True)
                os.symlink(ROOT / "compiler", variant / "compiler", target_is_directory=True)
                shutil.copytree(ROOT / "derive", variant / "derive", ignore=shutil.ignore_patterns("__pycache__", "_goose_wire_generated"))
                version = variant / "derive/manifest.goose"
                version.write_text(version.read_text() + "\n// Acceptance perturbation of the actual compiled generator source revision.\n")
                alternate = variant / "generator"; campaign.build(variant / "derive/main.goose", alternate)
                campaign.generate(alternate, metadata_path, policy_path, facade, check=True, success=False)
                replacement = work / "alternate.goose"
                campaign.generate(alternate, metadata_path, policy_path, replacement)
                revised, revised_source = campaign.committed(alternate, replacement)
                require(revised["generator_source_revision"] != manifest["generator_source_revision"]
                        and revised["input_digest"] != manifest["input_digest"]
                        and revised["export_digest"] == manifest["export_digest"]
                        and revised["policy_digest"] == manifest["policy_digest"]
                        and revised_source.read_bytes() == source.read_bytes(),
                        "harmless actual generator-source revision must change identity/staleness even when generated codec semantics/bytes are identical")
                require(campaign.snapshot(generator, facade) == original, "generator revision mismatch must not modify prior output")
                return {"stale_inputs": ["policy", "import", "callable-signature", "generator-revision"]}
            campaign.case("stale-complete-input-set", stale_inputs)

            def identifiers():
                spellings = ["identity_left_name::Record", "identity_left::name_Record", NS + "Box<u8>", NS + "Box<u16>"]
                require(spellings[0].replace("::", "_") == spellings[1].replace("::", "_"), "fixture must defeat lossy namespace punctuation replacement")
                for operation in ("encode", "decode", "descriptor"):
                    names = [roots[t][operation] for t in spellings]
                    require(len(set(names)) == len(names), "qualified and concrete generic identities must have distinct public symbols")
                    require(all(re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name) for name in names), "legal emitted public identifiers")
                return {t: {k: roots[t][k] for k in ("encode", "decode", "descriptor")} for t in spellings}
            campaign.case("qualified-and-concrete-identifiers", identifiers)

            def selective():
                changed = {"formats": ["json"], "roots": [NS + "Root"], "types": {NS + "Root": {"derive": ["serialize"]}}}
                path = work / "selective.json"; path.write_text(json.dumps(changed)); target = work / "selective.goose"
                campaign.generate(generator, metadata_path, path, target)
                observed, unused_source = campaign.committed(generator, target)
                require(len(observed["roots"]) == 1 and observed["roots"][0]["type"] == NS + "Root", "only requested public root")
                root = observed["roots"][0]
                require(root["serialize"] and not root["deserialize"] and "decode" not in root, "only requested direction")
                require(not any(row["type"] == NS + "Unused" for row in observed["types"]), "unreachable descriptors/helpers must not be emitted")
                require(not any(row["decode_generated"] for row in observed["types"]), "unrequested decoding helpers must not be specialized")
                forbidden = roots[NS + "Unused"]["descriptor"]
                source = work / "unrequested.goose"
                source.write_text(f'import goose_wire from "{ROOT / "goose_wire"}";\nimport .models;\nimport .selective;\nfn main() {{ let value = goose_wire_generated::{forbidden}(); }}\n')
                rejected = campaign.run([compiler, "check", source, "--offline"], cwd=work, success=False)
                require("error: unknown function: goose_wire_generated::" + forbidden in rejected.stderr, "unrequested public symbol must actually fail compiler resolution")
                full_policy = {"formats": ["json", "cbor", "msgpack", "postcard"], "roots": [NS + "Root"], "types": {}}
                full_path = work / "formats_all.json"; full_path.write_text(json.dumps(full_policy))
                full_facade = work / "formats_all.goose"; campaign.generate(generator, metadata_path, full_path, full_facade)
                all_formats, unused_source = campaign.committed(generator, full_facade)
                full_root = all_formats["roots"][0]
                cbor_begin = full_root["decode_formats"]["cbor"]["begin"]
                narrow_policy = {**full_policy, "formats": ["json"]}
                narrow_path = work / "formats_json.json"; narrow_path.write_text(json.dumps(narrow_policy))
                narrow_facade = work / "formats_json.goose"; campaign.generate(generator, metadata_path, narrow_path, narrow_facade)
                narrow, unused_source = campaign.committed(generator, narrow_facade)
                narrow_root = narrow["roots"][0]
                require(set(full_root["decode_formats"]) == {"json", "cbor", "msgpack", "postcard"}
                        and set(narrow_root["decode_formats"]) == {"json"},
                        "format selection must emit only requested native begin/feed/cancel operation families")
                operation = work / "format_operation.goose"
                program = f'import goose_wire from "{ROOT / "goose_wire"}";\nimport goose_wire.cbor_stream;\nimport goose_wire.workspace;\nimport goose_wire.tape;\nimport .models;\nimport .formats_all;\nfn main() {{ var parser = goose_wire_cbor_stream::Parser {{}}; var document = goose_wire_tape::DocumentOwner {{}}; var codec_ws = goose_wire_workspace::DecodeWorkspace {{}}; var state = goose_wire_generated::{full_root["decode_state"]}<goose_wire_cbor_stream::Parser> {{ parser: parser }}; var ws = goose_wire_workspace::DecodeWorkspace {{}}; let result = goose_wire_generated::{cbor_begin}(state, document, codec_ws, ws); }}\n'
                operation.write_text(program)
                campaign.run([compiler, "check", operation, "--offline"], cwd=work)
                operation.write_text(program.replace("import .formats_all;", "import .formats_json;", 1))
                rejected = campaign.run([compiler, "check", operation, "--offline"], cwd=work, success=False)
                require("error: unknown function: goose_wire_generated::" + cbor_begin in rejected.stderr, "unrequested format operation must fail actual compiler resolution using the identical otherwise-valid signature")
                return {"roots": observed["roots"], "types": [r["type"] for r in observed["types"]]}
            campaign.case("selective-native-emission", selective)

            def parallel():
                destination = work / "parallel.goose"
                paths = []
                observer = work / "compiler_observer.py"
                shutil.copyfile(FIXTURES / observer.name, observer); observer.chmod(0o700)
                log = work / "compiler-observations.jsonl"
                observer.with_suffix(".json").write_text(json.dumps({"compiler": str(compiler), "log": str(log)}))
                for index in range(2):
                    changed = json.loads(json.dumps(policy)); changed["types"][NS + "Root"]["fields"]["first"]["rename"] = f"parallel{index}"
                    path = work / f"parallel-{index}.json"; path.write_text(json.dumps(changed)); paths.append(path)
                campaign.generate(generator, metadata_path, paths[0], destination)
                reader = work / "parallel_reader.goose"
                reader.write_text(f'import goose_wire from "{ROOT / "goose_wire"}";\nimport .models;\nimport .parallel;\nfn main() {{ let descriptor = goose_wire_generated::{roots[NS + "Root"]["descriptor"]}(); }}\n')
                def invoke(index):
                    isolated = work / f"worker-{index}"; isolated.mkdir()
                    campaign.generate(generator, metadata_path, paths[index], destination, compiler=observer, cwd=isolated)
                with ThreadPoolExecutor(max_workers=2) as executor:
                    writers = [executor.submit(invoke, index) for index in range(2)]
                    reader_checks = 0
                    while reader_checks < 2 or not all(writer.done() for writer in writers):
                        campaign.run([compiler, "check", reader, "--offline"], cwd=work)
                        reader_checks += 1
                    for writer in writers: writer.result()
                observed, current_source = campaign.committed(generator, destination)
                require(observed["policy_digest"] in {sha(path) for path in paths}, "parallel facade must identify one complete input set")
                current = campaign.snapshot(generator, destination)
                require(current[1] == current_source.read_bytes(), "parallel published source/manifest must be consistent")
                with ThreadPoolExecutor(max_workers=2) as executor:
                    list(executor.map(lambda index: campaign.generate(generator, metadata_path, paths[0], destination, compiler=observer, cwd=work), range(2)))
                observations = [json.loads(line) for line in log.read_text().splitlines()]
                stages = {}
                for invocation in observations:
                    if invocation["argv"][0] == "check":
                        sources = invocation["validation_sources"]
                        require(sources and all(Path(row["root_alias"]).is_absolute() and Path(row["stage"]).is_absolute()
                                                and row["alias_identity"] == row["staged_identity"] for row in sources),
                                "actual selected compiler must check an owned staging witness through its same-inode package-root alias")
                        stages.setdefault(invocation["parent"], set()).update(Path(row["stage"]) for row in sources)
                require(len(stages) == 4, "each concurrent generator must invoke the actual selected compiler before publication")
                require(sum(len(paths) for paths in stages.values()) == len(set().union(*stages.values())), "concurrent invocations must never share a staging directory")
                require(all(not path.exists() for paths in stages.values() for path in paths), "successful validation must remove every exclusive staging directory")
                require(all(not Path(row["root_alias"]).exists() for invocation in observations
                            for row in invocation.get("validation_sources", [])), "successful checking must remove every exclusive package-root alias")
                campaign.generate(generator, metadata_path, paths[0], destination, check=True, compiler=observer)
                return {"different_input_workers": 2, "same_input_workers": 2, "reader_compiler_checks": reader_checks,
                        "compiler_observations": observations, "exclusive_stage_directories": {str(pid): sorted(map(str, paths)) for pid, paths in stages.items()},
                        "policy_digest": observed["policy_digest"]}
            campaign.case("parallel-complete-publication", parallel)

            def collision_diagnostics():
                changed = json.loads(json.dumps(policy)); changed["types"][NS + "Root"]["fields"]["first"]["alias"] = ["second"]
                path = work / "collision-policy.json"; path.write_text(json.dumps(changed))
                result = campaign.generate(generator, metadata_path, path, facade, success=False)
                root_type = next(row for row in metadata["types"] if row.get("spelling") == NS + "Root")
                fields = {field["name"]: field for field in root_type["fields"]}
                for name in ("first", "second"):
                    origin = fields[name]["source"]
                    require(str(origin["file"]) in result.stderr and f':{origin["line"]}' in result.stderr,
                            "collision diagnostic must retain BOTH original field source locations")
                require(str(path) in result.stderr, "collision diagnostic must also identify sidecar policy location")
                require(campaign.snapshot(generator, facade) == original, "ambiguous names cannot replace prior generation")
                return {"locations": [fields[n]["source"] for n in ("first", "second")], "policy": str(path)}
            campaign.case("both-source-collision-diagnostics", collision_diagnostics)

            def checked_source():
                target = work / "checked.goose"; campaign.generate(generator, metadata_path, policy_path, target)
                before = campaign.snapshot(generator, target)
                changed = json.loads(json.dumps(policy)); changed["types"][NS + "Root"]["fields"]["hooked"]["serialize_with"] = NS + "bad_hook"
                path = work / "bad-hook-policy.json"; path.write_text(json.dumps(changed))
                result = campaign.generate(generator, metadata_path, path, target, success=False)
                root_type = next(row for row in metadata["types"] if row.get("spelling") == NS + "Root")
                origin = next(field["source"] for field in root_type["fields"] if field["name"] == "hooked")
                require(str(origin["file"]) in result.stderr and f':{origin["line"]}' in result.stderr, "actual compiler error must map to original field")
                require("Root" in result.stderr and "hooked" in result.stderr and str(path) in result.stderr, "diagnostic must retain original type, field and policy")
                require(re.search(r"[^\s]+[/\\]codecs\.goose:\d+", result.stderr) is not None, "diagnostic must retain a real generated staging compiler location, not merely the original model location")
                require(campaign.snapshot(generator, target) == before, "compiler-invalid generated source must never be published")
                return {"original": origin, "policy": str(path), "rejected_callable": NS + "bad_hook"}
            campaign.case("checked-source-and-original-diagnostics", checked_source)

            def publication_failures():
                minimal = {"formats": ["json"], "types": {NS + "Root": {"fields": {"hooked": {"serialize_with": NS + "good_hook"}}}}}
                small_meta, unused = campaign.export(work, [NS + "Root"], filename="small-types.json")
                small_policy = work / "small-policy.json"; small_policy.write_text(json.dumps(minimal))
                changed = json.loads(json.dumps(minimal)); changed["types"][NS + "Root"]["fields"]["first"] = {"rename": "replacement"}
                changed_path = work / "replacement-policy.json"; changed_path.write_text(json.dumps(changed))
                staged = work / "prepared.goose"; campaign.generate(generator, small_meta, changed_path, staged)
                desired, desired_source = campaign.committed(generator, staged); identity = desired_source.parent.name
                outcomes = []
                for boundary in ("generation-directory", "source-file", "manifest-file", "facade-file", "root-directory", "formatter"):
                    directory = work / ("failure-" + boundary); directory.mkdir()
                    for name in ("models.goose", "identity_one.goose", "identity_two.goose", "dependency.goose"):
                        shutil.copyfile(work / name, directory / name)
                    destination = directory / "codecs.goose"
                    if boundary not in ("root-directory", "facade-file"):
                        campaign.generate(generator, small_meta, small_policy, destination)
                        previous = campaign.snapshot(generator, destination)
                    else:
                        previous = None
                    generated = directory / "_goose_wire_generated"
                    replacement = generated / identity
                    if boundary == "root-directory": generated.write_text("occupied root path")
                    elif boundary == "generation-directory": replacement.write_text("occupied generation path")
                    elif boundary in ("source-file", "manifest-file"):
                        replacement.mkdir(); (replacement / ("codecs.goose" if boundary == "source-file" else "manifest.json")).mkdir()
                    elif boundary == "facade-file": destination.mkdir()
                    result = campaign.generate(generator, small_meta, changed_path, destination, success=False,
                                               compiler=generator if boundary == "formatter" else compiler)
                    if boundary != "formatter": require("cannot publish" in result.stderr, "filesystem publication failure must reach the intended boundary, not unrelated typechecking")
                    if previous is not None: require(campaign.snapshot(generator, destination) == previous, "failed publication must preserve old facade/source/manifest bytes")
                    elif boundary == "root-directory": require(not destination.exists(), "fresh failed set must not publish a facade")
                    else: require(destination.is_dir(), "failed facade publication cannot overwrite destination directory")
                    outcomes.append(boundary)
                return {"injected_filesystem_boundaries": outcomes, "desired_policy_digest": desired["policy_digest"]}
            campaign.case("publication-failure-boundaries", publication_failures)
            campaign.report["status"] = "failed" if any(row["status"] != "passed" for row in campaign.report["cases"]) else "passed"
    finally:
        if campaign.report["status"] == "running": campaign.report["status"] = "runner-error"
        campaign.save()
    require(campaign.report["status"] == "passed", "generator contract failures: " + ", ".join(row["id"] for row in campaign.report["cases"] if row["status"] != "passed"))
    print(f"{len(campaign.report['cases'])} actual generator contracts passed; {campaign.output}")


if __name__ == "__main__":
    main()
