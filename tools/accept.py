#!/usr/bin/env python3
"""Run native acceptance and join reviewed, hash-bound requirement evidence.

Exit 0 means every mandatory requirement is resolved, not merely green commands.
Exit 1 means failed prerequisites/commands, changed inputs, or unresolved proof.
Benchmarks are imported only with --benchmark-report; they are never run here.
"""
import argparse
import ctypes
import ctypes.util
import hashlib
import json
import os
from pathlib import Path
import shutil
import shlex
import signal
import subprocess
import sys
import tempfile
import time
from jsonschema import Draft202012Validator

import provenance

ROOT = provenance.ROOT
FINAL_STATUSES = {"implemented-and-passed", "specified-rejection-passed"}
REVIEW_SHARDS = ("reviewed-formats.json", "reviewed-generator-build.json", "reviewed-runtime.json")
COMMAND_BACKED_SOURCE_REVIEWS = {"enum.candidate-cache", "generator.finite-registration"}
SOURCE_REVIEW_REQUIREMENTS = {
    "compiler-export.resolved-graph", "compiler-export.iterative-scc",
    "generator.native", "generator.code-size",
} | COMMAND_BACKED_SOURCE_REVIEWS
TERMINAL_REQUIREMENTS = {"validation.ledger", "validation.format-restrictions", "build.acceptance-report", "build.single-command"}
TERMINAL_STATUS = "terminal-observation-required"
TERMINAL_REASON = "Current-run terminal verification is required."
COVERAGE_OBLIGATIONS = ("behavior", "failure", "interoperability", "format_restrictions")
BENCHMARK_FILENAMES = ("metadata.json", "summary.json", "samples.jsonl", "thresholds.json")
STATIC_COMMAND_IDS = {
    "native-build", "input-provenance-before", "input-provenance-after", "build-conformance",
    "generation-current", "generation-manifest", "generation-source", "generation-final",
    "validation-manifest", "acceptance-guards", "generator-contracts", "plod-generated",
    "generator-behavior-contracts",
    "example:codecs-owned", "json-corpus", "exact-corpus", "fxamacker",
    "numeric-mpfr", "numeric-shortest", "numeric-half", "numeric-limbs",
    "numeric-limbs-sanitized", "process-boundaries", "schema-validator", "schema-runtime-validator",
    "rust-interop", "generated-interop", "mutations", "fuzz-build", "fuzz-consumer",
    "fuzz-guided", "fuzz-sanitizer",
}
SOURCE_DIRS = ("docs", "goose_wire", "derive", "tests", "compiler-conformance", "tools", "examples",
               "integrations/plod", "fuzz", "interop", "bench", "source-attribution", "acceptance", "fixtures/exact")
SOURCE_SUFFIXES = {".goose", ".py", ".sh", ".json", ".jsonl", ".in", ".c", ".h", ".rs",
                   ".go", ".mod", ".sum", ".toml", ".lock", ".cpp", ".hpp", ".md", ".patch"}
SOURCE_NAMES = {"LICENSE", "LICENSE-MIT"}
OUTPUT_PARTS = {".git", "__pycache__", "target", "results", "generated", "verification",
                "_goose_wire_generated", "build", "build-guided", "failures"}


def load(path):
    return json.loads(Path(path).read_text())


def file_record(path):
    path = provenance.required(path).resolve()
    return {"path": str(path), "sha256": provenance.sha256(path), "bytes": path.stat().st_size}


def source_snapshot(output):
    rows = []
    for folder in SOURCE_DIRS:
        for path in sorted((ROOT / folder).rglob("*")):
            relative = path.relative_to(ROOT / folder)
            if (path.is_file() and (path.suffix in SOURCE_SUFFIXES or path.name in SOURCE_NAMES)
                    and not OUTPUT_PARTS.intersection(relative.parts)
                    and not path.resolve().is_relative_to(output)):
                rows.append({"path": path.relative_to(ROOT).as_posix(), "sha256": provenance.sha256(path)})
    for name in ("README.md", "requirements.lock.json", "toolchain.lock.json", "docs/Goose_Serialization_Design_v2.docx"):
        rows.append({"path": name, "sha256": provenance.sha256(ROOT / name)})
    rows.sort(key=lambda row: row["path"])
    return {"sha256": provenance.digest(rows), "files": rows}


def contract_digest(row):
    return provenance.digest({key: row[key] for key in
        ("id", "specification", "expected", "public_entrypoint", "backends", "profile")})


def validate_coverage_bindings(bindings, proof_count):
    if not isinstance(bindings, dict) or set(bindings) != set(COVERAGE_OBLIGATIONS):
        raise ValueError("coverage_bindings must name exactly the four obligations")
    for obligation in COVERAGE_OBLIGATIONS:
        binding = bindings[obligation]
        if not isinstance(binding, dict) or set(binding) != {"applicability", "reason", "proofs"}:
            raise ValueError("coverage binding fields differ: " + obligation)
        if not isinstance(binding["applicability"], str) or binding["applicability"] not in {"required", "not-applicable"}:
            raise ValueError("coverage applicability is invalid: " + obligation)
        if not isinstance(binding["reason"], str) or not binding["reason"].strip():
            raise ValueError("coverage applicability needs an explicit scoped reason: " + obligation)
        indices = binding["proofs"]
        if not isinstance(indices, list) or any(type(index) is not int for index in indices):
            raise ValueError("coverage proof indices must be integers: " + obligation)
        if len(set(indices)) != len(indices) or any(index < 0 or index >= proof_count for index in indices):
            raise ValueError("coverage proof indices are duplicate or out of range: " + obligation)
        if binding["applicability"] == "required" and not indices:
            raise ValueError("required coverage needs concrete proof indices: " + obligation)


def combine_reviews(left, right, requirement):
    if left["status"] not in FINAL_STATUSES or right["status"] not in FINAL_STATUSES or left["status"] != right["status"]:
        raise ValueError("contradictory complete review statuses: " + requirement)
    assertions = {}
    proof_rows = {}
    for proof in left["proof"] + right["proof"]:
        if proof["kind"] == "json":
            key = ("json", proof["command"], proof.get("artifact", "report"), proof["pointer"])
            facts = [(key, provenance.canonical(proof["equals"]))]
        elif proof["kind"] in {"benchmark", "manual"}:
            key = (proof["kind"], proof.get("artifact", proof.get("path")), proof["pointer"])
            facts = [(key, provenance.canonical(proof["equals"]))]
        else:
            citations = proof["sources"] if proof["kind"] == "source-review" else [proof]
            facts = [(("assertion", citation["path"], citation["sha256"], anchor["text"]),
                      provenance.canonical(anchor["occurrences"]))
                     for citation in citations for anchor in citation["anchors"]]
        for key, expected in facts:
            if key in assertions and assertions[key] != expected:
                raise ValueError("contradictory complete proof assertions: " + requirement)
            assertions[key] = expected
        proof_rows.setdefault(provenance.canonical(proof), proof)
    combined = list(proof_rows.values())
    indices = {provenance.canonical(proof): index for index, proof in enumerate(combined)}
    bindings = {}
    for obligation in COVERAGE_OBLIGATIONS:
        declared = [(review, review["coverage_bindings"][obligation]) for review in (left, right)
                    if "coverage_bindings" in review]
        applicability = {binding["applicability"] for _, binding in declared}
        if len(applicability) != 1:
            raise ValueError("contradictory complete coverage applicability: " + requirement + "/" + obligation)
        bindings[obligation] = {
            "applicability": declared[-1][1]["applicability"],
            "reason": "\n".join(binding["reason"] for _, binding in declared),
            "proofs": sorted({indices[provenance.canonical(review["proof"][index])]
                              for review, binding in declared for index in binding["proofs"]})}
    return {**right, "proof": combined, "coverage_bindings": bindings,
            "rationale": left["rationale"] + "\n" + right["rationale"],
            "coverage": {key: left["coverage"][key] + "\n" + right["coverage"][key]
                         for key in COVERAGE_OBLIGATIONS}}


def evidence_mapping(ledger, sources):
    """Merge exactly the three disjoint reviews without losing conflicts."""
    base_path = ROOT / "acceptance/evidence.json"
    mapping = load(base_path)
    records = [file_record(base_path)]
    rows = {row["id"]: row for row in ledger["requirements"]}
    central = {row["id"]: row for row in mapping["requirements"]}
    if len(central) != len(mapping["requirements"]) or set(central) != set(rows):
        raise ValueError("central evidence must contain every ledger ID exactly once")
    proof_schema = load(ROOT / "acceptance/manual.schema.json")
    proof_validator = Draft202012Validator({"$defs": proof_schema["$defs"], "$ref": "#/$defs/proof"})

    def validate(review, row, historical=False):
        if review["contract_sha256"] != contract_digest(row):
            raise ValueError("review contract digest differs: " + row["id"])
        if review["status"] not in FINAL_STATUSES | {"unresolved", "failed", TERMINAL_STATUS}:
            raise ValueError("unknown review status: " + row["id"])
        if not isinstance(review["unproven"], list) or not isinstance(review["proof"], list):
            raise ValueError("review proof/unproven must be arrays: " + row["id"])
        pending = review["status"] == TERMINAL_STATUS
        if pending and (row["id"] not in TERMINAL_REQUIREMENTS or review["unproven"] != [TERMINAL_REASON]):
            raise ValueError("invalid terminal review recipe: " + row["id"])
        if row["id"] in TERMINAL_REQUIREMENTS and review["status"] in FINAL_STATUSES:
            raise ValueError("terminal requirements cannot be pre-approved: " + row["id"])
        if review["status"] in FINAL_STATUSES and review["unproven"]:
            raise ValueError("complete review declares unproven obligations: " + row["id"])
        if review["status"] not in FINAL_STATUSES and not review["unproven"]:
            raise ValueError("incomplete review must explain its unproven obligations: " + row["id"])
        if review["status"] in FINAL_STATUSES or pending:
            if not review.get("rationale") or not review["proof"]:
                raise ValueError("complete review lacks rationale/concrete proof: " + row["id"])
            for obligation in ("behavior", "failure", "interoperability", "format_restrictions"):
                if not isinstance(review["coverage"].get(obligation), str) or not review["coverage"][obligation]:
                    raise ValueError("complete review omits coverage: " + row["id"] + "/" + obligation)
            if not historical or "coverage_bindings" in review:
                validate_coverage_bindings(review.get("coverage_bindings"), len(review["proof"]))
        for proof in review["proof"]:
            error = next(proof_validator.iter_errors(proof), None)
            if error is not None:
                raise ValueError("review proof schema for " + row["id"] + ": " + error.message)
            if proof["kind"] == "source-review" and row["id"] not in SOURCE_REVIEW_REQUIREMENTS:
                raise ValueError("source-only review is not permitted for this behavioral requirement: " + row["id"])
            if proof["kind"] == "terminal" and (
                    not pending or proof["check"] != row["id"] or row["id"] not in TERMINAL_REQUIREMENTS):
                raise ValueError("terminal proof does not match its pending requirement: " + row["id"])
        if pending and sum(proof["kind"] == "terminal" for proof in review["proof"]) != 1:
            raise ValueError("terminal review requires exactly one terminal observation recipe: " + row["id"])

    def current_assertions(review):
        for proof in review["proof"]:
            if proof["kind"] == "assertion":
                citations = [proof]
            elif proof["kind"] == "source-review":
                citations = proof["sources"]
            else:
                continue
            if any(sources.get(citation["path"]) != citation["sha256"] for citation in citations):
                return False
        return True


    seen = set()
    for name in REVIEW_SHARDS:
        path = ROOT / "acceptance" / name
        record = file_record(path)
        shard = load(path)
        if shard["schema"] != "goose.acceptance-evidence/1":
            raise ValueError("unknown review shard schema: " + str(path))
        records.append(record)
        for entry in shard["requirements"]:
            requirement = entry["id"]
            if requirement not in rows or requirement in seen:
                raise ValueError("unknown/duplicate shard requirement: " + requirement)
            seen.add(requirement)
            review = entry["review"]
            validate(review, rows[requirement])
            target = central[requirement]
            previous = target.get("review")
            action = "superseded-incomplete-central-review"
            if previous:
                validate(previous, rows[requirement], historical=True)
                if previous["status"] in FINAL_STATUSES and review["status"] in FINAL_STATUSES:
                    if current_assertions(previous):
                        review = combine_reviews(previous, review, requirement)
                        action = "combined-compatible-complete-reviews"
                    else:
                        action = "superseded-stale-central-source-assertions"
                elif previous["status"] in FINAL_STATUSES:
                    action = "required-shard-disputes-central-completeness"
            target.update(review=review, unproven=review["unproven"],
                          review_mapping={"artifact": record, "id": requirement},
                          central_review_action=action)
    if seen != set(rows):
        raise ValueError("required review shards omit ledger IDs: " + ", ".join(sorted(set(rows) - seen)))
    for record in records:
        relative = Path(record["path"]).relative_to(ROOT).as_posix()
        if sources.get(relative) != record["sha256"]:
            raise ValueError("evidence mapping differs from inventoried inputs: " + relative)
    return mapping, records


def pointer(value, path):
    """RFC6901, plus @field=value to select one uniquely identified array row."""
    if path == "":
        return value
    if not path.startswith("/"):
        raise ValueError("JSON evidence pointer must be empty or start with /")
    for segment in path[1:].split("/"):
        segment = segment.replace("~1", "/").replace("~0", "~")
        if isinstance(value, list) and segment.startswith("@"):
            key, expected = segment[1:].split("=", 1)
            matches = [row for row in value if isinstance(row, dict) and str(row.get(key)) == expected]
            if len(matches) != 1:
                raise ValueError(f"JSON evidence selector is not unique: {segment}")
            value = matches[0]
        else:
            value = value[int(segment)] if isinstance(value, list) else value[segment]
    return value


class Runner:
    def __init__(self, out, timeout):
        self.out = out
        self.timeout = timeout
        self.commands = {}
        self.environment = dict(os.environ)
        self.environment.update(LC_ALL="C", NO_COLOR="1")
        self.environment["PATH"] = str(Path(sys.executable).parent) + os.pathsep + self.environment.get("PATH", os.defpath)
        self.environment["GOOSE_RUNTIME"] = str(ROOT / "compiler/src/runtime")
        self.environment.update(ASAN_OPTIONS="detect_leaks=1", UBSAN_OPTIONS="halt_on_error=1")
        self.environment.pop("GOOSE_FUZZ_COVERAGE", None)

    def run(self, name, argv, *, needs=(), stdin=None, artifacts=()):
        if name in self.commands:
            raise ValueError("duplicate command identity: " + name)
        command = {"id": name, "argv": [str(item) for item in argv], "cwd": str(ROOT),
                   "dependencies": list(needs), "artifacts": {}, "status": "blocked"}
        self.commands[name] = command
        blocked = [item for item in needs if self.commands[item]["status"] != "passed"]
        if blocked:
            command["reason"] = "failed/blocked prerequisites: " + ", ".join(blocked)
            return command
        prefix = self.out / "commands" / f"{len(self.commands):03d}-{hashlib.sha256(name.encode()).hexdigest()[:12]}"
        prefix.parent.mkdir(parents=True, exist_ok=True)
        stdout, stderr = prefix.with_suffix(".stdout"), prefix.with_suffix(".stderr")
        executable = shutil.which(command["argv"][0], path=self.environment["PATH"])
        command.update(environment_sha256=provenance.digest(self.environment),
                       environment={key: self.environment[key] for key in
                                    ("PATH", "LC_ALL", "NO_COLOR", "GOOSE_RUNTIME", "ASAN_OPTIONS", "UBSAN_OPTIONS")},
                       timeout_seconds=self.timeout, status="failed")
        started = time.monotonic_ns()
        try:
            if executable is None:
                raise provenance.PrerequisiteError("executable not found: " + command["argv"][0])
            command["executable"] = file_record(executable)
            if stdin:
                command["stdin"] = file_record(stdin)
            print(json.dumps({"id": name, "argv": command["argv"]}), flush=True)
            with stdout.open("wb") as output, stderr.open("wb") as errors:
                incoming = Path(stdin).open("rb") if stdin else None
                try:
                    process = subprocess.Popen(command["argv"], cwd=ROOT, env=self.environment,
                                               stdin=incoming if incoming else subprocess.DEVNULL,
                                               stdout=output, stderr=errors, start_new_session=True)
                    try:
                        process.wait(timeout=self.timeout)
                    except subprocess.TimeoutExpired:
                        os.killpg(process.pid, signal.SIGKILL)
                        process.wait()
                        command.update(returncode=process.returncode, timeout=True,
                                       failure="command deadline exceeded; own process group killed")
                    except BaseException:
                        if process.poll() is None:
                            os.killpg(process.pid, signal.SIGKILL)
                            process.wait()
                        raise
                    else:
                        command["returncode"] = process.returncode
                finally:
                    if incoming:
                        incoming.close()
            for key, path in artifacts:
                if Path(path).is_file():
                    command["artifacts"][key] = file_record(path)
                elif command["returncode"] == 0:
                    raise provenance.PrerequisiteError("successful command omitted required artifact: " + str(path))
            if command["returncode"] == 0:
                command["status"] = "passed"
        except (OSError, subprocess.TimeoutExpired, provenance.PrerequisiteError) as error:
            command["failure"] = f"{type(error).__name__}: {error}"
        finally:
            command["elapsed_ns"] = time.monotonic_ns() - started
            for label, path in (("stdout", stdout), ("stderr", stderr)):
                if path.is_file():
                    command[label] = file_record(path)
            provenance.save(self.out / "commands.json", list(self.commands.values()))
        return command

    def stdout(self, name):
        return Path(self.commands[name]["stdout"]["path"])


def execution_dependencies(environment):
    tools = {}
    for name in ("bash", "jq", "make", "git"):
        executable = shutil.which(name, path=environment["PATH"])
        if executable is None:
            raise provenance.PrerequisiteError("missing execution dependency: " + name)
        tools[name] = file_record(executable)
    library = ctypes.util.find_library("mpfr")
    if library is None:
        raise provenance.PrerequisiteError("MPFR shared library is unavailable")
    loaded = ctypes.CDLL(library)
    libraries = {}
    for line in Path("/proc/self/maps").read_text().splitlines():
        parts = line.split(maxsplit=5)
        if len(parts) == 6 and parts[5].startswith("/") and ".so" in Path(parts[5]).name:
            path = Path(parts[5]).resolve()
            libraries[str(path)] = file_record(path)
    mpfr = [path for path in libraries if Path(path).name.startswith(Path(loaded._name).name)]
    if len(mpfr) != 1:
        raise provenance.PrerequisiteError("cannot identify one actual mapped MPFR library")
    return {"tools": tools, "shared_libraries": libraries, "mpfr": mpfr[0]}


def benchmark_input_files(directory):
    if directory is None:
        return {}
    return {name: file_record(Path(directory) / name) for name in BENCHMARK_FILENAMES}


def benchmark_identity(files):
    if not files:
        return {}
    if set(files) != set(BENCHMARK_FILENAMES):
        raise ValueError("measured input identity requires all four benchmark files")
    return {name: files[name]["sha256"] for name in BENCHMARK_FILENAMES}


def binding(inputs, sources, compiler, environment, generation, benchmark_files):
    return {"compiler_binary": file_record(compiler), "compiler_source": inputs["compiler"]["local_source_sha256"],
            "locked_inputs_sha256": provenance.digest(inputs),
            "runtime_inline_sha256": provenance.sha256(ROOT / "compiler/src/runtime_inline.h"),
            "execution_dependencies": execution_dependencies(environment),
            "generation": {"facade_sha256": provenance.sha256(generation["facade"]),
                           "source_sha256": provenance.sha256(generation["source"]),
                           "types_sha256": provenance.sha256(generation["types"]["path"]),
                           "policy_sha256": provenance.sha256(Path(generation["facade"]).parent / "goose_wire.json"),
                           "manifest_sha256": provenance.digest(generation["manifest"])},
            "libraries": {key: value["sha256"] for key, value in inputs["libraries"].items()},
            "corpora": {key: value["sha256"] for key, value in inputs["source_repositories"].items()},
            "original_distribution": inputs["original_distribution"]["sha256"],
            "dependency_sha256": provenance.digest({key: inputs[key] for key in
                ("dependency_locks", "python", "toolchain", "locks")}),
            "sources": sources["sha256"], "design": inputs["design"]["sha256"],
            "benchmark_reports": benchmark_identity(benchmark_files)}


def validate_build(build, inputs, compiler):
    if build.get("build_type") != "Release":
        raise provenance.PrerequisiteError("native build provenance does not record a Release build")
    if build.get("compiler_binary", {}).get("sha256") != provenance.sha256(compiler):
        raise provenance.PrerequisiteError("native build compiler hash differs")
    for key, value in inputs.items():
        if build.get(key) != value:
            raise provenance.PrerequisiteError("native build inputs changed: " + key)
    if build.get("runtime_inline_sha256") != provenance.sha256(ROOT / "compiler/src/runtime_inline.h"):
        raise provenance.PrerequisiteError("native build runtime header changed")
    generation = build["generation"]
    for key in ("facade", "source"):
        if provenance.sha256(provenance.required(generation[key])) != generation[key + "_sha256"]:
            raise provenance.PrerequisiteError("native build generation changed: " + key)
    if provenance.sha256(provenance.required(generation["types"]["path"])) != generation["types"]["sha256"]:
        raise provenance.PrerequisiteError("native type export changed")
    for record in build["generation_observations"].values():
        if provenance.sha256(provenance.required(record["path"])) != record["sha256"]:
            raise provenance.PrerequisiteError("native generation observation changed: " + record["path"])
    for product in build["build_products"]["files"]:
        directory = Path(build["compiler_binary"]["path"]).parent
        if provenance.sha256(provenance.required(directory / product["path"])) != product["sha256"]:
            raise provenance.PrerequisiteError("native build product changed: " + product["path"])


def native_sources():
    suites = sorted((ROOT / "goose_wire").glob("*_test.goose")) + sorted((ROOT / "derive").glob("*_test.goose"))
    suites += [ROOT / path for path in ("tests/admission_recovery.goose", "tests/failure_injection.goose",
               "tests/source_failure_matrix.goose", "compiler-conformance/storage_size.goose")]
    suites += sorted(path for path in (ROOT / "examples").rglob("main.goose")
                     if not OUTPUT_PARTS.intersection(path.relative_to(ROOT / "examples").parts))
    return suites, [ROOT / "tests/json_corpus.goose", ROOT / "tests/exact_corpus.goose"]


def integration_sources():
    paths = [path for path in sorted((ROOT / "derive").rglob("*integration.sh"))
             if path.is_file() and not OUTPUT_PARTS.intersection(path.relative_to(ROOT / "derive").parts)]
    return paths + [ROOT / "examples/external_backend/run.sh"]


def required_command_ids():
    suites, drivers = native_sources()
    names = set(STATIC_COMMAND_IDS)
    names.update("compile:" + path.relative_to(ROOT).as_posix() for path in suites + drivers)
    names.update("native:" + path.relative_to(ROOT).as_posix() for path in suites)
    names.update("integration:" + path.relative_to(ROOT).as_posix() for path in integration_sources())
    names.update("conformance:" + name for name in ("describe_types", "ownership", "memory", "token_layout", "validation"))
    return names


def execute_suites(runner, compiler, generation, mpfr, cc, build_path):
    python = sys.executable
    artifacts = runner.out / "artifacts"
    artifacts.mkdir(exist_ok=True)
    binaries = {}
    suites, drivers = native_sources()
    for source in suites + drivers:
        relative = source.relative_to(ROOT).as_posix()
        executable = runner.out / "native" / relative.removesuffix(".goose")
        executable.parent.mkdir(parents=True, exist_ok=True)
        built = "compile:" + relative
        runner.run(built, [compiler, "build", source, "--offline", "--debug", "--stdlib", ROOT / "compiler/stdlib", "-o", executable],
                   artifacts=(("executable", executable),))
        binaries[relative] = (executable, built)
        if source in suites:
            extra = [compiler] if relative == "derive/formatter_test.goose" else []
            runner.run("native:" + relative, [executable, *extra], needs=(built,))

    for name in ("describe_types", "ownership", "memory", "token_layout", "validation"):
        output = artifacts / (name + "-conformance.json")
        arguments = [] if name == "describe_types" else ["--output", output]
        if name in ("memory", "token_layout", "validation"):
            arguments += ["--cc", cc]
        products = () if name == "describe_types" else (("report", output),)
        runner.run("conformance:" + name, [python, ROOT / f"compiler-conformance/{name}_test.py", compiler, *arguments], artifacts=products)
    # bash -x retains the actual nested compiler/generator invocations as well as
    # expected rejection diagnostics; those diagnostics are not runner failures.
    for path in integration_sources():
        relative = path.relative_to(ROOT).as_posix()
        runner.run("integration:" + relative, ["bash", "-x", path, compiler])
    generator_report = artifacts / "generator-contracts.json"
    runner.run("generator-contracts",
               [python, ROOT / "derive/acceptance_contracts.py", compiler, "--output", generator_report],
               artifacts=(("report", generator_report),))
    behavior_report = artifacts / "generator-behavior-contracts.json"
    runner.run("generator-behavior-contracts",
               [python, ROOT / "compiler-conformance/generator_behavior_contracts.py", compiler, "--output", behavior_report],
               artifacts=(("report", behavior_report),))
    plod_output = artifacts / "plod-generated"
    runner.run("plod-generated",
               [python, ROOT / "integrations/plod/run.py", "--goose", compiler, "--out", plod_output],
               artifacts=(("report", plod_output / "manifest.json"),))
    document = (ROOT / "docs/codecs.md").read_text()
    section = document.split("### Helper encoding and owned decoding\n", 1)[1]
    snippet = section.split("```sh\n", 1)[1].split("```", 1)[0]
    script = artifacts / "codecs-owned-example.sh"
    script.write_text("set -euo pipefail\nGOOSE=" + shlex.quote(str(compiler))
                      + "\nOUT=" + shlex.quote(str(Path(generation["facade"]).parent))
                      + "\nBUILD=" + shlex.quote(str(Path(build_path).parent)) + "\n" + snippet)
    runner.run("example:codecs-owned", ["bash", "-x", script],
               artifacts=(("script", script), ("source", Path(generation["facade"]).parent / "use.goose")))
    for name, source, script in (("json-corpus", "tests/json_corpus.goose", "tests/json_corpus.py"),
                                 ("exact-corpus", "tests/exact_corpus.goose", "tests/exact_corpus.py"),
                                 ("fxamacker", "tests/exact_corpus.goose", "interop/fxamacker/run.py")):
        executable, built = binaries[source]
        output = artifacts / (name + ".json")
        runner.run(name, [python, ROOT / script, "--driver", executable, "--output", output],
                   needs=(built,), artifacts=(("report", output),))
    number, number_build = binaries["goose_wire/number_test.goose"]
    runner.run("numeric-mpfr", [python, ROOT / "tests/numeric_oracle.py", "--mpfr", mpfr,
                               "--command", number, "--oracle"], needs=(number_build,))
    runner.run("numeric-shortest", [python, ROOT / "tests/numeric_shortest_oracle.py", "--command", number, "--format-oracle"], needs=(number_build,))
    for name, script in (("numeric-half", "tests/half_oracle.py"), ("numeric-limbs", "tests/limb_oracle.py"),
                         ("process-boundaries", "tests/process_boundaries.py")):
        output = artifacts / (name + ".json")
        arguments = [compiler, "--cc", cc] if name == "process-boundaries" else ["--goose", compiler]
        runner.run(name, [python, ROOT / script, *arguments, "--output", output], artifacts=(("report", output),))
    sanitized_limbs = artifacts / "limb-oracle-sanitized.json"
    runner.run("numeric-limbs-sanitized",
               [python, ROOT / "tests/limb_oracle.py", "--goose", compiler, "--sanitize",
                "--cc", "clang", "--output", sanitized_limbs],
               artifacts=(("report", sanitized_limbs),))
    schema = "native:goose_wire/schema_test.goose"
    schema_output = runner.stdout(schema) if runner.commands[schema].get("stdout") else None
    runner.run("schema-validator", [python, ROOT / "tests/schema_validate.py", "--suite", ROOT / "fixtures/json-schema-suite"],
               needs=(schema,), stdin=schema_output)
    runtime_schema = "native:goose_wire/schema_runtime_test.goose"
    runtime_output = runner.stdout(runtime_schema) if runner.commands[runtime_schema].get("stdout") else None
    runner.run("schema-runtime-validator", [python, ROOT / "tests/schema_runtime_validate.py"],
               needs=(runtime_schema, "schema-validator"), stdin=runtime_output)
    # The generated runner validates interop/results itself and uses that exact
    # fixed reference cache. Refresh it in this invocation rather than trusting a
    # historical success, then retain the generated-specific 25-fixture report.
    reference = ROOT / "interop/results/manifest.json"
    runner.run("rust-interop", [python, ROOT / "interop/run.py", compiler], artifacts=(("report", reference),))
    generated = artifacts / "generated-interop"
    runner.run("generated-interop", [python, ROOT / "interop/generated_run.py", compiler, generated],
               needs=("rust-interop",), artifacts=(("report", generated / "manifest.json"),))
    mutations = artifacts / "mutations.json"
    runner.run("mutations", [python, ROOT / "tests/mutations.py", "--goose", compiler, "--report", mutations], artifacts=(("report", mutations),))
    fuzz_build = artifacts / "fuzz-native"
    runner.run("fuzz-build", [python, ROOT / "fuzz/build.py", "--goose", compiler, "--cc", "clang", "--coverage", "--out", fuzz_build],
               artifacts=(("provenance", fuzz_build / "provenance.json"), ("executable", fuzz_build / "fuzz")))
    runner.run("fuzz-consumer", [python, ROOT / "fuzz/check.py", "--exe", fuzz_build / "fuzz", "--cc", "clang"], needs=("fuzz-build",))
    for name, count, options in (("fuzz-guided", 256, ["--guided"]), ("fuzz-sanitizer", 1000, [])):
        report = artifacts / (name + ".json")
        runner.run(name, [python, ROOT / "fuzz/run.py", "--exe", fuzz_build / "fuzz", *options,
                         "--cases", str(count), "--property-cases", "8", "--seed", "20261115",
                         "--failures", artifacts / (name + "-failures"), "--report", report],
                   needs=("fuzz-build", "fuzz-consumer"), artifacts=(("report", report),))
    guards = artifacts / "acceptance-guards.json"
    runner.run("acceptance-guards", [python, ROOT / "tools/acceptance_test.py", compiler, "--output", guards],
               artifacts=(("report", guards),))


def check_proof(proof, runner, sources, current, manual_records, benchmark, requirement):
    if proof["kind"] == "terminal":
        if requirement not in TERMINAL_REQUIREMENTS or proof["check"] != requirement:
            raise ValueError("terminal observation belongs to another requirement")
        return {**proof, "status": TERMINAL_STATUS}
    if proof["kind"] == "source-review":
        if requirement not in SOURCE_REVIEW_REQUIREMENTS:
            raise ValueError("source-only review cannot establish this behavioral requirement")
        observed = []
        for citation in proof["sources"]:
            raw = (ROOT / citation["path"]).read_bytes()
            actual = hashlib.sha256(raw).hexdigest()
            if sources.get(citation["path"]) != citation["sha256"] or actual != citation["sha256"]:
                raise ValueError("control-flow review source changed: " + citation["path"])
            text = raw.decode("utf-8")
            lines = text.splitlines()
            start, end = citation["lines"]
            if not 1 <= start <= end <= len(lines):
                raise ValueError("control-flow review source range is invalid: " + citation["path"])
            excerpt = "\n".join(lines[start - 1:end])
            for anchor in citation["anchors"]:
                if anchor["text"] not in excerpt or text.count(anchor["text"]) != anchor["occurrences"]:
                    raise ValueError("control-flow review anchor differs: " + citation["path"])
            observed.append({**citation, "observed_sha256": actual,
                             "excerpt_sha256": hashlib.sha256(excerpt.encode()).hexdigest()})
        return {**proof, "sources": observed, "input_id": provenance.digest(current),
                "method": "Manual control-flow review; no command execution is inferred."}
    if proof["kind"] in {"manual", "benchmark"}:
        if proof["kind"] == "manual":
            path = str(Path(proof["path"]).resolve())
            record = manual_records[path]
            document = load(path)
            if document["input_id"] != provenance.digest(current):
                raise ValueError("manual artifact input identity differs")
            segments = proof["pointer"].split("/")
            if len(segments) < 4 or segments[1] != "observations":
                raise ValueError("manual proof must select a specific cited observation")
            observation = pointer(document, "/observations/" + segments[2])
            if observation["requirement"] != requirement:
                raise ValueError("manual observation belongs to another requirement")
        else:
            if benchmark["status"] != "imported-not-row-approval":
                raise ValueError("benchmark evidence was not imported and validated")
            record = benchmark["files"][proof["artifact"]]
            document = load(record["path"])
        if provenance.sha256(record["path"]) != record["sha256"]:
            raise ValueError("reviewed artifact changed: " + record["path"])
        observed = pointer(document, proof["pointer"])
        if type(observed) is not type(proof["equals"]) or observed != proof["equals"]:
            raise ValueError("reviewed artifact assertion mismatch: " + proof["pointer"])
        return {**proof, "report": record, "observed": observed}
    command = runner.commands[proof["command"]]
    if command["status"] != "passed":
        raise ValueError("evidence command did not pass: " + command["id"])
    if proof["kind"] == "assertion":
        source = proof["path"]
        if sources.get(source) != proof["sha256"]:
            raise ValueError("reviewed assertion source changed: " + source)
        raw = (ROOT / source).read_bytes()
        if hashlib.sha256(raw).hexdigest() != proof["sha256"]:
            raise ValueError("reviewed assertion source changed after inventory: " + source)
        text = raw.decode("utf-8")
        for anchor in proof["anchors"]:
            if text.count(anchor["text"]) != anchor["occurrences"]:
                raise ValueError("reviewed assertion anchor differs: " + source)
        if not proof.get("execution_reason") or not proof["anchors"]:
            raise ValueError("assertion needs concrete anchors and execution justification")
        return {"kind": "assertion", "command": command["id"], "path": source,
                "sha256": proof["sha256"], "anchors": proof["anchors"], "execution_reason": proof["execution_reason"]}
    if proof["kind"] == "json":
        record = command["artifacts"][proof.get("artifact", "report")]
        if provenance.sha256(record["path"]) != record["sha256"]:
            raise ValueError("observed report changed: " + record["path"])
        observed = pointer(load(record["path"]), proof["pointer"])
        if type(observed) is not type(proof["equals"]) or observed != proof["equals"]:
            raise ValueError("JSON assertion mismatch: " + proof["pointer"])
        return {**proof, "report": record, "observed": observed}
    raise ValueError("unknown evidence kind: " + proof["kind"])


def join_requirements(ledger, mapping, runner, current, sources, manual, benchmark):
    if mapping["schema"] != "goose.acceptance-evidence/1" or ledger["specification"]["sha256"] != current["design"]:
        raise ValueError("evidence schema or normative ledger design identity differs")
    rows = ledger["requirements"]
    if not rows or any(row.get("required") is not True for row in rows):
        raise ValueError("the normative requirement ledger must be nonempty and every row mandatory")
    ids = [row["id"] for row in rows]
    if len(set(ids)) != len(ids) or ledger["requirement_count"] != len(rows):
        raise ValueError("requirements ledger identities/count are inconsistent")
    mapped = {row["id"]: row for row in mapping["requirements"]}
    if len(mapped) != len(mapping["requirements"]) or set(mapped) != set(ids):
        raise ValueError("evidence mapping must name every ledger row exactly once")
    reviews = {}
    manual_records = {str(path.resolve()): file_record(path) for path in manual}
    for path in manual:
        artifact = load(path)
        error = next(Draft202012Validator(load(ROOT / "acceptance/manual.schema.json")).iter_errors(artifact), None)
        if error is not None:
            raise ValueError("manual evidence schema: " + error.message)
        for observation in artifact.get("observations", []):
            if observation["requirement"] not in mapped:
                raise ValueError("manual observation names an unknown requirement")
            for citation in observation["sources"]:
                if sources.get(citation["path"]) != citation["sha256"]:
                    raise ValueError("manual observation source changed: " + citation["path"])
                start, end = citation["lines"]
                if not 1 <= start <= end <= len((ROOT / citation["path"]).read_text().splitlines()):
                    raise ValueError("manual observation source range is invalid")
        if artifact["input_id"] != provenance.digest(current):
            raise ValueError("manual evidence is not bound to current acceptance inputs: " + str(path))
        if not artifact.get("reviewer"):
            raise ValueError("manual evidence must identify its reviewer")
        for review in artifact["requirements"]:
            if review["id"] in reviews or review["id"] not in mapped:
                raise ValueError("duplicate or unknown manual requirement: " + review["id"])
            reviews[review["id"]] = (review, file_record(path), artifact["reviewer"])
    results = []
    for row in rows:
        candidate = mapped[row["id"]]
        manual_review = reviews.get(row["id"])
        review = manual_review[0] if manual_review else candidate.get("review")
        result = {"id": row["id"], "required": row["required"], "expected": row["expected"],
                  "public_entrypoint": row["public_entrypoint"], "backends": row["backends"], "profile": row["profile"],
                  "status": "unresolved", "evidence": [], "unproven": candidate.get("unproven", [])}
        result["candidate_mapping"] = {"path": "acceptance/evidence.json", "id": row["id"],
                                       "candidate_count": len(candidate.get("candidates", []))}
        result.update(module=row["module"], specification=row["specification"], fixture_candidates=row["fixtures"])
        result["contract_sha256"] = contract_digest(row)
        if "review_mapping" in candidate:
            result.update(review_mapping=candidate["review_mapping"],
                          central_review_action=candidate["central_review_action"])
        if not review:
            result["reason"] = "No complete reviewed assertion/manual-artifact mapping; suite membership is only a candidate."
        else:
            try:
                result["unproven"] = review["unproven"]
                if review["contract_sha256"] != contract_digest(row):
                    raise ValueError("reviewed requirement contract changed")
                if review["status"] in FINAL_STATUSES | {TERMINAL_STATUS}:
                    validate_coverage_bindings(review.get("coverage_bindings"), len(review["proof"]))
                terminal = row["id"] in TERMINAL_REQUIREMENTS
                if terminal and (review["status"] != TERMINAL_STATUS or review["unproven"] != [TERMINAL_REASON]
                                 or sum(proof["kind"] == "terminal" and proof["check"] == row["id"]
                                        for proof in review["proof"]) != 1):
                    raise ValueError("terminal requirement needs a pending current-run observation recipe")
                if not terminal and any(proof["kind"] == "terminal" for proof in review["proof"]):
                    raise ValueError("terminal observations cannot replace ordinary behavioral evidence")
                if (row["id"] in COMMAND_BACKED_SOURCE_REVIEWS
                        and any(proof["kind"] == "source-review" for proof in review["proof"])):
                    if not any(proof["kind"] in {"assertion", "json"} for proof in review["proof"]):
                        raise ValueError("source-review requires concrete command-observed assertions")
                for proof in review["proof"]:
                    result["evidence"].append(check_proof(proof, runner, sources, current, manual_records, benchmark, row["id"]))
                if not terminal and (review["status"] not in FINAL_STATUSES or review["unproven"]):
                    raise ValueError("review identifies incomplete or unsuccessful proof")
                if row["id"].startswith("performance.") and benchmark["status"] != "imported-not-row-approval":
                    raise ValueError("required performance proof needs an explicitly supplied, current full benchmark report")
                for obligation in ("behavior", "failure", "interoperability", "format_restrictions"):
                    if not review["coverage"].get(obligation):
                        raise ValueError("review omits obligation: " + obligation)
                if not review.get("rationale") or not review["proof"]:
                    raise ValueError("review needs rationale and concrete observed proof")
                result.update(status=TERMINAL_STATUS if terminal else review["status"],
                              coverage=review["coverage"], coverage_bindings=review["coverage_bindings"], rationale=review["rationale"],
                              unproven=[TERMINAL_REASON] if terminal else [])
                if manual_review:
                    result["manual_artifact"], result["reviewer"] = manual_review[1:]
            except (KeyError, IndexError, ValueError, TypeError, OSError, json.JSONDecodeError) as error:
                result["reason"] = str(error)
                failed = [proof["command"] for proof in review.get("proof", [])
                          if proof.get("command") in runner.commands and runner.commands[proof["command"]]["status"] == "failed"]
                if failed:
                    result.update(status="failed", failed_evidence_commands=failed)
        results.append(result)
    for record in manual_records.values():
        if provenance.sha256(record["path"]) != record["sha256"]:
            raise ValueError("manual evidence changed while joining requirements: " + record["path"])
    return results


def result_metadata_errors(ledger, results):
    rows = ledger["requirements"]
    expected = {row["id"]: row for row in rows}
    actual = {row["id"]: row for row in results}
    errors = []
    if (not rows or len(expected) != len(rows) or ledger["requirement_count"] != len(rows)
            or len(actual) != len(results) or set(actual) != set(expected)):
        errors.append("mandatory ledger/result identities or counts differ")
    if not TERMINAL_REQUIREMENTS.issubset(expected):
        errors.append("mandatory terminal contracts are missing")
    fields = ("id", "required", "expected", "public_entrypoint", "module", "specification", "backends", "profile")
    for identity, row in expected.items():
        if row.get("required") is not True:
            errors.append("nonmandatory ledger row: " + identity)
        if (any(not row.get(key) for key in ("expected", "public_entrypoint", "module", "backends", "profile", "fixtures"))):
            errors.append("ledger row lacks public/module/backend/profile/fixture contract: " + identity)
        result = actual.get(identity)
        if result is None:
            continue
        differing = [key for key in fields if result.get(key) != row[key]]
        if (differing or result.get("fixture_candidates") != row["fixtures"]
                or result.get("contract_sha256") != contract_digest(row)):
            errors.append("result contract metadata differs: " + identity)
        if result["status"] in FINAL_STATUSES | {TERMINAL_STATUS}:
            if not result.get("rationale") or not result.get("evidence"):
                errors.append("resolved/pending row lacks concrete reviewed evidence: " + identity)
            if any(not result.get("coverage", {}).get(key) for key in
                   ("behavior", "failure", "interoperability", "format_restrictions")):
                errors.append("resolved/pending row lacks reviewed obligation coverage: " + identity)
            try:
                validate_coverage_bindings(result.get("coverage_bindings"), len(result.get("evidence", [])))
            except ValueError as error:
                errors.append("typed coverage differs: " + identity + ": " + str(error))
        if result["status"] in FINAL_STATUSES and result.get("unproven") != []:
            errors.append("resolved row retains unproven obligations: " + identity)
    return errors


def coverage_observations(results, input_id):
    rows, errors = [], []
    for result in results:
        entry = {"id": result["id"], "status": result["status"], "backends": result.get("backends"),
                 "profile": result.get("profile"), "obligations": {}}
        rows.append(entry)
        try:
            if result["status"] not in FINAL_STATUSES | {TERMINAL_STATUS}:
                raise ValueError("requirement remains unresolved or failed")
            validate_coverage_bindings(result.get("coverage_bindings"), len(result["evidence"]))
            for obligation in COVERAGE_OBLIGATIONS:
                binding = result["coverage_bindings"][obligation]
                observations = []
                for index in binding["proofs"]:
                    proof = result["evidence"][index]
                    observed = {"index": index, "kind": proof["kind"]}
                    if proof["kind"] in {"assertion", "json"}:
                        observed.update(method="current-command", command=proof["command"])
                        if proof["kind"] == "assertion":
                            observed.update(source=proof["path"], source_sha256=proof["sha256"], anchors=proof["anchors"])
                        else:
                            observed.update(report=proof["report"], pointer=proof["pointer"], value=proof["observed"])
                    elif proof["kind"] in {"manual", "benchmark"}:
                        observed.update(method="current-manual-artifact" if proof["kind"] == "manual" else "imported-measurement",
                                        report=proof["report"], pointer=proof["pointer"], value=proof["observed"])
                    elif proof["kind"] == "source-review":
                        observed.update(method="manual-control-flow-not-command-execution", reviewer=proof["reviewer"],
                            sources=[{"path": source["path"], "sha256": source["observed_sha256"]}
                                     for source in proof["sources"]])
                    elif proof["kind"] == "terminal":
                        if result["id"] not in TERMINAL_REQUIREMENTS or proof["check"] != result["id"]:
                            raise ValueError("terminal proof does not establish this row")
                        if result["status"] == TERMINAL_STATUS:
                            observed.update(method="pending-terminal-construction", check=proof["check"], input_id=input_id)
                        elif proof.get("input_id") == input_id and "basis" in proof:
                            observed.update(method="constructed-terminal-observation", check=proof["check"],
                                            input_id=input_id, basis=proof["basis"])
                        else:
                            raise ValueError("terminal proof does not bind current construction")
                    else:
                        raise ValueError("unknown coverage proof kind: " + proof["kind"])
                    observations.append(observed)
                entry["obligations"][obligation] = {
                    **binding, "declaration": result["coverage"][obligation], "observations": observations}
        except (ValueError, KeyError, IndexError, TypeError) as error:
            errors.append(result["id"] + ": " + str(error))
    return rows, errors


def observation_hash_errors(records):
    errors = []
    for record in records:
        try:
            if provenance.sha256(provenance.required(record["path"])) != record["sha256"]:
                errors.append("observed bytes changed: " + record["path"])
        except (OSError, KeyError, TypeError, provenance.PrerequisiteError) as error:
            errors.append(str(error))
    return errors


def finalize_report(report, ledger, runner, sources, expected_commands, entrypoint=ROOT / "tools/accept.py"):
    """Observe an immutable basis, construct terminal rows, then check the whole ledger.

    Terminal properties are measured without reading their future result statuses
    or the final report's hash. The postcondition includes all terminal rows.
    """
    report.pop("seal_sha256", None)
    report["complete_seal"] = False
    report["commands"] = list(runner.commands.values())
    current = report.get("inputs", {})
    for result in report["requirements"]:
        if result["id"] in TERMINAL_REQUIREMENTS or result["status"] not in FINAL_STATUSES:
            continue
        try:
            if not result["evidence"]:
                raise ValueError("resolved row lacks observed evidence")
            manual = {str(Path(proof["path"]).resolve()): proof["report"]
                      for proof in result["evidence"] if proof["kind"] == "manual"}
            for proof in result["evidence"]:
                if proof["kind"] == "terminal":
                    raise ValueError("terminal proof cannot replace ordinary evidence")
                check_proof(proof, runner, sources, current, manual, report["benchmark"], result["id"])
        except (OSError, KeyError, IndexError, TypeError, ValueError, provenance.PrerequisiteError) as error:
            result.update(status="unresolved", reason="Final proof revalidation: " + str(error))
    records = [report[key] for key in ("requirements_ledger", "evidence_mapping", "build_provenance", "source_inventory")
               if key in report]
    records += report.get("evidence_mappings", [])
    records += list(report.get("benchmark", {}).get("files", {}).values())
    records += list(report.get("benchmark_input_files", {}).values())
    if "source_identity" in report:
        records.append(report["source_identity"])
    for command in report["commands"]:
        records += list(command.get("artifacts", {}).values())
        records += [command[key] for key in ("stdout", "stderr", "stdin", "executable") if key in command]
    provenance_errors = observation_hash_errors(records)
    try:
        if any(key not in report for key in ("requirements_ledger", "evidence_mapping", "build_provenance", "source_inventory")):
            raise ValueError("terminal provenance records are incomplete")
        if report["input_id"] != provenance.digest(current):
            raise ValueError("terminal input identity differs")
        if report["input_comparison"] != {"before": report["input_id"], "after": report["input_id"]}:
            raise ValueError("before/after input observations differ")
        if current.get("benchmark_reports", {}) != benchmark_identity(report.get("benchmark_input_files", {})):
            raise ValueError("measured report inputs differ from semantic identity")
        if report.get("benchmark", {}).get("status") == "imported-not-row-approval":
            if current["benchmark_reports"] != benchmark_identity(report["benchmark"]["files"]):
                raise ValueError("imported measured reports differ from frozen input identity")
        inventory = load(report["source_inventory"]["path"])
        if inventory["sha256"] != provenance.digest(inventory["files"]) or inventory["sha256"] != current["sources"]:
            raise ValueError("source inventory identity differs")
        provenance_errors += observation_hash_errors(
            [{"path": str(ROOT / row["path"]), "sha256": row["sha256"]} for row in inventory["files"]])
        provenance_errors += observation_hash_errors([current["compiler_binary"]])
        dependencies = current.get("execution_dependencies", {})
        provenance_errors += observation_hash_errors([*dependencies.get("tools", {}).values(),
                                                      *dependencies.get("shared_libraries", {}).values()])
        observed_build = load(report["build_provenance"]["path"])
        provenance_errors += observation_hash_errors(observed_build.get("generation_observations", {}).values())
        if observed_build["compiler_binary"]["sha256"] != current["compiler_binary"]["sha256"]:
            raise ValueError("build/compiler observation differs")
    except (OSError, KeyError, IndexError, TypeError, ValueError, provenance.PrerequisiteError) as error:
        provenance_errors.append(str(error))
    report["failures"].extend("Terminal provenance: " + error for error in provenance_errors)
    metadata_errors = result_metadata_errors(ledger, report["requirements"])
    ordinary = [row for row in report["requirements"] if row["id"] not in TERMINAL_REQUIREMENTS]
    terminal = [row for row in report["requirements"] if row["id"] in TERMINAL_REQUIREMENTS]
    recipes_ready = len(terminal) == len(TERMINAL_REQUIREMENTS) and all(
        row["status"] == TERMINAL_STATUS and row["unproven"] == [TERMINAL_REASON]
        and sum(proof["kind"] == "terminal" and proof["check"] == row["id"]
                for proof in row["evidence"]) == 1 for row in terminal)
    ordinary_ready = bool(ordinary) and all(row["status"] in FINAL_STATUSES and not row.get("unproven") for row in ordinary)
    failed_commands = [row["id"] for row in report["commands"]
                       if row["status"] != "passed" or row.get("returncode") != 0]
    missing_commands = sorted(set(expected_commands) - set(runner.commands))
    invocation_ready = (report.get("invocation", {}).get("cwd") == str(Path.cwd())
                        and bool(report.get("invocation", {}).get("argv"))
                        and report["invocation"]["argv"][0] == str(entrypoint))
    basis_path = runner.out / "terminal-basis.json"
    provenance.save(basis_path, {"schema": "goose.acceptance-terminal-basis/1",
        "input_id": report.get("input_id"), "requirements": report["requirements"], "commands": report["commands"],
        "build_provenance": report.get("build_provenance"), "source_inventory": report.get("source_inventory"),
        "requirements_ledger": report.get("requirements_ledger"), "invocation": report.get("invocation"),
        "expected_commands": sorted(expected_commands), "failures": report["failures"]})
    report["terminal_basis"] = file_record(basis_path)
    ready = ordinary_ready and recipes_ready and not metadata_errors and not report["failures"]
    coverage, coverage_errors = coverage_observations(report["requirements"], report.get("input_id"))
    observations = {"schema": "goose.acceptance-terminal/1", "input_id": report.get("input_id"),
        "basis": report["terminal_basis"], "method": "Measure basis; construct terminal rows; verify every row including terminal rows.",
        "checks": [
            {"id": "validation.ledger", "passed": ready, "mandatory_rows": ledger["requirement_count"],
             "ordinary_rows": len(ordinary), "pending_terminal_recipes": len(terminal), "metadata_errors": metadata_errors},
            {"id": "build.acceptance-report", "passed": ready and not failed_commands,
             "current_proofs_revalidated": ordinary_ready, "provenance_errors": provenance_errors},
            {"id": "build.single-command", "passed": ready and not failed_commands and not missing_commands and invocation_ready,
             "missing_commands": missing_commands, "failed_commands": failed_commands, "invocation_observed": invocation_ready},
            {"id": "validation.format-restrictions", "passed": ready and not coverage_errors,
             "rows_observed": len(coverage), "coverage_errors": coverage_errors}],
        "scope": "Terminal observations; only the final report owns a complete seal."}
    terminal_ready = all(check["passed"] for check in observations["checks"])
    if terminal_ready:
        for row in terminal:
            for index, proof in enumerate(row["evidence"]):
                if proof["kind"] == "terminal":
                    row["evidence"][index] = {"kind": "terminal", "check": row["id"],
                                             "input_id": report["input_id"], "basis": report["terminal_basis"]}
            row.update(status="implemented-and-passed", unproven=[])
        postcondition = result_metadata_errors(ledger, report["requirements"])
        if postcondition or any(row["status"] not in FINAL_STATUSES or row.get("unproven") for row in report["requirements"]):
            report["failures"].append("Terminal construction postcondition failed: " + "; ".join(postcondition))
            for row in terminal:
                row.update(status="unresolved", unproven=["Terminal construction postcondition failed."])
    else:
        for row in terminal:
            if row["status"] in FINAL_STATUSES:
                row.update(status="unresolved", reason="Terminal claims were pre-approved without current observations",
                           unproven=[TERMINAL_REASON])
    coverage, final_coverage_errors = coverage_observations(report["requirements"], report.get("input_id"))
    observations["coverage"] = coverage
    if final_coverage_errors:
        observations["checks"][-1].update(passed=False, coverage_errors=final_coverage_errors)
        if terminal_ready:
            report["failures"].append("Terminal typed coverage postcondition failed: " + "; ".join(final_coverage_errors))
            for row in terminal:
                row.update(status="unresolved", unproven=["Current typed coverage closure failed."])
            observations["coverage"], rollback_errors = coverage_observations(report["requirements"], report.get("input_id"))
            observations["checks"][-1]["coverage_errors"] += rollback_errors
        terminal_ready = False
    projection = [{key: row.get(key) for key in ("id", "required", "status", "contract_sha256", "unproven")}
                  for row in report["requirements"]]
    all_rows_final = not result_metadata_errors(ledger, report["requirements"]) and all(
        row["status"] in FINAL_STATUSES and row.get("unproven") == [] for row in report["requirements"])
    observations["postcondition"] = {
        "all_rows_final": all_rows_final, "mandatory_rows": ledger["requirement_count"],
        "terminal_rows_final": sum(row["status"] in FINAL_STATUSES for row in terminal),
        "result_projection": projection, "result_projection_sha256": provenance.digest(projection)}
    observations_path = runner.out / "terminal-observations.json"
    provenance.save(observations_path, observations)
    report["terminal_observations"] = file_record(observations_path)
    if terminal_ready and all_rows_final:
        for row in terminal:
            for proof in row["evidence"]:
                if proof["kind"] == "terminal":
                    proof.update(report=report["terminal_observations"],
                        pointer="/postcondition/all_rows_final", check_pointer="/checks/@id=" + row["id"] + "/passed",
                        observed=True)
    unresolved = [row for row in report["requirements"] if row["required"] and row["status"] not in FINAL_STATUSES]
    report["failed_commands"] = failed_commands
    report["counts"] = {"mandatory": len(ledger["requirements"]), "unresolved": len(unresolved),
                        "commands": len(report["commands"]), "failed_commands": len(failed_commands)}
    report["complete_seal"] = not (unresolved or failed_commands or missing_commands or report["failures"]
                                    or metadata_errors or not terminal_ready or not all_rows_final)
    report["status"] = "complete" if report["complete_seal"] else "unresolved"
    if report["complete_seal"]:
        report["seal_sha256"] = provenance.digest({key: report[key] for key in
            ("input_id", "commands", "requirements", "benchmark", "terminal_basis", "terminal_observations")})
    return unresolved


def benchmark_evidence(directory, current, sources):
    if directory is None:
        return {"status": "not-supplied", "reason": "Required performance rows remain unresolved without reviewed benchmark evidence."}
    files = benchmark_input_files(directory)
    if benchmark_identity(files) != current["benchmark_reports"]:
        raise ValueError("benchmark files differ from the frozen measured-input identity")
    metadata = load(files["metadata.json"]["path"])
    if metadata["goose_sha256"] != current["compiler_binary"]["sha256"] or not metadata["complete_matrix_selected"]:
        raise ValueError("benchmark compiler differs or workload/reference matrix is not complete")
    if metadata["measurement_status"] != "completed-selected-matrix" or metadata["reference_output_validation"] != "completed":
        raise ValueError("benchmark did not finish its selected measurement/reference matrix")
    for path, sha in metadata["source_sha256"].items():
        if sources.get(path) != sha:
            raise ValueError("benchmark source differs: " + path)
    for path, sha in metadata["runtime_evidence_sha256"].items():
        if provenance.sha256(provenance.required(ROOT / path)) != sha:
            raise ValueError("benchmark runtime source differs: " + path)
    if not metadata["source_sha256"] or not load(files["summary.json"]["path"]):
        raise ValueError("benchmark has no source inventory or result rows")
    keys = ("backend", "workload", "format", "root", "operation", "workspace")
    expected = {tuple(case[key] for key in keys) for case in metadata["case_matrix"]}
    if not expected or len(expected) != len(metadata["case_matrix"]):
        raise ValueError("benchmark case matrix is empty or contains duplicate identities")
    groups = {}
    count = 0
    with Path(files["samples.jsonl"]["path"]).open() as stream:
        for line in stream:
            sample = json.loads(line)
            key = tuple(sample[field] for field in keys)
            ordinal = sample["sample"]
            ordinals = groups.setdefault(key, set())
            if ordinal in ordinals or sample["iterations"] != metadata["iterations_per_sample"]:
                raise ValueError("benchmark duplicate sample or iteration count differs")
            ordinals.add(ordinal)
            if len(sample["latencies_ns"]) != sample["iterations"] or sum(sample["latencies_ns"]) != sample["native_ns"]:
                raise ValueError("benchmark latency measurements are inconsistent")
            count += 1
    if (set(groups) != expected or count != metadata["completed_sample_records"]
            or any(ordinals != set(range(metadata["samples_per_case"])) for ordinals in groups.values())):
        raise ValueError("benchmark raw case/repetition matrix is incomplete")
    summary = load(files["summary.json"]["path"])
    if (len(summary) != len(expected) or {tuple(row[key] for key in keys) for row in summary} != expected
            or any(row["samples"] != metadata["samples_per_case"] for row in summary)):
        raise ValueError("benchmark summary does not match the raw selected matrix")
    return {"status": "imported-not-row-approval", "files": files, "raw_sample_count": count,
            "reason": "Input binding is checked; each performance obligation still needs its own complete reviewed evidence mapping."}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=ROOT / "artifacts/acceptance")
    parser.add_argument("--build-dir", type=Path, default=ROOT / "compiler/build/reproducible")
    parser.add_argument("--jobs", type=int, default=1)
    parser.add_argument("--goose", type=Path, help="reuse only with --build-provenance matching every current native input")
    parser.add_argument("--build-provenance", type=Path)
    parser.add_argument("--benchmark-report", type=Path, help="directory from bench/run.py; never executed by acceptance")
    parser.add_argument("--manual-evidence", type=Path, action="append", default=[])
    parser.add_argument("--timeout", type=int, default=3600, help="deadline seconds per orchestrated command")
    args = parser.parse_args()
    if bool(args.goose) != bool(args.build_provenance) or args.jobs < 1 or args.timeout < 1:
        parser.error("--goose and --build-provenance must be supplied together; jobs/timeout must be positive")
    output = args.out.resolve()
    if any(output.is_relative_to(ROOT / path) for path in SOURCE_DIRS) or output == ROOT:
        parser.error("--out must be outside source, test, corpus and mapping directories")
    output.mkdir(parents=True, exist_ok=True)
    run_dir = Path(tempfile.mkdtemp(prefix="run-", dir=output))
    runner = Runner(run_dir, args.timeout)
    report = {"schema": "goose.acceptance/1", "status": "unresolved", "complete_seal": False,
              "run_directory": str(run_dir), "commands": [], "requirements": [], "failures": []}
    report["invocation"] = {"argv": [str(Path(sys.argv[0]).resolve()), *sys.argv[1:]],
                            "raw_argv": list(sys.argv), "cwd": str(Path.cwd())}
    source_hashes = {}
    ledger = load(ROOT / "acceptance/requirements.json")
    report["requirements_ledger"] = file_record(ROOT / "acceptance/requirements.json")
    report["evidence_mapping"] = file_record(ROOT / "acceptance/evidence.json")
    try:
        report["benchmark_input_files"] = benchmark_input_files(args.benchmark_report)
        initial_sources = source_snapshot(output)
        evidence_mapping(ledger, {row["path"]: row["sha256"] for row in initial_sources["files"]})
        if args.goose:
            compiler, build_path = args.goose.resolve(), args.build_provenance.resolve()
        else:
            build_out = run_dir / "build"
            built = runner.run("native-build", [sys.executable, ROOT / "tools/build.py", "--jobs", args.jobs,
                                "--build-dir", args.build_dir.resolve(), "--out", build_out],
                               artifacts=(("provenance", build_out / "provenance.json"),))
            if built["status"] != "passed":
                raise provenance.PrerequisiteError("native build/generation failed; see captured command")
            build_path = build_out / "provenance.json"
            compiler = Path(load(build_path)["compiler_binary"]["path"]).resolve()
        before = runner.run("input-provenance-before", [sys.executable, ROOT / "tools/provenance.py", "--out", run_dir / "inputs-before.json"],
                            artifacts=(("report", run_dir / "inputs-before.json"),))
        if before["status"] != "passed":
            raise provenance.PrerequisiteError("locked input provenance failed")
        inputs = load(run_dir / "inputs-before.json")
        build = load(build_path)
        validate_build(build, inputs, compiler)
        generation = build["generation"]
        report["build_provenance"] = file_record(build_path)
        sources = source_snapshot(output)
        if sources != initial_sources:
            raise provenance.PrerequisiteError("package/test/tool/evidence sources changed during the native build")
        provenance.save(run_dir / "source-inventory.json", sources)
        changed_measurements = observation_hash_errors(list(report["benchmark_input_files"].values()))
        if changed_measurements:
            raise provenance.PrerequisiteError("measured inputs changed during native build: " + "; ".join(changed_measurements))
        current = binding(inputs, sources, compiler, runner.environment, generation, report["benchmark_input_files"])
        report.update(inputs=current, input_id=provenance.digest(current), source_inventory=file_record(run_dir / "source-inventory.json"))
        source_identity = run_dir / "source-identity.json"
        provenance.save(source_identity, {"input_id": report["input_id"], "inputs": current,
            "observed_artifacts": {"build_provenance": report["build_provenance"],
                                  "source_inventory": report["source_inventory"],
                                  "benchmark_inputs": report["benchmark_input_files"]}})
        report["source_identity"] = file_record(source_identity)
        arguments = [generation["types"]["path"], Path(generation["facade"]).parent / "goose_wire.json", generation["facade"],
                     "models", ROOT / "goose_wire", compiler]
        runner.run("generation-current", [compiler, ROOT / "derive/main.goose", "--", "--check", *arguments])
        if runner.commands["generation-current"]["status"] != "passed":
            raise provenance.PrerequisiteError("build's generated facade is not current")
        for name, operation in (("generation-manifest", "--manifest"), ("generation-source", "--source")):
            runner.run(name, [compiler, ROOT / "derive/main.goose", "--", operation, generation["facade"]])
            if runner.commands[name]["status"] != "passed":
                raise provenance.PrerequisiteError("cannot read the authoritative current generation set")
        if load(runner.stdout("generation-manifest")) != generation["manifest"]:
            raise provenance.PrerequisiteError("authoritative generation manifest differs from build provenance")
        if Path(runner.stdout("generation-source").read_text().strip()).resolve() != Path(generation["source"]).resolve():
            raise provenance.PrerequisiteError("authoritative generation source differs from build provenance")
        build_conformance = run_dir / "artifacts/build-conformance.json"
        runner.run("build-conformance",
                   [sys.executable, ROOT / "tools/build_conformance.py", "--goose", compiler,
                    "--build-provenance", build_path, "--out", build_conformance],
                   artifacts=(("report", build_conformance),))
        execute_suites(runner, compiler, generation, current["execution_dependencies"]["mpfr"], inputs["toolchain"]["cc"]["path"], build_path)
        runner.run("generation-final", [compiler, ROOT / "derive/main.goose", "--", "--check", *arguments])
        if runner.commands["generation-final"]["status"] != "passed":
            raise provenance.PrerequisiteError("generated facade changed during acceptance")
        observed_commands = run_dir / "observed-commands.json"
        validation_path = run_dir / "validation.manifest.json"
        provenance.save(observed_commands, list(runner.commands.values()))
        validation = runner.run("validation-manifest",
                                [sys.executable, ROOT / "tools/provenance.py",
                                 "--validation-commands", observed_commands, "--source-identity", source_identity,
                                 "--out", validation_path],
                                artifacts=(("report", validation_path), ("command-input", observed_commands),
                                           ("source-identity", source_identity)))
        if "report" in validation["artifacts"]:
            report["validation_manifest"] = validation["artifacts"]["report"]
        after = runner.run("input-provenance-after", [sys.executable, ROOT / "tools/provenance.py", "--out", run_dir / "inputs-after.json"],
                           artifacts=(("report", run_dir / "inputs-after.json"),))
        if after["status"] != "passed":
            raise provenance.PrerequisiteError("final locked input provenance failed")
        final = binding(load(run_dir / "inputs-after.json"), source_snapshot(output), compiler, runner.environment, generation,
                        benchmark_input_files(args.benchmark_report))
        if final != current:
            raise provenance.PrerequisiteError("compiler/runtime/generator/source/corpus/dependency/measured inputs changed during acceptance")
        report["input_comparison"] = {"before": report["input_id"], "after": provenance.digest(final)}
        for command in runner.commands.values():
            for record in [*command["artifacts"].values(), *[command[k] for k in ("stdout", "stderr", "stdin", "executable") if k in command]]:
                if provenance.sha256(record["path"]) != record["sha256"]:
                    raise provenance.PrerequisiteError("observed artifact/executable changed: " + record["path"])
        source_hashes = {item["path"]: item["sha256"] for item in sources["files"]}
        source_hashes.update({"compiler/" + item["path"]: item["sha256"] for item in inputs["compiler"]["files"]})
        for directory, inventory in inputs["source_repositories"].items():
            source_hashes.update({directory + "/" + item["path"]: item["sha256"] for item in inventory["files"]})
        try:
            report["benchmark"] = benchmark_evidence(args.benchmark_report, current, source_hashes)
        except (OSError, KeyError, IndexError, TypeError, ValueError) as error:
            report["benchmark"] = {"status": "failed", "reason": str(error)}
            report["failures"].append("benchmark evidence: " + str(error))
        for record in report.get("benchmark", {}).get("files", {}).values():
            path = Path(record["path"])
            source_hashes[str(path)] = record["sha256"]
            if path.is_relative_to(ROOT):
                source_hashes[path.relative_to(ROOT).as_posix()] = record["sha256"]
        mapping, report["evidence_mappings"] = evidence_mapping(ledger, source_hashes)
        report["requirements"] = join_requirements(ledger, mapping, runner, current, source_hashes,
                                                  args.manual_evidence, report["benchmark"])
    except (OSError, KeyError, IndexError, TypeError, ValueError, provenance.PrerequisiteError) as error:
        report["failures"].append(f"{type(error).__name__}: {error}")
    finally:
        report["commands"] = list(runner.commands.values())
        if not report["requirements"]:
            report["requirements"] = [{"id": row["id"], "required": row["required"], "status": "unresolved",
                                       "reason": "Acceptance prerequisites/evidence validation did not complete", "evidence": []}
                                      for row in ledger["requirements"]]
        unresolved = finalize_report(report, ledger, runner, source_hashes, required_command_ids())
        provenance.save(run_dir / "unresolved.json", {"schema": "goose.acceptance-unresolved/1", "input_id": report.get("input_id"),
                        "requirements": unresolved, "failed_commands": report["failed_commands"], "failures": report["failures"]})
        report["unresolved_artifact"] = file_record(run_dir / "unresolved.json")
        provenance.save(run_dir / "report.json", report)
        provenance.save(output / "report.json", report)
        print(json.dumps({"status": report["status"], "counts": report["counts"], "report": str(output / "report.json"),
                          "unresolved": str(run_dir / "unresolved.json")}))
    return 0 if report["complete_seal"] else 1


if __name__ == "__main__":
    sys.exit(main())
