#!/usr/bin/env python3
"""Build the patched native compiler and publish an example typed generation set."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess

import provenance

ROOT = provenance.ROOT


def generation_directory(build):
    return Path(build).resolve() / "acceptance-generation"


def generate_example(goose, build, compiler_commit, run):
    directory = generation_directory(build)
    directory.mkdir(parents=True, exist_ok=True)
    # Model module locations are generator inputs, not observation-log locations.
    model = provenance.required(ROOT / "derive/examples/models.goose")
    policy = provenance.required(ROOT / "derive/examples/goose_wire.json")
    shutil.copyfile(model, directory / "models.goose")
    shutil.copyfile(policy, directory / "goose_wire.json")
    export_entry = directory / "model_export.goose"
    export_entry.write_text(f'import goose_wire from "{ROOT / "goose_wire"}";\nimport .models;\n')
    types = directory / "types.json"
    policy_data = json.loads(policy.read_text())
    export = [goose, "describe-types", export_entry, "--schema", "goose.describe-types/1", "--offline"]
    for name in policy_data["types"]:
        export += ["--type", name]
    export += ["--type", "derive_fixture::PathCase", "--callable", "derive_fixture::container_default",
               "--callable", "derive_fixture::borrowed_length"]
    temporary_types = directory / "types.json.pending"
    with temporary_types.open("wb") as stream:
        run(export, stdout=stream)
    metadata = json.loads(temporary_types.read_text())
    if metadata.get("schema") != "goose.describe-types/1" or metadata.get("compiler_commit") != compiler_commit:
        raise provenance.PrerequisiteError("native describe-types exporter returned an incompatible schema or compiler revision")
    temporary_types.replace(types)
    facade = directory / "codecs.goose"
    run([goose, ROOT / "derive/main.goose", "--", types, directory / "goose_wire.json", facade, "models", ROOT / "goose_wire", goose])
    return provenance.generated(goose, facade, types)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-dir", type=Path, default=ROOT / "compiler/build/reproducible")
    parser.add_argument("--out", type=Path, default=ROOT / "artifacts/native-build")
    parser.add_argument("--jobs", type=int, default=1, help="compiler build parallelism (default: 1)")
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    build, out = args.build_dir.resolve(), args.out.resolve()
    commands = []

    def run(command, *, env=None, stdout=None):
        command = [str(item) for item in command]
        print(json.dumps(command), flush=True)
        record = {"argv": command, "cwd": str(ROOT),
                  "environment": {"GOOSE_RUNTIME": env["GOOSE_RUNTIME"]} if env else {}}
        commands.append(record)
        result = subprocess.run(command, cwd=ROOT, check=False, env=env, stdout=stdout)
        record["returncode"] = result.returncode
        result.check_returncode()
        return result

    try:
        # Fail before building if any corpus, lock, distribution, dependency or
        # tool prerequisite is missing or differs from its observed source pin.
        initial = provenance.inputs()
        compiler = ROOT / "compiler"
        for name in ("CMakeLists.txt", "src/describe_types.h", "cmake/version.cmake"):
            provenance.required(compiler / name)
        bootstrap = provenance.required(ROOT / initial["original_distribution"]["path"] / "goose")
        environment = dict(os.environ, GOOSE_RUNTIME=str(compiler / "src/runtime"))
        inline = compiler / "src/runtime_inline.h"
        # Never embed a stale runtime header after applying local runtime patches.
        run([bootstrap, "--gen-runtime-header"], env=environment)
        expected_header = provenance.sha256(inline)
        configured_source = provenance.repository(compiler)["sha256"]
        run(["cmake", "--fresh", "-G", "Ninja", "-S", compiler, "-B", build,
             "-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_EXPORT_COMPILE_COMMANDS=ON",
             f"-DCMAKE_C_COMPILER={initial['toolchain']['cc']['path']}",
             f"-DCMAKE_CXX_COMPILER={initial['toolchain']['c++']['path']}"])
        run(["cmake", "--build", build, "--config", "Release", "--target", "goose", "--parallel", args.jobs])
        goose = provenance.required(build / "goose")
        run([goose, "--gen-runtime-header"], env=environment)
        if provenance.sha256(inline) != expected_header:
            # The patched compiler is authoritative if its header generator
            # differs from the supplied distribution's implementation.
            configured_source = provenance.repository(compiler)["sha256"]
            run(["cmake", "--build", build, "--config", "Release", "--target", "goose", "--parallel", args.jobs])
            final_header = provenance.sha256(inline)
            run([goose, "--gen-runtime-header"], env=environment)
            if provenance.sha256(inline) != final_header:
                raise provenance.PrerequisiteError("runtime header regeneration is not stable")
        if provenance.repository(compiler)["sha256"] != configured_source:
            raise provenance.PrerequisiteError("compiler sources changed during the build; invoke again after source edits finish")
        out.mkdir(parents=True, exist_ok=True)
        generation = generate_example(goose, build, initial["compiler"]["head"], run)
        observed = out / "generation-observations"
        observed.mkdir(parents=True, exist_ok=True)
        generation_files = {
            "models.goose": Path(generation["facade"]).parent / "models.goose",
            "goose_wire.json": Path(generation["facade"]).parent / "goose_wire.json",
            "model_export.goose": Path(generation["facade"]).parent / "model_export.goose",
            "types.json": Path(generation["types"]["path"]),
            "facade.goose": Path(generation["facade"]),
            "generated.goose": Path(generation["source"]),
            "manifest.json": Path(generation["source"]).parent / "manifest.json"}
        generation_observations = {}
        for name, source in generation_files.items():
            destination = observed / name
            shutil.copyfile(provenance.required(source), destination)
            generation_observations[name] = provenance.file_record(destination)
        probe_path = out / "build-probe.json"
        with probe_path.open("wb") as stream:
            run([goose, ROOT / "tools/build_probe.goose"], stdout=stream)
        probe = json.loads(probe_path.read_text())
        runtime_source = out / "runtime.c"
        run([goose, "--emit-runtime", runtime_source])
        compile_commands_path = provenance.required(build / "compile_commands.json")
        compile_commands = json.loads(compile_commands_path.read_text())
        final = provenance.inputs()
        if any(final[key] != initial[key] for key in ("libraries", "locks", "source_repositories", "dependency_locks", "python", "toolchain", "build_sources", "source_attribution")) or final["compiler"]["sha256"] != configured_source:
            raise provenance.PrerequisiteError("build inputs changed during generation; rebuild after edits finish")
        final.update({"commands": commands, "build_type": "Release",
                      "compiler_binary": {"path": str(goose), "sha256": provenance.sha256(goose),
                                          "version": provenance.capture([goose, "version"]).decode().strip()},
                      "runtime_inline_sha256": provenance.sha256(inline), "generation": generation,
                      "cmake_cache": provenance.required(build / "CMakeCache.txt").read_text(),
                      "compile_commands": compile_commands, "compile_commands_file": provenance.file_record(compile_commands_path),
                      "native_probe": {"report": provenance.file_record(probe_path), "observed": probe},
                      "runtime_emission": provenance.file_record(runtime_source),
                      "generation_observations": generation_observations,
                      "build_products": provenance.inventory(build, [p.relative_to(build).as_posix() for p in build.rglob("*")
                                         if p.is_file() and (p.suffix in {".a", ".so"} or p.name in {"CMakeCache.txt", "goose"})])})
        manifests = provenance.package_manifests(final, Path(generation["facade"]).parent / "goose_wire.json", probe, compile_commands)
        final["manifests"] = {}
        for name, manifest in manifests.items():
            path = out / (name + ".manifest.json")
            provenance.save(path, manifest)
            final["manifests"][name] = provenance.file_record(path)
        provenance.save(out / "provenance.json", final)
        provenance.save(out / "libraries.manifest.json", final["libraries"])
        provenance.save(out / "types.manifest.json", generation["types"])
        provenance.save(out / "generation.manifest.json", generation)
        print(f"Native build and generation provenance: {out / 'provenance.json'}", flush=True)
    except (provenance.PrerequisiteError, OSError, subprocess.CalledProcessError, json.JSONDecodeError) as error:
        parser.exit(1, f"native-build: {error}\n")


if __name__ == "__main__":
    main()
