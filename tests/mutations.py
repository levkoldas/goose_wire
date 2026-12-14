#!/usr/bin/env python3
"""Kill five design §23 mutants in throwaway copies; never edit original sources.

Run after the full native integration is ready:
  python3 tests/mutations.py --goose compiler/build/reproducible/goose --report artifacts/mutations.json

Baseline compilation and execution must pass. A mutant compile error is an
invalid experiment, not a killed mutant. Only a successfully compiled mutant
whose focused behavioral assertion exits nonzero is killed. Any survivor fails
acceptance. Reports contain actual argv, return codes, stdout and stderr only.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
MUTANTS = (
    ("limit", "goose_wire/model.goose",
     "current <= limit && amount <= limit - current",
     "current <= limit && amount < limit - current"),
    ("duplicate", "goose_wire/name_index.goose",
     "if order == 0 { return duplicate(ws, ws.indices[right], offset); }",
     "if order != 0 { return duplicate(ws, ws.indices[right], offset); }"),
    ("alias", "derive/policy.goose",
     "if !add_name(graph, plan, meta, side, item, goose_wire_derive_input::text(side, alias), index, alias_site) { return false; }",
     "if !add_name(graph, plan, meta, side, item, goose_wire_derive_input::text(side, alias), index + 1, alias_site) { return false; }"),
    ("varint", "goose_wire/postcard.goose",
     "if remaining < 7 && payload >= (1 as u64 << remaining) {",
     "if remaining < 7 && payload > (1 as u64 << remaining) {"),
    ("float", "goose_wire/number.goose",
     "if remainder > 0 || (remainder == 0 && quotient & 1 != 0) { quotient++; }",
     "if remainder > 0 || (remainder == 0 && quotient & 1 == 0) { quotient++; }"),
)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def source_hashes(root):
    return {str(path.relative_to(root)): digest(path)
            for directory in ("goose_wire", "derive", "tests", "compiler/stdlib")
            for path in sorted((root / directory).rglob("*.goose"))}


def copy_sources(destination):
    # Runtime and derive are sibling packages of the native consumer directory,
    # never descendants of a consumer's implicit local package. No symlinks
    # point back into a real runtime module that a mutation could overwrite.
    # Source identity embeds the locked stdlib bytes relative to derive. Copy
    # that real input context too, without copying compiler build artifacts.
    for directory in ("goose_wire", "derive", "compiler/stdlib"):
        shutil.copytree(ROOT / directory, destination / directory,
                        ignore=shutil.ignore_patterns("__pycache__"))
    (destination / "tests").mkdir()
    for name in ("mutation_cases.goose", "mutation_alias.goose"):
        shutil.copyfile(ROOT / "tests" / name, destination / "tests" / name)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--goose", type=Path, required=True)
    parser.add_argument("--cc", default="clang")
    parser.add_argument("--report", type=Path, required=True)
    arguments = parser.parse_args()
    goose = arguments.goose.resolve(strict=True)
    report_path = arguments.report.resolve()
    original = source_hashes(ROOT)
    if report_path.suffix != ".json" or any(report_path.is_relative_to(ROOT / directory)
                                           for directory in ("goose_wire", "derive", "tests")):
        parser.error("report must be a JSON artifact outside the source directories")
    report_path.parent.mkdir(parents=True, exist_ok=True)
    report = {"status": "running", "compiler": str(goose), "compiler_sha256": digest(goose),
              "original_sources": original, "commands": [], "mutants": []}

    def save():
        report_path.write_text(json.dumps(report, indent=2) + "\n")

    def run(argv, cwd, required=True):
        argv = [str(value) for value in argv]
        record = {"argv": argv, "cwd": str(cwd)}
        report["commands"].append(record)
        save()
        result = subprocess.run(argv, cwd=cwd, capture_output=True, text=True)
        record.update(returncode=result.returncode, stdout=result.stdout, stderr=result.stderr)
        save()
        if required and result.returncode:
            raise RuntimeError(f"prerequisite/baseline/build failed: {argv}\n{result.stdout}{result.stderr}")
        return result

    def compile_program(tree, name):
        source = tree / "tests" / (name + ".goose")
        generated = tree / (name + ".c")
        executable = tree / name
        run([goose, "-o", generated, source, "--standalone", "--debug", "--no-bce", "-O0"], tree)
        run([arguments.cc, "-std=c11", "-O0", "-g", generated, "-o", executable,
             "-lm", "-pthread", "-ldl"], tree)
        return executable

    save()
    try:
        run([goose, "version"], ROOT)
        run([arguments.cc, "--version"], ROOT)
        with tempfile.TemporaryDirectory(prefix="goose_wire-mutations-") as temporary:
            work = Path(temporary)
            baseline = work / "baseline"
            copy_sources(baseline)
            # Keep the exporter's implicit local package outside the copied
            # runtime and derive packages, just like the native tests consumer.
            # Otherwise goose_wire/model is discovered as both a local module and a
            # module of the explicitly imported goose_wire package.
            export_directory = baseline / "model-export"
            export_directory.mkdir()
            export_source = export_directory / "export.goose"
            shutil.copyfile(baseline / "derive" / "examples" / "models.goose",
                            export_directory / "models.goose")
            export_source.write_text(
                f'import goose_wire from {json.dumps(str(baseline / "goose_wire"))};\nimport .models;\n')
            metadata = baseline / "types.json"
            exported = run([goose, "describe-types", export_source,
                            "--type", "derive_fixture::Record"], export_directory)
            metadata.write_text(exported.stdout)
            json.loads(exported.stdout)
            native = compile_program(baseline, "mutation_cases")
            alias = compile_program(baseline, "mutation_alias")
            for name, _, _, _ in MUTANTS:
                run([alias, metadata] if name == "alias" else [native, name], baseline)
            report["baseline"] = "passed"
            for name, relative, anchor, replacement in MUTANTS:
                tree = work / name
                copy_sources(tree)
                target = tree / relative
                before = target.read_text()
                if before.count(anchor) != 1 or before.count(replacement) != 0:
                    raise RuntimeError(f"{name}: mutation anchor not unique or replacement already present")
                mutated = before.replace(anchor, replacement, 1)
                if mutated.count(replacement) != 1:
                    raise RuntimeError(f"{name}: replacement is not unique")
                target.write_text(mutated)
                entry = {"name": name, "source": relative, "anchor": anchor,
                         "replacement": replacement,
                         "original_sha256": hashlib.sha256(before.encode()).hexdigest(),
                         "mutant_sha256": digest(target), "status": "building"}
                report["mutants"].append(entry)
                save()
                binary = compile_program(tree, "mutation_alias" if name == "alias" else "mutation_cases")
                result = run([binary, metadata] if name == "alias" else [binary, name], tree, required=False)
                entry["status"] = "killed" if result.returncode else "survived"
                entry["returncode"] = result.returncode
                save()
            survivors = [entry["name"] for entry in report["mutants"] if entry["status"] == "survived"]
            if survivors:
                raise RuntimeError("mutation survivors: " + ", ".join(survivors))
        report["status"] = "passed"
    except Exception as error:
        report["status"] = "failed"
        report["error"] = str(error)
        raise
    finally:
        unchanged = source_hashes(ROOT) == original
        report["original_sources_unchanged"] = unchanged
        if not unchanged:
            report["status"] = "failed"
        save()
        if not unchanged:
            raise RuntimeError("original source hashes changed during isolated mutation experiment")
    print(f"Five compiled mutants killed; originals unchanged; evidence: {report_path}")


if __name__ == "__main__":
    main()
