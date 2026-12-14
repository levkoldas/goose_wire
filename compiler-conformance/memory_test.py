#!/usr/bin/env python3
"""Measured allocator facts, cached/rewound generated tops, and runtime-mode consistency.

Uses a GNU-compatible C compiler. No RSS or logical payload length is treated as
commit. Direct C expectations are exact; generated fixtures also exercise root
fields, transient return construction, worker globals and worker arguments.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile


PREFIX = "goose memory stats: "


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", type=Path)
    parser.add_argument("--cc", default=os.environ.get("CC", "cc"))
    parser.add_argument("--output", type=Path, default=Path("artifacts/memory-conformance.json"))
    args = parser.parse_args()
    compiler = args.compiler.resolve()
    directory = Path(__file__).resolve().parent
    cc = shlex.split(args.cc)
    libraries = [] if sys.platform == "win32" else ["-lm", "-pthread"]
    if sys.platform.startswith("linux"):
        libraries.append("-ldl")
    report = {"passed": False, "compiler_sha256": hashlib.sha256(compiler.read_bytes()).hexdigest(),
              "sources": {name: hashlib.sha256((directory / name).read_bytes()).hexdigest()
                          for name in ("memory_runtime.c", "memory_builder.c", "memory_generated.goose")},
              "commands": [], "measurements": [], "region_measurements": [], "phase_measurements": []}

    def run(command, *, success=True):
        command = [str(item) for item in command]
        result = subprocess.run(command, capture_output=True, text=True, timeout=300)
        report["commands"].append({"command": command, "returncode": result.returncode,
                                   "stdout": result.stdout, "stderr": result.stderr,
                                   "expected_success": success})
        if (result.returncode == 0) != success:
            raise RuntimeError(f"memory conformance unexpected exit: {command}\n{result.stdout}{result.stderr}")
        return result

    def measurements(result, *, enabled):
        records = [json.loads(line[len(PREFIX):]) for line in result.stderr.splitlines()
                   if line.startswith(PREFIX)]
        if not records:
            raise AssertionError("memory conformance: missing measured allocator record")
        for item in records:
            assert item["schema"] == 1
            assert item["virtual_reserved_bytes"] >= item["usable_reserved_bytes"]
            assert item["usable_reserved_bytes"] >= item["data_stack_live_bytes"]
            if enabled:
                assert item["data_stack_peak_bytes"] >= item["data_stack_live_bytes"]
                assert not item["peak_unavailable_reason"]
                assert item["native_bulk_copy_requested_bytes_total"] >= 0
                assert item["native_bulk_move_requested_bytes_total"] >= 0
                assert item["region_highwater_sum_bytes"] >= item["data_stack_peak_bytes"]
                assert item["previously_used_suffix_bytes"] == (
                    item["region_highwater_sum_bytes"] - item["data_stack_live_bytes"])
            else:
                assert item["data_stack_peak_bytes"] is None and item["peak_unavailable_reason"]
                assert item["native_bulk_copy_requested_bytes_total"] is None
                assert item["native_bulk_move_requested_bytes_total"] is None
                assert item["region_highwater_sum_bytes"] is None
                assert item["previously_used_suffix_bytes"] is None
            if sys.platform == "win32":
                assert item["allocator_committed_bytes"] is not None
                assert not item["commit_unavailable_reason"]
                assert item["retained_committed_suffix_bytes"] <= item["allocator_committed_bytes"]
            else:
                assert item["allocator_committed_bytes"] is None
                assert item["retained_committed_suffix_bytes"] is None
                assert item["commit_unavailable_reason"]
                assert item["writable_mapped_bytes"] == item["usable_reserved_bytes"]
            assert item["grow_buffer_capacity_model"] == "exact_stack_bump_no_geometric_spare"
            assert item["grow_buffer_spare_capacity_bytes"] == 0
            assert "grow_buffer_capacity_bytes" not in item
            assert "grow_buffer_retained_capacity_bytes" not in item
            assert "grow_buffer_capacity_unavailable_reason" not in item
            region_prefix = "goose region memory stats: "
            regions = [json.loads(line[len(region_prefix):]) for line in result.stderr.splitlines()
                       if line.startswith(region_prefix)]
            regions = [region for region in regions if region["thread_id"] == item["thread_id"]]
            assert len(regions) == item["regions"]
            ranges = sorted((region["base"], region["base"] + region["virtual_reserved_bytes"])
                            for region in regions)
            assert all(left[1] <= right[0] for left, right in zip(ranges, ranges[1:]))
            assert sum(region["live_bytes"] for region in regions) == item["data_stack_live_bytes"]
            assert sum(region["retained_virtual_capacity_bytes"] for region in regions) == (
                item["usable_reserved_bytes"])
            assert sum(region["retained_writable_capacity_bytes"] for region in regions) == (
                item["writable_mapped_bytes"])
            if enabled:
                assert sum(region["highwater_bytes"] for region in regions) == (
                    item["region_highwater_sum_bytes"])
            else:
                assert all(region["highwater_bytes"] is None for region in regions)
            report["region_measurements"].extend(regions)
        report["measurements"].extend(records)
        return records

    def phase_measurements(result, expected_live, expected_output):
        prefix = "memory phase snapshot: "
        lines = result.stdout.splitlines()
        observations = [json.loads(line[len(prefix):]) for line in lines if line.startswith(prefix)]
        assert [line for line in lines if not line.startswith(prefix)] == [expected_output]
        assert len(observations) == len(expected_live)
        for observation, live in zip(observations, expected_live):
            assert observation["schema"] == 1
            assert observation["snapshot_scope"] == "calling_thread_before_snapshot_output_append"
            assert observation["data_stack_live_bytes"] == live
            assert observation["data_stack_peak_bytes"] >= live
            regions = observation["regions"]
            assert [region["region_index"] for region in regions] == list(range(len(regions)))
            assert sum(region["live_bytes"] for region in regions) == live
            assert sum(region["highwater_bytes"] for region in regions) == observation["region_highwater_sum_bytes"]
            assert sum(region["retained_virtual_capacity_bytes"] for region in regions) == observation["usable_reserved_bytes"]
            assert observation["retained_virtual_capacity_bytes"] == observation["usable_reserved_bytes"]
            assert sum(region["retained_writable_capacity_bytes"] for region in regions) == observation["writable_mapped_bytes"]
            assert observation["retained_writable_capacity_bytes"] == observation["writable_mapped_bytes"]
            ranges = sorted((region["base"], region["base"] + region["virtual_reserved_bytes"]) for region in regions)
            assert all(left[1] <= right[0] for left, right in zip(ranges, ranges[1:]))
            if sys.platform == "win32":
                assert sum(region["allocator_committed_bytes"] for region in regions) == observation["allocator_committed_bytes"]
                assert sum(region["retained_committed_suffix_bytes"] for region in regions) == observation["retained_committed_suffix_bytes"]
                assert not observation["commit_unavailable_reason"]
            else:
                assert observation["allocator_committed_bytes"] is None
                assert observation["retained_committed_suffix_bytes"] is None
                assert observation["commit_unavailable_reason"]
                assert all(region["allocator_committed_bytes"] is None for region in regions)
            report["phase_measurements"].append({"expected_live_bytes": live, "observation": observation})

    try:
        with tempfile.TemporaryDirectory(prefix="memory-conformance-") as temporary:
            root = Path(temporary)
            suffix = ".exe" if sys.platform == "win32" else ""
            direct = directory / "memory_runtime.c"
            builder = directory / "memory_builder.c"
            runtime_c = root / "memory_emitted_runtime.c"
            run([compiler, "--emit-runtime", runtime_c])
            for optimization in ("-O0", "-O2"):
                for enabled in (0, 1):
                    flags = [optimization, f"-DGS_STACK_STATS={enabled}"]
                    runtime_object = root / f"memory_runtime_{enabled}_{optimization[1:]}.o"
                    run(cc + flags + ["-DMEMORY_RUNTIME_OBJECT=1", "-c", direct, "-o", runtime_object])
                    for separate in (False, True):
                        app = root / (f"memory_direct_{enabled}_{int(separate)}_{optimization[1:]}" + suffix)
                        sources = [direct, builder]
                        if separate:
                            sources.append(runtime_object)
                        run(cc + flags + (["-DGS_SEPARATE_RUNTIME=1"] if separate else [])
                            + sources + ["-o", app] + libraries)
                        result = run([app])
                        phase_measurements(result, [0] if enabled else [], "memory runtime conformance passed")
                        records = measurements(result, enabled=bool(enabled))
                        assert len(records) == 1 and records[0]["data_stack_live_bytes"] == 0
                        if enabled:
                            assert records[0]["data_stack_peak_bytes"] == 4 << 20
                # An instrumented program must not link to a noninstrumented runtime.
                mismatch = run(cc + [optimization, "-DGS_STACK_STATS=1", "-DGS_SEPARATE_RUNTIME=1",
                                     direct, builder, root / f"memory_runtime_0_{optimization[1:]}.o",
                                     "-o", root / ("memory_mismatch" + suffix)] + libraries, success=False)
                assert "gs_stack_stats_change" in mismatch.stderr
                for separate in (False, True):
                    generated = root / f"memory_generated_{int(separate)}.c"
                    run([compiler, "-o", generated] + ([] if separate else ["--standalone"])
                        + [directory / "memory_generated.goose", "--offline"])
                    app = root / (f"memory_generated_{int(separate)}_{optimization[1:]}" + suffix)
                    sources = [generated, runtime_c] if separate else [generated]
                    run(cc + [optimization, "-DGS_STACK_STATS=1", "-DGS_STACK_RESERVE=(64ull<<20)"]
                        + sources + ["-o", app] + libraries)
                    result = run([app])
                    phase_measurements(result, [1003, 3], "memory generated conformance passed")
                    records = measurements(result, enabled=True)
                    assert len(records) == 2
                    by_thread = {record["thread_id"]: record for record in records}
                    assert by_thread[-1]["data_stack_live_bytes"] == 3
                    assert by_thread[0]["data_stack_live_bytes"] == 8
                    assert all(record["data_stack_peak_bytes"] >= 20000 for record in records)
        report["passed"] = True
    finally:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    print("memory allocator conformance passed")


if __name__ == "__main__":
    main()
