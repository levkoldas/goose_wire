#!/usr/bin/env python3
"""Native performance acceptance: default full matrix, measured only when run."""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import shutil
import statistics
import subprocess
import tempfile
import time

from fixtures import workloads
from models import FIELD_COUNTS, declarations, dispatch, handwritten_wrappers, matcher_dispatch

# Names and width boundaries are the actual fixtures/lookup policy, not acceptance criteria.
THRESHOLD_PROFILES = ("ordered", "reordered", "alias", "unknown-collision-bucket")
THRESHOLD_WIDTHS = (7, 8, 9, 63, 64, 65)

ROOT = Path(__file__).resolve().parents[1]


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def observe_virtual_memory(pid, observations):
    try:
        status = Path(f"/proc/{pid}/status").read_text()
    except FileNotFoundError:
        return
    names = {"VmPeak": "process_peak_virtual_size_bytes",
             "VmSize": "process_max_observed_virtual_size_bytes",
             "VmRSS": "process_max_sampled_rss_bytes",
             "VmStk": "process_max_sampled_native_stack_mapping_bytes"}
    for line in status.splitlines():
        key, _, value = line.partition(":")
        if key in names:
            amount, unit = value.split()
            if unit != "kB":
                raise ValueError(f"unexpected /proc memory unit {unit}")
            field = names[key]
            observations[field] = max(observations.get(field, 0), int(amount) * 1024)


def process(command, cwd=ROOT):
    with tempfile.TemporaryFile() as stdout, tempfile.TemporaryFile() as stderr:
        start = time.perf_counter_ns()
        proc = subprocess.Popen(command, cwd=cwd, stdout=stdout, stderr=stderr)
        observations = {}
        while True:
            pid, status, usage = os.wait4(proc.pid, os.WNOHANG)
            if pid:
                break
            observe_virtual_memory(proc.pid, observations)
            time.sleep(0.001)
        proc.returncode = os.waitstatus_to_exitcode(status)
        elapsed = time.perf_counter_ns() - start
        stdout.seek(0)
        stderr.seek(0)
        output, errors = stdout.read(), stderr.read()
    if proc.returncode:
        raise subprocess.CalledProcessError(proc.returncode, command, output, errors)
    return output, errors, {
        "command": command, "cwd": str(cwd), "subprocess_wall_ns": elapsed,
        "process_peak_rss_bytes": int(usage.ru_maxrss) * 1024,
        "process_user_seconds": usage.ru_utime, "process_system_seconds": usage.ru_stime,
        "process_voluntary_switches": usage.ru_nvcsw, "process_involuntary_switches": usage.ru_nivcsw,
        "process_minor_faults": usage.ru_minflt, "process_major_faults": usage.ru_majflt,
        **observations,
    }


def measure(command):
    output, errors, record = process(command)
    stats = errors.decode().splitlines()
    if any(not line.startswith(("goose stack stats: ", "goose memory stats: ", "goose region memory stats: ")) for line in stats):
        raise RuntimeError(f"unexpected benchmark stderr: {errors!r}")
    record.update(json.loads(output))
    record["runtime_stack_stats_stderr"] = [line for line in stats if line.startswith("goose stack stats: ")]
    record["runtime_memory_stats"] = [json.loads(line.removeprefix("goose memory stats: "))
                                      for line in stats if line.startswith("goose memory stats: ")]
    record["runtime_region_memory_stats"] = [json.loads(line.removeprefix("goose region memory stats: "))
                                             for line in stats if line.startswith("goose region memory stats: ")]
    # Preserve the runtime's actual text. Its counts/configured per-region
    # reservation are not a committed-byte counter or actual capacity sum.
    return record


def build(command, stage, directory, records):
    print(json.dumps({"stage": stage, "command": command}), flush=True)
    stem = directory / stage
    try:
        output, errors, record = process(command)
    except subprocess.CalledProcessError as error:
        stem.with_suffix(".stdout").write_bytes(error.output)
        stem.with_suffix(".stderr").write_bytes(error.stderr)
        raise
    stem.with_suffix(".stdout").write_bytes(output)
    stem.with_suffix(".stderr").write_bytes(errors)
    record.update(stage=stage, stdout_sha256=hashlib.sha256(output).hexdigest(),
                  stderr_sha256=hashlib.sha256(errors).hexdigest())
    records.append(record)
    (directory / "builds.json").write_text(json.dumps(records, indent=2) + "\n")
    return output


def native(goose, cc, source, output, logs, builds):
    generated = output.with_suffix(".c")
    build([str(goose), "-o", str(generated), str(source), "--standalone", "-O2"],
          output.name + "-goose", logs, builds)
    build([cc, "-std=c11", "-O2", "-DGS_STACK_STATS=1", str(generated), "-o", str(output),
           "-lm", "-pthread", "-ldl"], output.name + "-cc", logs, builds)
    sections = build(["size", "-A", str(output)], output.name + "-sections", logs, builds).decode()
    return {"generated_c_bytes": generated.stat().st_size, "executable_bytes": output.stat().st_size,
            "generated_c_sha256": sha(generated), "executable_sha256": sha(output),
            "section_sizes": sections}


def typed_build(goose, cc, generator, directory, logs, builds, selected=None):
    directory.mkdir(parents=True, exist_ok=True)
    roots = declarations(directory, selected)
    export = directory / "export.goose"
    export.write_text(f'import goose_wire from "{ROOT / "goose_wire"}";\nimport .models;\n')
    command = [str(goose), "describe-types", str(export)]
    for root in roots:
        command.extend(("--type", root))
    types = directory / "types.json"
    types.write_bytes(build(command, directory.name + "-exporter", logs, builds))
    codecs, manifest = directory / "codecs.goose", directory / "manifest.json"
    build([str(generator), str(types), str(directory / "goose_wire.json"), str(codecs),
           "models", str(ROOT / "goose_wire"), str(goose)], directory.name + "-generator", logs, builds)
    build([str(generator), "--check", str(types), str(directory / "goose_wire.json"), str(codecs),
           "models", str(ROOT / "goose_wire"), str(goose)], directory.name + "-stale-check", logs, builds)
    manifest.write_bytes(build([str(generator), "--manifest", str(codecs)],
                               directory.name + "-manifest", logs, builds))
    generated_source = Path(build([str(generator), "--source", str(codecs)],
                                  directory.name + "-source", logs, builds).decode().strip())
    contract = json.loads(manifest.read_text())
    template = (ROOT / "bench" / "typed.goose.in").read_text()
    source = directory / "typed.goose"
    source.write_text(f'import goose_wire from "{ROOT / "goose_wire"}";\n' +
                      template.replace("@@HANDWRITTEN@@", handwritten_wrappers(contract))
                      .replace("@@MATCHERS@@", matcher_dispatch(contract, generated_source.read_text()))
                      .replace("@@DISPATCH@@", dispatch(contract)))
    executable = directory / directory.name
    stats = native(goose, cc, source, executable, logs, builds)
    stats.update(generated_goose_bytes=generated_source.stat().st_size, generated_goose_sha256=sha(generated_source),
                 model_sha256=sha(directory / "models.goose"), policy_sha256=sha(directory / "goose_wire.json"),
                 exporter_sha256=sha(types), manifest_sha256=sha(manifest), roots=contract["roots"])
    stats["lookup_contracts"] = {
        item["type"]: [shape["lookup"] for shape in item["shapes"]]
        for item in contract["types"] if item["shapes"]
    }
    return executable, stats


def pinned_simdjson(root=ROOT):
    lock = json.loads((root / "bench/reference/simdjson.lock.json").read_text())
    for filename, artifact in lock["dependency"]["files"].items():
        path = root / filename
        if sha(path) != artifact["sha256"]:
            raise RuntimeError(f"pinned simdjson source artifact mismatch: {path}")
    return lock


def references(out, logs, builds):
    directory = out / "reference"
    directory.mkdir(exist_ok=True)
    for tool in ("cargo", "rustc", "go", "c++"):
        if shutil.which(tool) is None:
            raise RuntimeError(f"required independent-reference prerequisite missing: {tool}; use --references none only for a labeled focused smoke")
    rust = directory / "rust"
    rust.mkdir(exist_ok=True)
    for filename in ("Cargo.toml", "reference.rs"):
        shutil.copyfile(ROOT / "bench" / "reference" / filename, rust / filename)
    shutil.copyfile(ROOT / "interop" / "Cargo.lock", rust / "Cargo.lock")
    build(["cargo", "build", "--locked", "--release", "--manifest-path", str(rust / "Cargo.toml"),
           "--target-dir", str(directory / "target")], "reference-rust-build", logs, builds)
    rust_exe = directory / "target" / "release" / "bench-reference"
    go_pin = json.loads((ROOT / "toolchain.lock.json").read_text())["tools"]["go"]
    go_version = subprocess.check_output(go_pin["command"], text=True).strip()
    if go_version != go_pin["version_line"]:
        raise RuntimeError(f"Go reference differs from toolchain.lock.json: {go_version}")
    go_exe = directory / "jsonv2"
    build(["env", "GOEXPERIMENT=jsonv2", "go", "build", "-o", str(go_exe),
           str(ROOT / "bench" / "reference" / "jsonv2.go")], "reference-go-build", logs, builds)
    glaze_lock = json.loads((ROOT / "bench/reference/glaze.lock.json").read_text())
    for field, digest in (("license_file", "license_sha256"), ("umbrella_header", "umbrella_header_sha256")):
        path = ROOT / glaze_lock["dependency"][field]
        if sha(path) != glaze_lock["dependency"][digest]:
            raise RuntimeError(f"pinned Glaze artifact mismatch: {path}")
    simd_source_lock = pinned_simdjson()
    simd_dependency = simd_source_lock["dependency"]
    simd_include = "-I" + str((ROOT / simd_dependency["amalgamated_header"]).parent)
    simd_source = str(ROOT / simd_dependency["amalgamated_source"])
    simd_exe = directory / "simdjson"
    build(["c++", *simd_source_lock["build"]["flags"],
           simd_include, str(ROOT / "bench/reference/simdjson.cpp"), simd_source, "-o", str(simd_exe)],
          "reference-simdjson-build", logs, builds)
    glaze_exe = directory / "glaze"
    build(["c++", "-std=c++23", "-O3", "-DNDEBUG", "-pthread",
           "-I" + str(ROOT / "bench/reference/vendor/glaze/include"), simd_include,
           str(ROOT / "bench/reference/glaze.cpp"), simd_source, "-o", str(glaze_exe)],
          "reference-glaze-build", logs, builds)
    msgspec_script = ROOT / "bench/reference/msgspec.py"
    python_exe = ROOT / ".venv/bin/python"
    if not python_exe.is_file():
        raise RuntimeError("msgspec reference requires the pinned .venv/bin/python; see bench/reference/msgspec.lock.json")
    msgspec_version = subprocess.check_output(
        [str(python_exe), "-c", "import msgspec; print(msgspec.__version__)"], text=True).strip()
    if msgspec_version != "0.22.0":
        raise RuntimeError(f"msgspec reference pin is 0.22.0, observed {msgspec_version}")
    probes = {}
    for name, command in (("rust", [str(rust_exe)]), ("go-json-v2", [str(go_exe)]),
                          ("simdjson", [str(simd_exe)]), ("glaze", [str(glaze_exe)]),
                          ("msgspec", [str(python_exe), str(msgspec_script)])):
        probes[name] = measure([*command, "policy"])
        if probes[name].get("policy_probes") != "passed":
            raise RuntimeError(f"reference policy probe did not report success: {name}")
        (directory / f"{name}-policy.json").write_text(json.dumps(probes[name], indent=2) + "\n")
    return {"rust": rust_exe, "go-json-v2": go_exe, "simdjson": simd_exe,
            "glaze": glaze_exe, "msgspec": msgspec_script}, {
        "go_version": go_version, "simdjson_version": simd_dependency["version"], "msgspec_version": msgspec_version,
        "python_executable_sha256": sha(python_exe),
        "reference_lock_sha256": {name: sha(ROOT / f"bench/reference/{name}.lock.json")
                                  for name in ("msgspec", "glaze", "simdjson")},
        "glaze_release": glaze_lock["dependency"]["release"],
        "glaze_commit": glaze_lock["dependency"]["commit"],
        "glaze_header_sha256": {
            str(path.relative_to(ROOT)): sha(path)
            for path in sorted((ROOT / "bench/reference/vendor/glaze/include").rglob("*"))
            if path.is_file()
        },
        "simdjson_reference_source": {
            "release": simd_dependency["release"],
            "release_commit": simd_dependency["release_commit"],
            "build": simd_source_lock["build"],
        },
        "simdjson_vendor_sha256": {
            filename: sha(ROOT / filename) for filename in simd_dependency["files"]
        },
        "msgspec_installed_files": json.loads(subprocess.check_output(
            [str(python_exe), "-c",
             "import hashlib, importlib.metadata, json; d=importlib.metadata.distribution('msgspec'); "
             "print(json.dumps({str(p):hashlib.sha256(d.locate_file(p).read_bytes()).hexdigest() "
             "for p in d.files if d.locate_file(p).is_file() and str(p).endswith(('.py','.pyi','.so','METADATA','RECORD'))}))"],
            text=True)),
        "cargo_lock_sha256": sha(rust / "Cargo.lock"),
        "rustc_version": subprocess.check_output(["rustc", "--version"], text=True).strip(),
        "cargo_version": subprocess.check_output(["cargo", "--version"], text=True).strip(),
        "cxx_compiler_version": subprocess.check_output(["c++", "--version"], text=True),
        "executable_sha256": {name: sha(path) for name, path in
            (("rust", rust_exe), ("go-json-v2", go_exe), ("simdjson", simd_exe),
             ("glaze", glaze_exe), ("msgspec", msgspec_script))},
        "executable_bytes": {name: path.stat().st_size for name, path in
            (("rust", rust_exe), ("go-json-v2", go_exe), ("simdjson", simd_exe),
             ("glaze", glaze_exe), ("msgspec", msgspec_script))},
        "policy_probe_records": probes,
        "generated_reference": "Glaze compile-time Record metadata generates concrete field readers/writers; arbitrary Goose/Rust types are not inferred",
    }


def percentile(values, q):
    ordered = sorted(values)
    index = (len(ordered) - 1) * q
    lo, hi = math.floor(index), math.ceil(index)
    return ordered[lo] + (ordered[hi] - ordered[lo]) * (index - lo)


def semantic_contract(backend, root, operation, mode):
    if operation in ("syntax", "syntax-scalar"):
        task = "strict-syntax-validation"
    elif operation == "matcher":
        task = "decoded-field-name-matching-only"
    elif operation in ("encode", "typed-encode", "canonical"):
        task = "canonical-encode" if operation == "canonical" else "encode"
    elif operation in ("transform", "typed-transform"):
        task = "typed-model-transform" if operation == "typed-transform" else "dynamic-same-format-transform"
    elif operation == "stream":
        task = "completed-item-stream-visit"
    elif backend == "goose-retention":
        task = operation + "-tiny-field-decode"
    elif backend == "goose-typed" and operation != "dynamic-document":
        task = "lease-or-retained-owner-borrowing-typed-decode" if root.startswith("Borrowed") else "owned-typed-decode"
    elif backend in ("rust", "go-json-v2", "msgspec", "glaze") and root != "dynamic":
        task = "owned-typed-decode"
    else:
        task = "dynamic-document-decode"
    return {
        "semantic_task": task,
        "input_already_buffered": True,
        "boundary_reset_and_final_result_destruction_timed": False,
        "verification_and_file_output_timed": False,
        "workspace_mode_is_backend_specific": True,
        "requested_workspace_mode": mode,
        "output_allocation_timed": operation in ("encode", "typed-encode", "canonical", "transform", "typed-transform"),
        "setup_parse_excluded": operation in ("encode", "typed-encode", "canonical", "matcher"),
        "workspace_policy": (
            "fresh logical owners, or one warmup then reset; after-large primes with a 2MiB Record"
            if backend.startswith("goose") else
            "fresh decode results in both modes; reused output Vec for encode" if backend == "rust" else
            "fresh application result/output in both modes; internal pools are not caller controlled" if backend == "go-json-v2" else
            "fresh decode results in both modes; warmed encoder/decoder and output bytearray" if backend == "msgspec" else
            "fresh destination/guard or warmed persistent destination/guard; output string capacity reused" if backend == "glaze" else
            "fresh parser or one warmup then persistent parser"
        ),
    }


def metric_maxima(records):
    """Preserve measured units and scopes; never sum independent peak maxima."""
    maxima = {}
    for record in records:
        for key, value in record.items():
            if (("_bytes" in key or key.endswith(("_work_units_max", "_peak_tokens_max"))) and
                    isinstance(value, (int, float)) and not isinstance(value, bool)):
                maxima[key] = max(maxima.get(key, value), value)
        groups = ("endpoint_max", "operation_peak",
                  "parse_component_peak_logical_bytes", "codec_component_peak_logical_bytes",
                  "writer_component_peak_logical_bytes", "parse_or_encode_component_peak_logical_bytes")
        for group in groups:
            for key, value in record.get(group, {}).items():
                maxima[f"{group}.{key}"] = max(maxima.get(f"{group}.{key}", value), value)
    return maxima


def publish_native_metrics(record):
    reports = record["runtime_memory_stats"]
    if len(reports) != 1:
        raise RuntimeError("single-thread native benchmark requires exactly one worker memory report")
    report = reports[0]
    fields = {
        "native_allocator_simultaneous_high_water_bytes_at_worker_report": "data_stack_peak_bytes",
        "native_allocator_live_bytes_at_worker_report": "data_stack_live_bytes",
        "native_allocator_virtual_reserved_bytes_at_worker_report": "virtual_reserved_bytes",
        "native_allocator_retained_virtual_backing_bytes_at_worker_report": "usable_reserved_bytes",
        "native_allocator_retained_writable_backing_bytes_at_worker_report": "writable_mapped_bytes",
        "native_allocator_previously_used_suffix_bytes_at_worker_report": "previously_used_suffix_bytes",
        "native_allocator_committed_bytes_at_worker_report": "allocator_committed_bytes",
        "native_allocator_retained_committed_suffix_bytes_at_worker_report": "retained_committed_suffix_bytes",
        "native_bulk_copy_requested_bytes_total": "native_bulk_copy_requested_bytes_total",
        "native_bulk_move_requested_bytes_total": "native_bulk_move_requested_bytes_total",
    }
    record.update({name: report[source] for name, source in fields.items()})
    record["native_allocator_report_scope"] = "single calling-thread program; worker-exit snapshot includes setup, warmup, cleanup, verification and reporting"
    record["native_bulk_accounting_scope"] = "requested generated/runtime bulk-copy and bulk-move bytes, including metadata; excludes scalar assignments, zero fill, libc and foreign internals"
    record["native_bulk_whole_worker_scope"] = report["native_bulk_scope"]
    record["semantic_payload_copy_accounting"] = "separate source-observed lower bounds; native bulk counts are not semantic payload totals"
    snapshot = record["native_memory_after_cleanup"]
    if snapshot["schema"] != 1 or snapshot["snapshot_scope"] != "calling_thread_before_snapshot_output_append":
        raise RuntimeError("unsupported native cleanup snapshot contract")
    if not snapshot["data_stack_live_bytes"] <= snapshot["data_stack_peak_bytes"] <= report["data_stack_peak_bytes"]:
        raise RuntimeError("inconsistent native simultaneous allocation high-water snapshots")
    for kind in ("copy", "move"):
        field = f"native_bulk_{kind}_requested_bytes_total"
        if not record[f"timed_{field}"] <= snapshot[field] <= report[field]:
            raise RuntimeError(f"inconsistent timed/cleanup/worker native bulk counter: {field}")
    for total, region_field in (
            ("data_stack_live_bytes", "live_bytes"),
            ("retained_virtual_capacity_bytes", "retained_virtual_capacity_bytes"),
            ("retained_writable_capacity_bytes", "retained_writable_capacity_bytes")):
        if snapshot[total] != sum(region[region_field] for region in snapshot["regions"]):
            raise RuntimeError(f"incoherent native cleanup region backing: {total}")
    cleanup_fields = {
        "native_allocator_simultaneous_high_water_bytes_at_cleanup": "data_stack_peak_bytes",
        "native_allocator_live_bytes_after_cleanup": "data_stack_live_bytes",
        "native_allocator_virtual_reserved_bytes_after_cleanup": "virtual_reserved_bytes",
        "native_allocator_retained_virtual_backing_bytes_after_cleanup": "retained_virtual_capacity_bytes",
        "native_allocator_retained_writable_backing_bytes_after_cleanup": "retained_writable_capacity_bytes",
        "native_allocator_previously_used_suffix_bytes_after_cleanup": "previously_used_suffix_bytes",
        "native_allocator_committed_bytes_after_cleanup": "allocator_committed_bytes",
        "native_allocator_retained_committed_suffix_bytes_after_cleanup": "retained_committed_suffix_bytes",
    }
    record.update({name: snapshot[source] for name, source in cleanup_fields.items()})
    record["native_allocator_cleanup_scope"] = "after final library reset/output clear, before snapshot serialization; input/schema/sample bookkeeping remain live"
    for name, source in cleanup_fields.items():
        if snapshot[source] is None:
            if not snapshot["commit_unavailable_reason"]:
                raise RuntimeError(f"native cleanup commitment lacks an availability reason: {source}")
            record["unavailable_metrics"][name] = snapshot["commit_unavailable_reason"]
    if report["allocator_committed_bytes"] is None:
        record["unavailable_metrics"]["native_allocator_committed_bytes_at_worker_report"] = report["commit_unavailable_reason"]
    if report["retained_committed_suffix_bytes"] is None:
        record["unavailable_metrics"]["native_allocator_retained_committed_suffix_bytes_at_worker_report"] = report["commit_unavailable_reason"]


def complexity_qualifications():
    """Source-derived bounds, not conclusions inferred from benchmark timings."""
    return {
        "basis": "implemented algorithms and configured resource limits; not measured asymptotic guarantees",
        "keyed_decoded_names": {
            "sources": ["goose_wire/name_index.goose", "goose_wire/siphash.goose"],
            "algorithm": "SipHash-2-4, scalar linear probing, load at most 3/4; pairwise comparison for at most 8 names",
            "expected_cost": "O(B + n) table/hash work under a secret unpredictable key and well-distributed hashes, plus exact equality bytes",
            "variables": {"B": "total decoded name bytes hashed", "n": "names in one object"},
            "qualification": "EXPECTED, not worst-case O(1) lookup or worst-case linear validation. Collisions can require O(n^2) probes and repeated exact byte comparisons; hashing scans each name.",
            "bounds": "key_work and total work cap probes, hashing and equality; exhaustion is LimitExceeded, not successful absence. BoundedSort explicitly uses mergesort with O(n log n) comparisons, each paying its compared prefix bytes.",
            "reference": "https://www.aumasson.jp/siphash/siphash.pdf",
        },
        "exact_numeric_conversion": {
            "sources": ["goose_wire/number.goose", "goose_wire/numeric_limb.goose", "goose_wire/model.goose"],
            "algorithm": "base-2^32 digit multiply-add, repeated small-factor power-of-five construction, normalized Knuth Algorithm D division",
            "cost": "O(d*L + p*L + L^2) conservative time bound and O(L) limb scratch; digit/power construction may be quadratic as limbs grow. The target quotient is bounded to 54 bits; this is not a claim that every division takes quadratic time.",
            "variables": {"d": "significant decimal digits", "p": "absolute effective decimal exponent", "L": "maximum admitted limb count"},
            "bounds": "numeric_bytes (default 1024), scratch_bytes and monotonic work limit bound conversion; exponent scanning saturates at token length + 1024. Limits are configurable, not a universal constant-time or linear-time claim.",
            "reference": "https://github.com/golang/go/blob/go1.23.4/src/math/big/natdiv.go",
        },
        "compound_cbor_keys": {
            "sources": ["goose_wire/cbor_keys.goose", "goose_wire/workspace.goose"],
            "algorithm": "bottom-up normalized nodes and fingerprints, stable mergesort of map entries, iterative structural comparison and exact equality after fingerprint match",
            "cost": "node/child/fingerprint construction visits tokens and payload bytes; each map with m entries adds O(m log m) structural comparisons, plus adjacent duplicate comparisons. Each comparison pays visited nodes and common-prefix bytes; nested comparisons can revisit subtrees.",
            "qualification": "A compound key is not a unit-cost hash/equality item. Fingerprints only reject unequal candidates and never prove equality or replace structural ordering. No unconditional linear bound in wire bytes is asserted for nested maps or long common prefixes.",
            "bounds": "key_work also consumes total work; depth, scratch and input limits bound structural traversal, metadata and hashing/equality. Scratch restoration does not refund work.",
            "reference": "https://www.rfc-editor.org/rfc/rfc8949.html#section-5.6.1",
        },
        "generated_field_lookup": {
            "sources": ["derive/lookup.goose"],
            "algorithm": "default thresholds: up to 8 accepted names: length/suffix filters and exact linear checks; 9..64: balanced length/reverse-byte tree; above 64: bounded deterministic displacement construction with exact sorted fallback",
            "cost": "linear O(A*l), tree O(l*log A), successful displacement O(l) including two FNV byte hashes and candidate equality; l bounds compared/hashed name length, A counts names including aliases",
            "bounds": "1024 attempts per bucket per capacity, one doubling at most, 262144 candidate name-byte-plus-step work shared across sizes; manifest construction work is not all generator work. This static FNV table is not the secret-key dynamic-name index.",
            "reference": ["https://www.gnu.org/software/gperf/manual/html_node/Description.html",
                          "https://cmph.sourceforge.net/chd.html"],
        },
    }


def threshold_report(metadata, summary, groups):
    """Join observed same-case distributions; coverage is not an approval verdict."""
    sizes, builds = metadata["code_sizes"], metadata["builds"]
    fixtures = {(item["workload"], item["format"]): item for item in metadata["workloads"]}
    widths = []
    for count in FIELD_COUNTS:
        root = f"Wide{count}"
        measurements = [entry for entry in summary if entry["backend"] == "goose-typed" and
                        entry["root"] == root and entry["operation"] in ("matcher", "generated", "handwritten")]
        observed = {}
        for entry in measurements:
            key = ("goose-typed", entry["workload"], entry["format"], root, entry["operation"], entry["workspace"])
            records = groups[key]
            samples = [record["sample"] for record in records]
            fixture = fixtures[(entry["workload"], entry["format"])]
            build_key = root if root in sizes else "typed"
            if (sorted(samples) != list(range(metadata["samples_per_case"])) or
                    entry["samples"] != len(records) or
                    entry["operations"] != sum(record["iterations"] for record in records) or
                    any(record["input_sha256"] != fixture["input_sha256"] or
                        record["source_bytes"] != fixture["source_bytes"] or
                        record["iterations"] != metadata["iterations_per_sample"] or
                        record["source_manifest_sha256"] != metadata["source_manifest_sha256"] or
                        record["measurement_executable_sha256"] != sizes[build_key]["executable_sha256"]
                        for record in records)):
                raise RuntimeError("threshold comparison has inconsistent raw repetitions or source binding")
            observed[(entry["workload"], entry["format"], entry["workspace"], entry["operation"])] = {
                "summary": entry,
                "raw_samples": {"backend": "goose-typed", "workload": entry["workload"], "format": entry["format"],
                                "root": root, "operation": entry["operation"], "workspace": entry["workspace"],
                                "sample_ids": sorted(samples), "input_sha256": fixture["input_sha256"],
                                "source_bytes": fixture["source_bytes"],
                                "source_manifest_sha256": metadata["source_manifest_sha256"],
                                "executable_sha256": sizes[build_key]["executable_sha256"]},
            }
        comparisons, missing_pairs, missing_matchers = [], [], []
        for profile in THRESHOLD_PROFILES:
            workload = f"wide-{count}-{profile}"
            formats = ("json", "cbor", "msgpack", "postcard") if profile == "ordered" else ("json", "cbor", "msgpack")
            for kind in formats:
                for mode in ("cold", "reused"):
                    identity = {"workload": workload, "profile": profile, "format": kind, "workspace": mode}
                    generated = observed.get((workload, kind, mode, "generated"))
                    handwritten = observed.get((workload, kind, mode, "handwritten"))
                    matcher = observed.get((workload, kind, mode, "matcher"))
                    if kind == "json" and matcher is None:
                        missing_matchers.append(identity)
                    if generated is None or handwritten is None:
                        missing_pairs.append({**identity, "missing_operations": [
                            operation for operation, row in (("generated", generated), ("handwritten", handwritten))
                            if row is None]})
                        continue
                    left, right = generated["summary"], handwritten["summary"]
                    if generated["raw_samples"]["input_sha256"] != handwritten["raw_samples"]["input_sha256"]:
                        raise RuntimeError("threshold comparison inputs differ")
                    # Signed deltas and ratios are descriptive, never a composite score.
                    metrics = {}
                    for field in ("p50_ns", "p95_ns", "p99_ns", "batch_mean_ns_median",
                                  "bytes_per_second", "values_per_second", "max_process_peak_rss_bytes"):
                        a, b = left[field], right[field]
                        metrics[field] = {"generated": a, "handwritten": b, "generated_minus_handwritten": a - b,
                                          "generated_over_handwritten": a / b if b else None}
                    maxima = {}
                    for field in sorted(left["observed_metric_maxima"].keys() | right["observed_metric_maxima"].keys()):
                        a, b = left["observed_metric_maxima"].get(field), right["observed_metric_maxima"].get(field)
                        maxima[field] = {"generated": a, "handwritten": b,
                                         "generated_minus_handwritten": a - b if a is not None and b is not None else None}
                    comparisons.append({
                        **identity, "prefix_heavy": True,
                        "unknown_names": 8 if profile == "unknown-collision-bucket" else 0,
                        "adversarial_scope": "unknown names share field-zero primary FNV bucket; not a SipHash collision attack" if profile == "unknown-collision-bucket" else None,
                        "whole_decode_metrics": metrics, "observed_metric_maxima": maxima,
                        "generated_raw_samples": generated["raw_samples"],
                        "handwritten_raw_samples": handwritten["raw_samples"],
                        "matcher": matcher,
                    })
        stages = {f"{root}-{stage}" for stage in ("exporter", "generator", "stale-check", "manifest", "source", "goose", "cc", "sections")}
        widths.append({
            "root": root, "field_count": count, "accepted_names": count + 1,
            "isolated_width_build": sizes.get(root),
            "isolated_width_build_records": [record for record in builds if record["stage"] in stages],
            "lookup_contracts": sizes[root if root in sizes else "typed"]["lookup_contracts"].get(f"bench_models::{root}"),
            "measurements": measurements, "same_case_tradeoffs": comparisons,
            "coverage": {"observed_whole_decode_pairs": len(comparisons),
                         "missing_whole_decode_pairs": missing_pairs, "missing_json_matchers": missing_matchers,
                         "isolated_width_build_observed": root in sizes},
        })
    return {
        "selection": metadata["workload_selection"], "thresholds_accepted": None,
        "complexity_qualifications": metadata["complexity_qualifications"],
        "evidence_binding": {
            "raw_samples": "samples.jsonl", "summary": "summary.json", "metadata": "metadata.json",
            "source_manifest_sha256": metadata["source_manifest_sha256"],
            "source_sha256": metadata["source_sha256"], "goose_sha256": metadata["goose_sha256"],
            "runtime_evidence_sha256": metadata["runtime_evidence_sha256"],
        },
        "review_basis": {
            "required_boundary_widths": list(THRESHOLD_WIDTHS), "additional_widths": [128],
            "threshold_unit": "accepted names including aliases: 8/64, not field count; widths 7/63 are at those boundaries",
            "profiles": list(THRESHOLD_PROFILES), "workspace_modes": ["cold", "reused"],
            "full_matrix_selected": metadata["complete_matrix_selected"],
            "measurement_status": metadata["measurement_status"],
            "coverage_scope": "every width reports missing same-case pairs and JSON matchers; smoke remains incomplete even when its selected cases finish",
            "comparison_scope": "whole generated decode versus independent handwritten linear decoder at identical width, fixture, format and workspace; matcher parsing is setup and matcher timing is not whole decode",
            "allocation_scope": "only observed maxima, preserving parse/codec/writer, cleanup and whole-worker scopes; no inferred allocation count, component peak sums or physical commitment",
            "build_scope": "isolated-width sizes and exact build records cover the executable containing both alternatives, not an isolated incremental matcher code-size or compile-time delta",
            "limitations": [
                "Widths vary the schema and accepted-name count; no forced alternative generated algorithm at an identical schema is measured.",
                "All wide field names have long common prefixes; no short-name control or universal crossover is established.",
                "Per-case quantile ratios compare observed distributions, not paired operation speedups, confidence intervals or statistical significance.",
                "A zero handwritten observation has a null ratio; missing measurements stay absent/null, never zero-filled.",
            ],
            "manual_review_required": [
                "Run and inspect the full matrix, raw repetitions, environment/source bindings and missing coverage.",
                "Review whole-decode median and tail tradeoffs by profile/mode/format alongside matcher timing, observed memory and isolated build/code costs.",
                "Explicitly approve or reject retaining the 8/64 accepted-name policy; there is no numeric acceptance rule or automatic composite winner.",
            ],
        },
        "interpretation": "Observed tradeoffs only; thresholds_accepted remains unapproved pending explicit full-measurement review.",
        "widths": widths,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--goose", type=Path, required=True)
    parser.add_argument("--cc", default="cc")
    parser.add_argument("--samples", type=int, default=9)
    parser.add_argument("--iterations", type=int, default=100)
    parser.add_argument("--worker-cpu", type=int, help="pin measured workers, keeping the /proc sampler on the remaining allowed CPUs")
    parser.add_argument("--elements", type=int, default=4096)
    parser.add_argument("--workloads", choices=("all", "smoke", "integer-sequence"), default="all")
    parser.add_argument("--references", choices=("all", "none"), default="all")
    parser.add_argument("--out", type=Path, default=ROOT / "bench" / "results")
    args = parser.parse_args()
    if platform.system() != "Linux":
        parser.error("wait4 RSS units, /proc observations and native linker recipe are Linux-only")
    if args.samples < 1 or args.iterations < 1 or not 1 <= args.elements <= 100000:
        parser.error("positive samples/iterations and 1..100000 elements required")
    affinity = os.sched_getaffinity(0)
    worker_prefix = []
    if args.worker_cpu is not None:
        if args.worker_cpu not in affinity or len(affinity) < 2:
            parser.error("--worker-cpu needs an allowed CPU and at least one other CPU for sampling")
        taskset = shutil.which("taskset")
        if not taskset:
            parser.error("--worker-cpu requires taskset")
        worker_prefix = [taskset, "-c", str(args.worker_cpu)]
    goose, out = args.goose.resolve(), args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    logs = out / "logs"
    logs.mkdir(exist_ok=True)
    builds = []
    executables = {}
    sizes = {}
    for name, source in (("dynamic", ROOT / "bench" / "main.goose"),
                         ("retention", ROOT / "bench" / "retention.goose"),
                         ("generator", ROOT / "derive" / "main.goose")):
        executables[name] = out / name
        sizes[name] = native(goose, args.cc, source, executables[name], logs, builds)
    executables["typed"], sizes["typed"] = typed_build(goose, args.cc, executables["generator"],
                                                     out / "typed", logs, builds)
    if args.workloads == "all":
        for count in FIELD_COUNTS:
            key = f"Wide{count}"
            executables[key], sizes[key] = typed_build(goose, args.cc, executables["generator"],
                out / key, logs, builds, [key])
    refs, ref_metadata = references(out, logs, builds) if args.references == "all" else ({}, {"selection": "none; focused native-only measurement, not complete independent-reference acceptance"})
    fixtures = workloads(args.elements, args.workloads)
    inputs = {}
    for fixture in fixtures:
        key = (fixture["workload"], fixture["format"])
        path = out / f"input.{key[0]}.{key[1]}"
        path.write_bytes(fixture["data"])
        inputs[key] = path
    tiny = out / "input.retained-tiny-64m.json"
    if args.workloads == "all":
        payload = b'{"tiny":"Ada"}'
        with tiny.open("wb") as stream:
            stream.write(payload)
            for _ in range(63):
                stream.write(b" " * (1024 * 1024))
            stream.write(b" " * (1024 * 1024 - len(payload)))
    metadata = {
        "invocation": [str(Path(__file__).resolve()), *os.sys.argv[1:]], "builds": builds, "code_sizes": sizes,
        "goose_version": subprocess.check_output([str(goose), "version"], text=True),
        "c_compiler_version": subprocess.check_output([args.cc, "--version"], text=True),
        "goose_sha256": sha(goose),
        "runtime_evidence_sha256": {name: sha(ROOT / name) for name in
            ("compiler/docs/reference.md", "compiler/src/runtime/runtime_threads.h",
             "compiler/src/runtime/runtime_impl.h", "compiler/src/runtime/runtime_ext.h",
             "compiler/src/runtime/runtime_os.h", "compiler/src/runtime_inline.h")},
        "source_sha256": {str(p.relative_to(ROOT)): sha(p) for folder in ("goose_wire", "derive", "bench", "fuzz")
            for p in sorted((ROOT / folder).rglob("*")) if p.is_file() and
            (p.suffix in (".goose", ".py", ".in", ".rs", ".go", ".cpp", ".toml") or
             p == ROOT / "bench/reference/simdjson.lock.json" or
             ROOT / "bench/reference/vendor/simdjson" in p.parents) and
            not any(part in (".git", "__pycache__", "target", "results", "generated", "verification",
                            "_goose_wire_generated", "build", "build-guided", "failures")
                    for part in p.relative_to(ROOT / folder).parts)},
        "python": platform.python_version(), "os": platform.platform(), "uname": list(platform.uname()),
        "cpuinfo": Path("/proc/cpuinfo").read_text(),
        "cpu_affinity": [args.worker_cpu] if worker_prefix else sorted(affinity),
        "sampler_affinity": sorted(affinity - {args.worker_cpu}),
        "frequency_scaling": {str(p): p.read_text().strip() for p in Path("/sys/devices/system/cpu").glob("cpu[0-9]*/cpufreq/scaling_governor")},
        "samples_per_case": args.samples, "iterations_per_sample": args.iterations,
        "workload_selection": args.workloads, "complete_matrix_selected": args.workloads == "all" and args.references == "all",
        "independent_references": ref_metadata,
        "memory_inputs": [{"path": str(tiny), "source_bytes": tiny.stat().st_size, "sha256": sha(tiny)}] if args.workloads == "all" else [],
        "policies": {
            "buffering": "all source files buffered before timing; stream row feeds 4096-byte slices to the completed-item visitor",
            "warmup": "Goose cold: none; reused: one untimed operation; reused-after-large: one untimed 2MiB Record. Independent references have the per-case backend-specific workspace policy",
            "timing": "each operation clocked separately; final-result verification, boundary reset/destruction, hashing and file IO outside native_ns; clock-call overhead and library-internal temporary cleanup included",
            "typed_encode": "parse+decode setup excluded per iteration; direct writer and encode_append output-copy included; model_tokens must stay zero",
            "generated_borrowed": "generated and handwritten const u8[:] fields use an explicit immutable InputLease and request-local RetainedTextOwner; eligible source spans borrow input, escaped text is retained separately; parser document payload copies remain",
            "handwritten": "manually authored one-pass linear name matcher/bitset constructor using the same parser and primitive decoders; concrete typed constructor boilerplate mechanically expanded from bench model declarations, not native derive",
            "syntax": "JSON goose_wire_json::validate, reclaiming completed values with strict UTF8/scalar/decoded-duplicate validation; no binary syntax-only proxy rows",
            "transform": "dynamic parse+same-format write; typed-transform parse+typed conversion+direct same-format encode",
            "strict_reference": "Rust self-describing decode includes one strict duplicate-validation pass plus typed/dynamic pass (reported two); Postcard one schema-directed pass",
            "rust_depth_scope": "reference rows limited to flat numeric arrays and flat Record, well below all depth budgets; no general deep-shape alignment asserted",
            "reference_result_check": "independent output exact bytes for shared integer/struct binary models; JSON semantic equality outside timing; invalid policy probes required before reference timing",
            "latency": "p50/p95/p99 use linear interpolation of raw individually clocked operations, NOT quantiles of batch averages; raw batch means and variance also retained",
            "native_memory": "GS_STACK_STATS enabled. /proc VmPeak is virtual AS high water; VmStk is sampled native C-stack mapping, not native stack commitment. wait4 RSS covers entire process including setup",
            "capacity_capability": "Actual simultaneous native allocation high-water and coherent post-cleanup live/usable/writable backing snapshots, with disjoint region records. Backing retention is not buffer spare capacity or physical residency; independent region peaks are never summed into a simultaneous peak",
            "capacity_source_evidence": ["compiler/src/runtime/runtime_threads.h", "compiler/src/runtime/runtime_impl.h", "compiler/src/runtime/runtime_ext.h", "compiler/src/runtime/runtime_os.h"],
            "cleanup_snapshot": "taken after library document/workspace reset and output clear, before snapshot/protocol serialization; file input, schema and sample bookkeeping remain live",
            "committed_bytes": "Runtime records Windows VirtualQuery commitment; Linux overcommit has no equivalent allocator commitment quantity and remains null with an explicit reason. RSS/VmPeak/logical bytes are never relabeled",
            "retention": "64MiB source remains buffered in both variants; source_bytes_required_by_result_lease measures lifetime obligation, not incremental RSS; owned result survives lease invalidation",
            "copies": "Actual timed native bulk-copy and bulk-move requested-byte deltas plus whole-worker bulk counters, including metadata and excluding scalar assignments/zero fill/foreign internals. Separate semantic payload-copy quantities are source-observed lower bounds, not bulk-counter aliases or a complete payload total",
            "acceleration": "Goose syntax uses a feed-local 64-byte structural index for chunks >=64, bounded SWAR8 ASCII classification and complete UTF-8 and escape runs. syntax-scalar uses the same grammar and scalar carries. No SIMD instruction claim. simdjson native/fallback implementation recorded independently",
        },
        "workloads": [{**{k: v for k, v in fixture.items() if k not in ("data", "expected", "canonical", "dynamic_expected")},
                       "source_bytes": len(fixture["data"]), "input_sha256": sha(inputs[(fixture["workload"], fixture["format"])])}
                      for fixture in fixtures],
    }
    metadata["complexity_qualifications"] = complexity_qualifications()
    metadata["source_manifest_sha256"] = hashlib.sha256(
        json.dumps(metadata["source_sha256"], sort_keys=True, separators=(",", ":")).encode()
    ).hexdigest()
    metadata["measurement_status"] = "not-completed"
    cases = []
    for fixture in fixtures:
        modes = ("cold", "reused")
        if fixture.get("root"):
            roots = [fixture["root"]] + ([fixture["borrowed_root"]] if fixture.get("borrowed_root") else [])
            for root in roots:
                ops = ["generated", "handwritten", "typed-encode", "typed-transform"]
                if root.startswith("Wide") and fixture["format"] == "json":
                    ops.append("matcher")
                for op in ops:
                    for mode in modes:
                        cases.append(("goose-typed", fixture, root, op, mode))
                if fixture["workload"] == "message-64" and ("record-large", fixture["format"]) in inputs:
                    cases.append(("goose-typed", fixture, root, "generated", "reused-after-large"))
            if fixture["format"] == "postcard":
                cases.extend(("goose-typed", fixture, fixture["root"], "dynamic-document", mode) for mode in modes)
            else:
                dynamic_ops = ["dynamic", "encode", "transform"]
                if fixture["format"] == "json":
                    dynamic_ops.extend(("syntax", "syntax-scalar"))
                cases.extend(("goose", fixture, "", op, mode) for op in dynamic_ops for mode in modes)
        else:
            ops = ["dynamic", "encode"]
            if fixture["format"] == "json":
                ops.extend(("syntax", "syntax-scalar"))
                if fixture["workload"] == "multi-mib-stream":
                    ops.append("stream")
            if fixture["format"] != "postcard":
                ops.append("transform")
            if "canonical" in fixture:
                ops.append("canonical")
            cases.extend(("goose", fixture, "", op, mode) for op in ops for mode in modes)
        if refs:
            shape = "record" if fixture.get("root") == "Record" else "sequence" if fixture["workload"] in ("integer-sequence", "large-integer-sequence") else None
            if shape:
                cases.extend(("rust", fixture, shape, op, mode) for op in ("decode", "encode") for mode in modes)
            if fixture["format"] == "json":
                shape = shape or "dynamic"
                cases.extend(("go-json-v2", fixture, shape, op, mode) for op in ("syntax", "decode", "encode") for mode in modes)
                cases.extend((backend, fixture, shape, op, mode)
                             for backend in ("msgspec", "glaze")
                             for op in ("decode", "encode") for mode in modes)
                cases.extend((backend, fixture, "dynamic", "dynamic", mode)
                             for backend in ("simdjson-native", "simdjson-fallback") for mode in modes)
                if not fixture.get("root"):
                    cases.extend(("rust", fixture, "dynamic", op, mode) for op in ("decode", "encode") for mode in modes)
    if args.workloads == "all":
        fixture = {"workload": "retained-tiny-64m", "format": "json", "data": None, "values": 1, "shape": "tiny text from 64MiB immutable source"}
        cases.extend(("goose-retention", fixture, "", op, "cold") for op in ("owned", "borrowed"))
    metadata["case_count"] = len(cases)
    metadata["expected_sample_records"] = args.samples * len(cases)
    metadata["case_matrix"] = [
        {"backend": backend, "workload": fixture["workload"], "format": fixture["format"],
         "root": root, "operation": operation, "workspace": mode,
         **semantic_contract(backend, root, operation, mode)}
        for backend, fixture, root, operation, mode in cases
    ]
    if worker_prefix:
        os.sched_setaffinity(0, metadata["sampler_affinity"])
    (out / "metadata.json").write_text(json.dumps(metadata, indent=2) + "\n")
    groups = {}
    raw_path = out / "samples.jsonl"
    with raw_path.open("w") as raw:
        for sample in range(args.samples):
            rotated = cases[sample % len(cases):] + cases[:sample % len(cases)]
            for backend, fixture, root, operation, mode in rotated:
                name, kind = fixture["workload"], fixture["format"]
                path = tiny if backend == "goose-retention" else inputs[(name, kind)]
                result = out / f"result.{backend}.{name}.{kind}.{root}.{operation}.{mode}"
                if backend == "goose":
                    command = [str(executables["dynamic"]), kind, operation, mode, str(path),
                               str(args.iterations), str(result), str(sample)]
                elif backend == "goose-typed":
                    binary = executables.get(root, executables["typed"])
                    prime = inputs[("record-large", kind)] if mode == "reused-after-large" else path
                    command = [str(binary), root, operation, mode, kind, str(path), str(args.iterations), str(result), str(prime), str(sample)]
                elif backend == "goose-retention":
                    command = [str(executables["retention"]), str(path), operation, str(args.iterations)]
                elif backend == "rust":
                    command = [str(refs["rust"]), kind, root, operation, mode, str(path), str(args.iterations), str(result)]
                elif backend == "go-json-v2":
                    command = [str(refs[backend]), root, operation, mode, str(path), str(args.iterations), str(result), str(sample)]
                elif backend in ("msgspec", "glaze"):
                    prefix = [str(ROOT / ".venv/bin/python")] if backend == "msgspec" else []
                    command = [*prefix, str(refs[backend]), root, operation, mode, str(path),
                               str(args.iterations), str(result), str(sample)]
                else:
                    command = [str(refs["simdjson"]), backend.removeprefix("simdjson-"), mode, str(path), str(args.iterations), str(result), str(sample)]
                record = measure(worker_prefix + command if worker_prefix else command)
                if backend == "goose-retention":
                    if record["checksum"] != 3 * args.iterations or record["source_bytes_required_by_result_lease"] != (64 * 1024 * 1024 if operation == "borrowed" else 0):
                        raise RuntimeError("retention ownership result mismatch")
                    actual = b""
                else:
                    actual = result.read_bytes()
                    if operation in ("syntax", "syntax-scalar", "dynamic", "dynamic-document", "stream", "matcher") and backend in ("goose", "goose-typed", "go-json-v2"):
                        expected = b""
                    elif backend == "goose-typed" or backend in ("rust", "msgspec", "glaze") and root == "record":
                        expected = fixture["expected"]
                    elif operation == "canonical":
                        expected = fixture["canonical"]
                    else:
                        expected = fixture.get("dynamic_expected", fixture["data"])
                    if backend in ("rust", "go-json-v2", "simdjson-native", "simdjson-fallback", "msgspec", "glaze") and kind == "json" and actual and expected:
                        if json.loads(actual) != json.loads(expected):
                            raise RuntimeError(f"reference semantic mismatch for {backend}/{name}/{operation}")
                    elif actual != expected:
                        raise RuntimeError(f"native exact output mismatch for {backend}/{name}/{kind}/{root}/{operation}/{mode}")
                    if backend == "goose" and operation == "dynamic" and record["endpoint_max"]["tokens"] != fixture["tokens"]:
                        raise RuntimeError("native token shape mismatch")
                    if backend == "goose-typed" and operation == "matcher" and record["checksum"] != fixture["matcher_checksum"] * args.iterations:
                        raise RuntimeError("generated matcher result mismatch")
                    if backend == "goose" and operation == "stream" and record["stream_items_consumed"] != fixture["values"] * args.iterations:
                        raise RuntimeError("completed-item stream result count mismatch")
                if (record["iterations"] != args.iterations or record["source_bytes"] != path.stat().st_size or
                        len(record["latencies_ns"]) != args.iterations or
                        any(not isinstance(value, int) or value < 0 for value in record["latencies_ns"]) or
                        sum(record["latencies_ns"]) != record["native_ns"] or record["native_ns"] <= 0):
                    raise RuntimeError("inconsistent raw native latency samples")
                record.update(backend=backend, workload=name, shape=fixture["shape"], format=kind,
                    root=root, operation=operation, workspace=mode, sample=sample,
                    values_per_operation=(len(json.loads(fixture["data"])) if operation == "matcher" else fixture["values"]),
                    input_sha256=sha(path), output_sha256=hashlib.sha256(actual).hexdigest(),
                    lexical_parser_passes_per_operation=record.get("parser_passes_per_operation",
                        0 if operation in ("encode", "typed-encode", "matcher", "canonical") else 1))
                record.update(semantic_contract(backend, root, operation, mode))
                record["source_manifest_sha256"] = metadata["source_manifest_sha256"]
                if backend == "goose-typed":
                    record["measurement_executable_sha256"] = sizes[root if root in sizes else "typed"]["executable_sha256"]
                if backend == "goose-typed" and record["writer_model_tokens"] != 0:
                    raise RuntimeError("direct typed writer materialized model tokens")
                record["unavailable_metrics"] = {
                    "native_c_stack_committed_bytes": "VmStk is a mapping observation, not physical commitment",
                    "semantic_payload_copy_bytes_total": "complete semantic payload-copy accounting is not exposed; measured native bulk requests are published separately",
                }
                record["native_c_stack_committed_bytes"] = None
                if backend.startswith("goose"):
                    publish_native_metrics(record)
                    record["copy_accounting_method"] = "timed native bulk-event deltas when exposed; semantic payload-copy fields are source-observed lower bounds, never a complete total"
                    payload = record.get("document_payload_bytes")
                    setup_only = operation in ("encode", "typed-encode", "canonical", "matcher")
                    record["parser_owned_payload_copy_bytes_lower_bound"] = 0 if setup_only else payload
                    record["setup_parser_owned_payload_copy_bytes_lower_bound"] = payload if setup_only else 0
                    record["direct_output_append_copy_bytes"] = len(actual) if backend == "goose-typed" and operation in ("typed-encode", "typed-transform") else 0
                    if backend == "goose-retention":
                        record["owned_result_payload_copy_bytes_lower_bound"] = record["result_payload_bytes"] if operation == "owned" else 0
                raw.write(json.dumps(record) + "\n")
                raw.flush()
                groups.setdefault((backend, name, kind, root, operation, mode), []).append(record)
    if len(groups) != len(cases) or any(len(records) != args.samples for records in groups.values()):
        raise RuntimeError("selected benchmark case/repetition matrix is incomplete or contains duplicate case identities")
    summary = []
    for (backend, name, kind, root, operation, mode), records in groups.items():
        latencies = [duration for record in records for duration in record["latencies_ns"]]
        means = [record["native_ns"] / args.iterations for record in records]
        seconds = sum(record["native_ns"] for record in records) / 1e9
        entry = {"backend": backend, "workload": name, "format": kind, "root": root, "operation": operation,
                 "workspace": mode, "samples": len(records), "operations": len(latencies),
                 "p50_ns": percentile(latencies, .50), "p95_ns": percentile(latencies, .95), "p99_ns": percentile(latencies, .99),
                 "batch_mean_ns_median": statistics.median(means),
                 "batch_mean_ns_sample_variance": statistics.variance(means) if len(means) > 1 else None,
                 "latency_ns_population_variance": statistics.pvariance(latencies),
                 "bytes_per_second": sum(r["source_bytes"] * args.iterations for r in records) / seconds,
                 "values_per_second": sum(r["values_per_operation"] * args.iterations for r in records) / seconds,
                 "bytes_per_second_basis": "wire input length per operation; matcher parsing is setup, so this is not scanned matcher bytes",
                 "semantic_contract": records[0]["semantic_task"],
                 "batch_mean_ns_by_sample": means,
                 "batch_mean_ns_sample_stdev": statistics.stdev(means) if len(means) > 1 else None,
                 "observed_metric_maxima": metric_maxima(records),
                 "max_process_peak_rss_bytes": max(r["process_peak_rss_bytes"] for r in records)}
        for field in ("process_peak_virtual_size_bytes", "process_max_observed_virtual_size_bytes",
                      "output_vec_high_water_capacity_bytes", "output_vec_retained_capacity_after_clear_bytes",
                      "parser_input_high_water_capacity_bytes", "parser_input_retained_capacity_bytes"):
            observed = [r[field] for r in records if r.get(field) is not None]
            if observed:
                entry[f"max_{field}"] = max(observed)
                entry[f"{field}_observed_samples"] = len(observed)
        runtime_stats = [stat for record in records for stat in record["runtime_memory_stats"]]
        entry["runtime_memory_record_count"] = len(runtime_stats)
        entry["runtime_region_memory_record_count"] = sum(len(record["runtime_region_memory_stats"]) for record in records)
        entry["runtime_region_scope"] = "OS-disjoint backing records; region historical highwater sums are not simultaneous worker or component peaks"
        entry["runtime_memory_unavailable_reasons"] = sorted({
            stat[field] for stat in runtime_stats
            for field in ("peak_unavailable_reason", "commit_unavailable_reason", "grow_buffer_capacity_unavailable_reason")
            if stat.get(field)
        })
        for field in ("data_stack_live_bytes", "data_stack_peak_bytes", "virtual_reserved_bytes",
                      "usable_reserved_bytes", "writable_mapped_bytes", "allocator_committed_bytes",
                      "retained_committed_suffix_bytes", "region_highwater_sum_bytes", "previously_used_suffix_bytes",
                      "native_bulk_copy_requested_bytes_total", "native_bulk_move_requested_bytes_total"):
            observed = [stat[field] for stat in runtime_stats if stat.get(field) is not None]
            entry[f"max_worker_{field}"] = max(observed) if observed else None
        for kind in ("copy", "move"):
            field = f"timed_native_bulk_{kind}_requested_bytes_total"
            entry[f"timed_native_bulk_{kind}_requested_bytes_per_operation"] = (
                sum(record[field] for record in records) / len(latencies)
                if all(field in record for record in records) else None
            )
        summary.append(entry)
    (out / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    metadata["measurement_status"] = "completed-selected-matrix"
    metadata["completed_sample_records"] = sum(len(records) for records in groups.values())
    metadata["reference_output_validation"] = "completed" if refs else "not-selected"
    (out / "thresholds.json").write_text(json.dumps(
        threshold_report(metadata, summary, groups), indent=2) + "\n")
    (out / "metadata.json").write_text(json.dumps(metadata, indent=2) + "\n")
    print(json.dumps({"raw_samples": str(raw_path), "sample_count": args.samples * len(cases),
                      "summary": str(out / "summary.json"), "complete_matrix_selected": metadata["complete_matrix_selected"]}))


if __name__ == "__main__":
    main()
