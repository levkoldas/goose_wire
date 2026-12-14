#!/usr/bin/env python3
"""Generate C and compile with ASan/UBSan and optional native edge feedback."""
import argparse
import hashlib
import json
from pathlib import Path
import platform
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
import provenance as build_provenance
MATCHERS = (("Linear", 7, "length-filtered-linear"),
            ("Tree", 8, "balanced-exact-byte-decision-tree"),
            ("BoundaryTree", 63, "balanced-exact-byte-decision-tree"),
            ("Hash", 64, "bounded-displacement-hash"))


def input_snapshot(goose, cc):
    sources = {}
    for folder in ("fuzz", "derive", "goose_wire"):
        directory = ROOT / folder
        paths = [path.name for path in directory.iterdir() if path.is_file() and
                 ((path.suffix == ".goose" and not path.name.endswith("_test.goose")) or
                  (folder == "fuzz" and (path.suffix in {".py", ".c"} or path.name == "goose_wire.json")))]
        # Enumerate the production modules instead of a fixed generator registry:
        # newly added source_identity/ownership_path modules participate too.
        sources[folder] = build_provenance.inventory(directory, paths)
    sources["compiler/stdlib"] = build_provenance.inventory(ROOT / "compiler" / "stdlib")
    return {"goose": build_provenance.file_record(goose),
            "c_compiler": build_provenance.file_record(cc),
            "build_helper": build_provenance.file_record(ROOT / "tools" / "provenance.py"),
            "generation_sources": sources}


def generated_fixtures(goose, out, commands):
    stage = out / "sources"
    stage.mkdir(parents=True, exist_ok=True)
    runtime = ROOT / "goose_wire"
    for name in ("main.goose", "formats.goose", "models.goose", "generated_checks.goose",
                 "partitions.goose", "numeric_checks.goose", "exact.goose"):
        source = (ROOT / "fuzz" / name).read_text()
        source = source.replace('import goose_wire from "../goose_wire";', f'import goose_wire from "{runtime}";')
        (stage / name).write_text(source)
    export = stage / "export.goose"
    export.write_text(f'import goose_wire from "{runtime}";\nimport .models;\n')
    metadata, facade = stage / "types.json", stage / "codecs.goose"
    roots = [f"fuzz_models::{name}" for name, _, _ in MATCHERS] + ["fuzz_models::Retry.."]
    describe = [str(goose), "describe-types", str(export)]
    for root in roots:
        describe += ["--type", root]
    generate = [str(goose), str(ROOT / "derive" / "main.goose"), "--",
                str(metadata), str(ROOT / "fuzz" / "goose_wire.json"), str(facade),
                "models", str(runtime), str(goose)]
    manifest_command = [str(goose), str(ROOT / "derive" / "main.goose"), "--", "--manifest", str(facade)]
    for invocation, output in ((describe, metadata), (generate, None),
                               (manifest_command, stage / "manifest.json")):
        commands.append(invocation)
        print(json.dumps(invocation), flush=True)
        if output is None:
            subprocess.run(invocation, cwd=ROOT, check=True)
        else:
            output.write_bytes(subprocess.check_output(invocation, cwd=ROOT))
    manifest = json.loads((stage / "manifest.json").read_text())
    declarations = {item["type"]: item for item in manifest["types"]}
    for name, count, algorithm in MATCHERS:
        shape = declarations[f"fuzz_models::{name}"]["shapes"][0]
        lookup = shape["lookup"]
        if lookup["accepted_names"] != count + 1 or lookup["algorithm"] != algorithm:
            raise RuntimeError(f"fixture did not select its required actual generated matcher: {name}: {lookup}")
    exports = {item["type"]: item for item in manifest["roots"]}
    bindings = ('namespace harness_bindings;\nimport std;\n'
                f'import goose_wire from "{runtime}";\n'
                'import goose_wire.tape;\nimport goose_wire.workspace;\nimport goose_wire.error;\n'
                'import .models;\nimport .codecs;\n')
    for name, count, _ in MATCHERS:
        decode = exports[f"fuzz_models::{name}"]["decode"]
        bindings += (f'fn check_{name}(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&, '
                     'field: u32, expected: u8, category: goose_wire_error::Category) {\n'
                     f'    let result = goose_wire_generated::{decode}(value, ws);\n'
                     '    match result {\n'
                     '        Value item => {\n'
                     '            assert(category == goose_wire_error::Category.None);\n')
        for index in range(count):
            bindings += f'            assert(item.value.field{index} == (if field == {index} {{ expected }} else {{ 0 as u8 }}));\n'
        bindings += ('        },\n'
                     '        Error item => assert(category != goose_wire_error::Category.None && item.error.category == category)\n'
                     '    }\n}\n')
    decode = exports["fuzz_models::Retry.."]["decode"]
    bindings += ('fn retry(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) {\n'
                 f'    return goose_wire_generated::{decode}(value, ws);\n'
                 '}\n')
    (stage / "bindings.goose").write_text(bindings)
    return stage, manifest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--goose", type=Path, required=True)
    parser.add_argument("--cc", default="clang")
    parser.add_argument("--coverage", action="store_true", help="instrument generated C with Clang trace-pc-guard")
    parser.add_argument("--out", type=Path, default=ROOT / "fuzz" / "build")
    args = parser.parse_args()
    if platform.system() != "Linux":
        parser.error("this generated-C linker recipe is explicitly Linux-only")
    goose = args.goose.resolve()
    cc = shutil.which(args.cc)
    if cc is None:
        parser.error(f"C compiler executable is unavailable: {args.cc}")
    args.cc = str(Path(cc).resolve())
    initial_inputs = input_snapshot(goose, args.cc)
    goose_version = subprocess.check_output([str(goose), "version"], text=True)
    c_compiler_version = subprocess.check_output([args.cc, "--version"], text=True)
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    commands = []
    stage, fixture_manifest = generated_fixtures(goose, out, commands)
    generated, executable = out / "fuzz.c", out / "fuzz"
    flags = ["-std=c11", "-O1", "-g", "-fno-omit-frame-pointer", "-fsanitize=address,undefined", "-fno-sanitize-recover=all"]
    commands.append([str(goose), "-o", str(generated), str(stage / "main.goose"), "--standalone", "--debug", "--no-bce", "-O0"])
    if args.coverage:
        # Only the real generated parser/runtime gets coverage instrumentation.
        # The callback is a separate, sanitizer-checked but uninstrumented TU.
        native_object, callback_object = out / "fuzz.o", out / "coverage.o"
        commands += [
            [args.cc, *flags, "-fsanitize-coverage=edge,trace-pc-guard", "-c", str(generated), "-o", str(native_object)],
            [args.cc, *flags, "-c", str(ROOT / "fuzz" / "coverage.c"), "-o", str(callback_object)],
            [args.cc, *flags, str(native_object), str(callback_object), "-o", str(executable), "-lm", "-pthread", "-ldl"],
        ]
    else:
        commands.append([args.cc, *flags, str(generated), "-o", str(executable), "-lm", "-pthread", "-ldl"])
    for command in commands[3:]:
        print(json.dumps(command), flush=True)
        subprocess.run(command, cwd=ROOT, check=True)
    final_inputs = input_snapshot(goose, args.cc)
    if final_inputs != initial_inputs:
        changed = [name for name in initial_inputs if initial_inputs[name] != final_inputs[name]]
        raise RuntimeError("fuzz build inputs changed during generation/compilation: " +
                           ", ".join(changed) + "; rebuild after source edits finish")
    fixture_inputs = {entry["path"]: entry["sha256"]
                      for entry in initial_inputs["generation_sources"]["fuzz"]["files"]}
    provenance = {
        "commands": commands,
        "goose_version": goose_version,
        "c_compiler_version": c_compiler_version,
        "goose_sha256": initial_inputs["goose"]["sha256"],
        "c_compiler_sha256": initial_inputs["c_compiler"]["sha256"],
        "input_snapshot": initial_inputs,
        "inputs_unchanged_after_build": True,
        "generated_c_sha256": hashlib.sha256(generated.read_bytes()).hexdigest(),
        "executable_sha256": hashlib.sha256(executable.read_bytes()).hexdigest(),
        "platform": platform.platform(),
        "generated_fixtures": fixture_manifest,
        "fixture_input_sha256": {name: fixture_inputs[name]
                                 for name in ("models.goose", "goose_wire.json", "generated_checks.goose", "numeric_checks.goose", "partitions.goose", "exact.goose")},
        "coverage": {"enabled": args.coverage, "instrumentation": "clang edge,trace-pc-guard" if args.coverage else None,
                     "bitmap_bytes": 1048576 if args.coverage else 0,
                     "sidecar_sha256": fixture_inputs["coverage.c"] if args.coverage else None,
                     "scope": "generated C including parsers, scanners, numeric conversion and embedded runtime" if args.coverage else None},
    }
    (out / "provenance.json").write_text(json.dumps(provenance, indent=2) + "\n")


if __name__ == "__main__":
    main()
