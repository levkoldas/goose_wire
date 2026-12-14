#!/usr/bin/env python3
"""Generate, compile and exercise concrete typed Record/Event Rust interop.

Usage: python3 interop/generated_run.py /path/to/goose [output-directory]
The default output is interop/generated/results. A cached interop/results manifest
is reused only after checking its compiler, all current inputs, executable hashes,
and every retained fixture. Otherwise the existing locked Rust/native runner is
invoked. No cached success is treated as generated-code evidence.
"""
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parent.parent
HERE = ROOT / "interop"
NAMES = ("record", "enum_unit", "enum_newtype", "enum_tuple", "enum_struct")
PROFILES = (("json", "default"), ("cbor", "default"),
            ("msgpack", "named"), ("msgpack", "positional"), ("postcard", "default"))


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def reference_sources():
    # This is the input selection implemented by interop/run.py, not merely the
    # subset that an older retained manifest happened to record.
    sources = [p for p in HERE.iterdir() if p.is_file() and
               p.suffix in (".rs", ".goose", ".py", ".json", ".toml", ".lock")]
    sources.extend((ROOT / "goose_wire").glob("*.goose"))
    return {str(p.relative_to(ROOT)): sha256(p) for p in sorted(sources)}


def generation_sources():
    sources = list((ROOT / "derive").glob("*.goose"))
    sources.extend((ROOT / "goose_wire").glob("*.goose"))
    sources.extend(HERE.glob("generated_*"))
    return {str(p.relative_to(ROOT)): sha256(p) for p in sorted(sources) if p.is_file()}


def validated_reference(goose):
    out = HERE / "results"
    path = out / "manifest.json"
    try:
        manifest = json.loads(path.read_text())
        if manifest.get("status") != "passed":
            return None, "reference manifest has no completed passing run"
        if manifest.get("sources") != reference_sources():
            return None, "reference input set or source hashes changed"
        if manifest.get("compiler", {}).get("sha256") != sha256(goose):
            return None, "reference compiler hash changed"
        if manifest.get("configuration") != json.loads((HERE / "configuration.json").read_text()):
            return None, "reference configuration changed"
        reference = out / "target" / "release" / "interop-reference"
        if manifest.get("executables", {}).get("reference_sha256") != sha256(reference):
            return None, "pinned Rust executable hash changed"
        if manifest.get("executables", {}).get("native_sha256") != sha256(HERE / "native"):
            return None, "reference native executable hash changed"
        commands = manifest.get("commands", [])
        if not commands or any(c.get("returncode") != 0 for c in commands):
            return None, "reference commands are incomplete or failed"
        locked_build = any(c["argv"][:3] == ["cargo", "build", "--locked"] for c in commands)
        if not locked_build:
            return None, "reference has no successful locked Rust build"
        fixtures = manifest.get("fixtures", [])
        expected_counts = manifest["configuration"]["expected_fixture_counts"]
        counts = {}
        seen = set()
        for fixture in fixtures:
            key = (fixture["name"], fixture["format"], fixture["profile"])
            if key in seen:
                return None, "reference manifest contains duplicate fixtures"
            seen.add(key)
            profile = f'{fixture["format"]}/{fixture["profile"]}'
            counts[profile] = counts.get(profile, 0) + 1
            for kind in ("rust", "goose", "parsed"):
                retained = fixture["files"][kind]
                file = Path(retained["path"])
                if file.resolve() != (out / kind / fixture["file"]).resolve():
                    return None, "reference fixture path does not match its declaration"
                if sha256(file) != retained["sha256"] or file.stat().st_size != retained["bytes"]:
                    return None, f"reference retained fixture changed: {file}"
        if counts != expected_counts or manifest.get("fixture_counts") != counts:
            return None, "reference fixture profile counts are incomplete"
        if json.loads((out / "rust" / "index.json").read_text()) != [
                {k: v for k, v in fixture.items() if k != "files"} for fixture in fixtures]:
            return None, "reference Rust index disagrees with manifest"
        for name in NAMES:
            for format, profile in PROFILES:
                matches = [f for f in fixtures if (f["name"], f["format"], f["profile"]) == (name, format, profile)]
                if len(matches) != 1 or matches[0]["equality"] != "exact-bytes" or not matches[0]["typed_roundtrip"]:
                    return None, "concrete generated fixture lacks exact typed reference evidence"
        return (manifest, reference), None
    except (OSError, ValueError, KeyError, TypeError) as error:
        return None, f"reference prerequisite cannot be verified: {error}"


def main():
    if len(sys.argv) not in (2, 3):
        raise SystemExit(__doc__)
    goose = Path(sys.argv[1]).resolve(strict=True)
    out = Path(sys.argv[2]).resolve() if len(sys.argv) == 3 else HERE / "generated" / "results"
    if out == HERE / "results":
        raise SystemExit("generated output must not overwrite the reference results directory")
    out.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="run-", dir=out))
    manifest_path = out / "manifest.json"
    manifest = {"schema": "goose.generated-typed-interop/1", "status": "running",
                "started_unix": int(time.time()), "commands": [], "checks": [], "fixtures": [],
                "work": str(work), "scope": {
                    "types": ["generated_interop::Record", "generated_interop::Event.."],
                    "fixtures": list(NAMES), "profiles": [list(p) for p in PROFILES],
                    "generated_fixture_count": len(NAMES) * len(PROFILES),
                    "encode": "actual application values -> generated typed codec -> direct format encoder",
                    "decode": "Rust bytes -> format parser -> generated typed codec -> native field assertions",
                    "decoded_encode": "decoded typed application value -> generated typed codec -> direct format encoder",
                    "rust_check": "existing reference checks complete directories; only these 25 files in each directory are generated outputs; all other files are hash-verified Rust prerequisites"}}

    def save():
        manifest_path.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n")

    def run(command):
        entry = {"argv": [str(a) for a in command], "cwd": str(ROOT)}
        manifest["commands"].append(entry)
        save()
        result = subprocess.run(entry["argv"], cwd=ROOT, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        entry.update(returncode=result.returncode, stdout=result.stdout, stderr=result.stderr)
        save()
        if result.returncode:
            sys.stderr.write(result.stdout + result.stderr)
            raise RuntimeError(f"command failed ({result.returncode}): {entry['argv']}")
        return result.stdout

    def checked(description, condition):
        if not condition:
            raise AssertionError(description)
        manifest["checks"].append(description)

    try:
        save()
        prerequisite, reason = validated_reference(goose)
        manifest["reference_cache"] = {"reused": prerequisite is not None, "refresh_reason": reason}
        if prerequisite is None:
            run([sys.executable, HERE / "run.py", goose])
            prerequisite, reason = validated_reference(goose)
            if prerequisite is None:
                raise RuntimeError(f"fresh reference pipeline is not verifiable: {reason}")
        reference_manifest, reference = prerequisite
        reference_path = HERE / "results" / "manifest.json"
        shutil.copyfile(reference_path, work / "reference-manifest.json")
        manifest["reference"] = {"manifest_path": str(reference_path), "manifest_sha256": sha256(reference_path),
                                 "snapshot": str(work / "reference-manifest.json"),
                                 "executable": str(reference), "executable_sha256": sha256(reference),
                                 "sources": reference_manifest["sources"], "crates": reference_manifest["crates"]}
        manifest["sources"] = generation_sources()
        manifest["compiler"] = {"path": str(goose), "sha256": sha256(goose), "version": run([goose, "version"])}
        shutil.copyfile(HERE / "generated_models.goose", work / "models.goose")
        export = work / "export.goose"
        export.write_text(f'import goose_wire from "{ROOT / "goose_wire"}";\nimport .models;\n')
        types = work / "types.json"
        types.write_text(run([goose, "describe-types", export, "--type", "generated_interop::Record",
                              "--type", "generated_interop::Event.."]))
        policy = HERE / "generated_goose_wire.json"
        facade = work / "codecs.goose"
        arguments = [types, policy, facade, "models", ROOT / "goose_wire", goose]
        run([goose, ROOT / "derive" / "main.goose", "--", *arguments])
        run([goose, ROOT / "derive" / "main.goose", "--", "--check", *arguments])
        generation_text = run([goose, ROOT / "derive" / "main.goose", "--", "--manifest", facade])
        (work / "generation-manifest.json").write_text(generation_text)
        generation = json.loads(generation_text)
        source = Path(run([goose, ROOT / "derive" / "main.goose", "--", "--source", facade]).strip()).resolve(strict=True)
        manifest["generation"] = {"manifest": generation, "types_sha256": sha256(types),
                                  "manifest_sha256": sha256(work / "generation-manifest.json"),
                                  "facade": str(facade), "facade_sha256": sha256(facade),
                                  "source": str(source), "source_sha256": sha256(source)}
        roots = {r["type"]: r for r in generation["roots"]}
        replacements = {}
        for label, spelling in (("RECORD", "generated_interop::Record"), ("EVENT", "generated_interop::Event..")):
            root = roots[spelling]
            checked(f"{spelling}: actual generated typed encode/decode roots", root["serialize"] and root["deserialize"])
            for operation in ("encode", "decode", "descriptor"):
                symbol = root[operation]
                if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", symbol) is None:
                    raise ValueError(f"invalid generated symbol: {symbol}")
                replacements[f"@{operation.upper()}_{label}@"] = symbol
        text = (HERE / "generated_check.goose.in").read_text()
        for token, symbol in replacements.items():
            text = text.replace(token, symbol)
        checked("all harness symbols come from the validated generation manifest", "@" not in text)
        check = work / "check.goose"
        check.write_text(f'import goose_wire from "{ROOT / "goose_wire"}";\n' + text)
        run([goose, "build", check])
        native = work / "check"
        manifest["executable"] = {"path": str(native), "sha256": sha256(native), "harness_sha256": sha256(check)}
        directories = {kind: work / kind for kind in ("application", "decoded")}
        for directory in directories.values():
            directory.mkdir()
            # The existing Rust executable intentionally has one complete-fixture
            # check interface. Seed nonselected files from the verified Rust run,
            # then replace (never retain) every selected generated fixture.
            for fixture in reference_manifest["fixtures"]:
                shutil.copyfile(Path(fixture["files"]["rust"]["path"]), directory / fixture["file"])
        selected = [f for f in reference_manifest["fixtures"] if f["name"] in NAMES]
        checked("exactly 25 concrete generated cross-language fixtures selected", len(selected) == 25)
        counts = {}
        for fixture in selected:
            rust = Path(fixture["files"]["rust"]["path"])
            outputs = {kind: directory / fixture["file"] for kind, directory in directories.items()}
            for path in outputs.values():
                path.unlink()
            run([native, fixture["name"], fixture["format"], fixture["profile"], rust,
                 outputs["application"], outputs["decoded"]])
            files = {"rust": {"path": str(rust), "sha256": sha256(rust), "bytes": rust.stat().st_size}}
            for kind, path in outputs.items():
                checked(f"{fixture['file']}: Rust exact bytes = generated {kind} bytes", path.read_bytes() == rust.read_bytes())
                files[kind] = {"path": str(path), "sha256": sha256(path), "bytes": path.stat().st_size}
            manifest["fixtures"].append({**{k: v for k, v in fixture.items() if k != "files"}, "files": files,
                                         "typed_native_assertions": True})
            key = f'{fixture["format"]}/{fixture["profile"]}'
            counts[key] = counts.get(key, 0) + 1
            save()
        checked("all four formats and both MessagePack profiles have five generated fixtures",
                counts == {f"{fmt}/{profile}": 5 for fmt, profile in PROFILES})
        manifest["fixture_counts"] = counts
        for kind, directory in directories.items():
            run([reference, "check", directory])
            checked(f"pinned Rust typed decode accepts all 25 generated {kind} outputs", True)
        checked("generator/runtime/harness inputs unchanged during run", generation_sources() == manifest["sources"])
        checked("reference inputs unchanged during run", reference_sources() == reference_manifest["sources"])
        checked("compiler unchanged during run", sha256(goose) == manifest["compiler"]["sha256"])
        checked("pinned Rust executable unchanged during run", sha256(reference) == manifest["reference"]["executable_sha256"])
        manifest["status"] = "passed"
        print(f"25 generated typed fixtures checked in both directions; manifest: {manifest_path}")
    except BaseException as error:
        manifest["status"] = "failed"
        manifest["failure"] = str(error)
        raise
    finally:
        manifest["finished_unix"] = int(time.time())
        save()


if __name__ == "__main__":
    main()
