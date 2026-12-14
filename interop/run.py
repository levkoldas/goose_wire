#!/usr/bin/env python3
"""Build both implementations and retain commands, hashes and checked fixtures."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parent.parent
HERE = ROOT / "interop"


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    if len(sys.argv) not in (2, 3):
        raise SystemExit("usage: python3 interop/run.py /path/to/goose [output-directory]")
    goose = Path(sys.argv[1]).resolve(strict=True)
    out = Path(sys.argv[2]).resolve() if len(sys.argv) == 3 else HERE / "results"
    out.mkdir(parents=True, exist_ok=True)
    manifest_path = out / "manifest.json"
    manifest = {
        "status": "running", "commands": [], "checks": [], "fixtures": [],
        "configuration": json.loads((HERE / "configuration.json").read_text()),
        "sources": {}, "started_unix": int(time.time()),
    }

    def save():
        manifest_path.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n")

    def run(command):
        command = [str(arg) for arg in command]
        entry = {"argv": command, "cwd": str(ROOT)}
        manifest["commands"].append(entry)
        save()
        result = subprocess.run(command, cwd=ROOT, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        entry.update(returncode=result.returncode, stdout=result.stdout, stderr=result.stderr)
        save()
        if result.returncode:
            sys.stderr.write(result.stdout + result.stderr)
            raise RuntimeError(f"command failed ({result.returncode}): {command}")
        return result.stdout

    def checked(description, condition):
        if not condition:
            raise AssertionError(description)
        manifest["checks"].append(description)

    try:
        if not (HERE / "Cargo.lock").is_file():
            raise RuntimeError("missing interop/Cargo.lock: parent must run cargo generate-lockfile --manifest-path interop/Cargo.toml")
        for source in sorted(HERE.glob("*")):
            if source.is_file() and source.suffix in (".rs", ".goose", ".py", ".json", ".toml", ".lock"):
                manifest["sources"][str(source.relative_to(ROOT))] = sha256(source)
        for source in sorted((ROOT / "goose_wire").glob("*.goose")):
            manifest["sources"][str(source.relative_to(ROOT))] = sha256(source)
        manifest["compiler"] = {"path": str(goose), "sha256": sha256(goose), "version": run([goose, "version"])}
        manifest["rustc"] = run(["rustc", "--version"])
        manifest["cargo"] = run(["cargo", "--version"])
        metadata = json.loads(run(["cargo", "metadata", "--locked", "--format-version", "1", "--manifest-path", HERE / "Cargo.toml"]))
        manifest["crates"] = [{"name": p["name"], "version": p["version"], "source": p["source"]} for p in metadata["packages"]]
        run(["cargo", "build", "--locked", "--release", "--manifest-path", HERE / "Cargo.toml", "--target-dir", out / "target"])
        run([goose, "build", HERE / "native.goose"])
        native = HERE / "native"
        reference = out / "target" / "release" / "interop-reference"
        manifest["executables"] = {"native_sha256": sha256(native), "reference_sha256": sha256(reference)}
        dirs = {name: out / name for name in ("rust", "goose", "parsed")}
        for directory in dirs.values():
            directory.mkdir(exist_ok=True)
        run([reference, "emit", dirs["rust"]])
        fixtures = json.loads((dirs["rust"] / "index.json").read_text())
        manifest["fixture_counts"] = {}
        for fixture in fixtures:
            profile = f'{fixture["format"]}/{fixture["profile"]}'
            manifest["fixture_counts"][profile] = manifest["fixture_counts"].get(profile, 0) + 1
        checked("declared fixture profile counts",
                manifest["fixture_counts"] == manifest["configuration"]["expected_fixture_counts"])
        for fixture in fixtures:
            filename = fixture["file"]
            paths = {name: directory / filename for name, directory in dirs.items()}
            # Unlink only outputs owned by this fixture so a failed invocation cannot
            # accidentally consume stale output from a previous run.
            for name in ("goose", "parsed"):
                paths[name].unlink(missing_ok=True)
            run([native, fixture["name"], fixture["format"], fixture["profile"], paths["rust"], paths["goose"], paths["parsed"]])
            entry = dict(fixture, files={name: {"path": str(path), "sha256": sha256(path), "bytes": path.stat().st_size} for name, path in paths.items()})
            manifest["fixtures"].append(entry)
            if fixture["equality"] == "exact-bytes":
                checked(f"Rust -> Goose own exact bytes: {filename}", paths["rust"].read_bytes() == paths["goose"].read_bytes())
                checked(f"Rust -> Goose parse/write exact bytes: {filename}", paths["rust"].read_bytes() == paths["parsed"].read_bytes())
        # The independent Rust decoder checks original, independently Goose-encoded,
        # and Goose-parsed/re-emitted files against the declared typed values.
        # This includes bitwise float equality, even when CBOR width or JSON spelling
        # differs. Nullable collisions are observations, not impossible roundtrips.
        for name, directory in dirs.items():
            run([reference, "check", directory])
            checked(f"Rust typed decode of {name} fixtures", True)
        for source, directory in dirs.items():
            for fmt in ("json", "cbor", "msgpack", "msgpack-positional"):
                values = [(directory / f"{name}.{fmt}").read_bytes() for name in ("unit", "none", "some_unit", "nested_none")]
                checked(f"{source}/{fmt}: nullable option/unit collision observed", all(value == values[0] for value in values))
            for fmt in ("msgpack", "msgpack-positional"):
                checked(f"{source}/{fmt}: named unit is an empty array, ordinary unit is nil",
                        (directory / f"named_unit.{fmt}").read_bytes() == b"\x90" and
                        (directory / f"unit.{fmt}").read_bytes() == b"\xc0")
            for fmt in ("json", "cbor", "msgpack", "msgpack-positional", "postcard"):
                checked(f"{source}/{fmt}: tagged options distinct", (directory / f"tag_absent.{fmt}").read_bytes() != (directory / f"tag_present.{fmt}").read_bytes())
                same = (directory / f"bytes.{fmt}").read_bytes() == (directory / f"u8_sequence.{fmt}").read_bytes()
                checked(f"{source}/{fmt}: bytes/u8-sequence mapping", same == (fmt in ("json", "postcard")))
            for name in ("record", "enum_struct"):
                checked(f"{source}/msgpack: {name} named and positional profiles distinct",
                        (directory / f"{name}.msgpack").read_bytes() != (directory / f"{name}.msgpack-positional").read_bytes())
            postcard_options = [(directory / f"{name}.postcard").read_bytes() for name in ("unit", "none", "some_unit", "nested_none")]
            checked(f"{source}/postcard: option/unit distinguishable with descriptors", len(set(postcard_options)) == len(postcard_options))
        manifest["status"] = "passed"
        print(f"{len(fixtures)} cross-language fixtures checked; manifest: {manifest_path}")
    except BaseException as error:
        manifest["status"] = "failed"
        manifest["failure"] = str(error)
        raise
    finally:
        save()


if __name__ == "__main__":
    main()
