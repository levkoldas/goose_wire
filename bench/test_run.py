"""Artifact-pin and synthetic publication contracts, not benchmark evidence."""
import copy
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

from run import complexity_qualifications, metric_maxima, pinned_simdjson, publish_native_metrics, threshold_report


class SimdjsonArtifactPinTests(unittest.TestCase):
    def fixture(self, root):
        files = {}
        for filename in ("singleheader/simdjson.h", "singleheader/simdjson.cpp", "LICENSE", "LICENSE-MIT"):
            path = root / "bench/reference/vendor/simdjson" / filename
            path.parent.mkdir(parents=True, exist_ok=True)
            content = filename.encode()
            path.write_bytes(content)
            files[str(path.relative_to(root))] = {"sha256": hashlib.sha256(content).hexdigest()}
        lock = {"dependency": {"files": files}}
        (root / "bench/reference/simdjson.lock.json").write_text(json.dumps(lock))
        return lock

    def test_accepts_matching_artifact_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            lock = self.fixture(root)
            self.assertEqual(pinned_simdjson(root), lock)

    def test_rejects_each_corrupted_source_and_license(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for filename in self.fixture(root)["dependency"]["files"]:
                with self.subTest(filename=filename):
                    self.fixture(root)
                    (root / filename).write_bytes(b"corrupted")
                    with self.assertRaisesRegex(RuntimeError, "pinned simdjson source artifact mismatch"):
                        pinned_simdjson(root)

    def test_missing_artifact_does_not_become_an_optional_dependency(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for filename in self.fixture(root)["dependency"]["files"]:
                with self.subTest(filename=filename):
                    self.fixture(root)
                    (root / filename).unlink()
                    with self.assertRaises(FileNotFoundError):
                        pinned_simdjson(root)

    def test_repository_pin_matches_actual_vendored_bytes(self):
        pinned_simdjson()


class NativePublicationTests(unittest.TestCase):
    def record(self):
        return {
            "unavailable_metrics": {},
            "timed_native_bulk_copy_requested_bytes_total": 100,
            "timed_native_bulk_move_requested_bytes_total": 10,
            "native_memory_after_cleanup": {
                "schema": 1,
                "snapshot_scope": "calling_thread_before_snapshot_output_append",
                "data_stack_live_bytes": 10,
                "data_stack_peak_bytes": 110,
                "virtual_reserved_bytes": 8192,
                "retained_virtual_capacity_bytes": 4096,
                "retained_writable_capacity_bytes": 1024,
                "allocator_committed_bytes": None,
                "retained_committed_suffix_bytes": None,
                "previously_used_suffix_bytes": 135,
                "commit_unavailable_reason": "linux_overcommit_not_allocator_commitment",
                "native_bulk_copy_requested_bytes_total": 700,
                "native_bulk_move_requested_bytes_total": 30,
                "regions": [
                    {"live_bytes": 4, "highwater_bytes": 70,
                     "retained_virtual_capacity_bytes": 2048, "retained_writable_capacity_bytes": 512},
                    {"live_bytes": 6, "highwater_bytes": 75,
                     "retained_virtual_capacity_bytes": 2048, "retained_writable_capacity_bytes": 512},
                ],
            },
            "runtime_memory_stats": [{
                "data_stack_peak_bytes": 120,
                "data_stack_live_bytes": 40,
                "virtual_reserved_bytes": 8192,
                "usable_reserved_bytes": 4096,
                "writable_mapped_bytes": 2048,
                "previously_used_suffix_bytes": 50,
                "allocator_committed_bytes": None,
                "retained_committed_suffix_bytes": None,
                "commit_unavailable_reason": "linux_overcommit_not_allocator_commitment",
                "native_bulk_copy_requested_bytes_total": 900,
                "native_bulk_move_requested_bytes_total": 40,
                "native_bulk_scope": "whole_thread_program_including_setup_warmup_verification_reporting",
                "region_highwater_sum_bytes": 170,
            }],
            "runtime_region_memory_stats": [
                {"region_index": 0, "highwater_bytes": 80},
                {"region_index": 1, "highwater_bytes": 90},
            ],
        }

    def test_publishes_actual_simultaneous_peak_and_backing(self):
        record = self.record()
        publish_native_metrics(record)
        self.assertEqual(record["native_allocator_simultaneous_high_water_bytes_at_worker_report"], 120)
        self.assertNotEqual(record["native_allocator_simultaneous_high_water_bytes_at_worker_report"], 170)
        self.assertEqual(record["native_allocator_live_bytes_at_worker_report"], 40)
        self.assertEqual(record["native_allocator_retained_virtual_backing_bytes_at_worker_report"], 4096)
        self.assertEqual(record["native_allocator_retained_writable_backing_bytes_at_worker_report"], 2048)
        self.assertNotIn("aggregate_buffer_high_water_capacity_bytes", record)
        self.assertNotIn("aggregate_buffer_retained_capacity_after_cleanup_bytes", record)

    def test_cleanup_is_actual_snapshot_not_worker_exit_or_region_peak_sum(self):
        record = self.record()
        publish_native_metrics(record)
        self.assertEqual(record["native_allocator_simultaneous_high_water_bytes_at_cleanup"], 110)
        self.assertEqual(record["native_allocator_live_bytes_after_cleanup"], 10)
        self.assertEqual(record["native_allocator_retained_virtual_backing_bytes_after_cleanup"], 4096)
        self.assertEqual(record["native_allocator_retained_writable_backing_bytes_after_cleanup"], 1024)
        self.assertIsNone(record["native_allocator_committed_bytes_after_cleanup"])
        self.assertIn("input/schema/sample bookkeeping remain live", record["native_allocator_cleanup_scope"])

    def test_cleanup_requires_coherent_disjoint_region_measurements(self):
        record = self.record()
        record["native_memory_after_cleanup"]["retained_writable_capacity_bytes"] = 2048
        with self.assertRaises(RuntimeError):
            publish_native_metrics(record)

    def test_cleanup_does_not_fall_back_to_worker_exit_snapshot(self):
        record = self.record()
        del record["native_memory_after_cleanup"]
        with self.assertRaises(KeyError):
            publish_native_metrics(record)

    def test_native_bulk_counters_preserve_timed_cleanup_worker_order(self):
        record = self.record()
        record["timed_native_bulk_copy_requested_bytes_total"] = 701
        with self.assertRaises(RuntimeError):
            publish_native_metrics(record)

    def test_linux_cleanup_commitment_requires_real_reason(self):
        record = self.record()
        record["native_memory_after_cleanup"]["commit_unavailable_reason"] = ""
        with self.assertRaises(RuntimeError):
            publish_native_metrics(record)

    def test_separates_bulk_scope_from_semantic_payload_and_timed_scope(self):
        record = self.record()
        publish_native_metrics(record)
        self.assertEqual(record["native_bulk_copy_requested_bytes_total"], 900)
        self.assertEqual(record["native_bulk_move_requested_bytes_total"], 40)
        self.assertEqual(record["timed_native_bulk_copy_requested_bytes_total"], 100)
        self.assertEqual(record["timed_native_bulk_move_requested_bytes_total"], 10)
        self.assertIn("metadata", record["native_bulk_accounting_scope"])
        self.assertNotIn("payload_copy_bytes_total", record)
        self.assertNotIn("semantic_payload_copy_bytes_total", record)

    def test_keeps_linux_commitment_null_with_reason(self):
        record = self.record()
        publish_native_metrics(record)
        self.assertIsNone(record["native_allocator_committed_bytes_at_worker_report"])
        self.assertIsNone(record["native_allocator_retained_committed_suffix_bytes_at_worker_report"])
        self.assertEqual(record["unavailable_metrics"]["native_allocator_committed_bytes_at_worker_report"],
                         "linux_overcommit_not_allocator_commitment")

    def test_rejects_missing_actual_telemetry(self):
        record = self.record()
        del record["runtime_memory_stats"][0]["data_stack_peak_bytes"]
        with self.assertRaises(KeyError):
            publish_native_metrics(record)

    def test_does_not_sum_different_worker_lifetime_peaks(self):
        record = self.record()
        record["runtime_memory_stats"].append(copy.deepcopy(record["runtime_memory_stats"][0]))
        with self.assertRaises(RuntimeError):
            publish_native_metrics(record)

    def test_summary_retains_published_measurements(self):
        record = self.record()
        publish_native_metrics(record)
        maxima = metric_maxima([record])
        self.assertEqual(maxima["native_allocator_simultaneous_high_water_bytes_at_worker_report"], 120)
        self.assertEqual(maxima["native_bulk_copy_requested_bytes_total"], 900)
        self.assertNotIn("native_allocator_committed_bytes_at_worker_report", maxima)


class ThresholdPublicationTests(unittest.TestCase):
    def inputs(self):
        metadata = {
            "code_sizes": {"typed": {"executable_sha256": "typed-executable", "lookup_contracts": {}}},
            "builds": [], "workloads": [], "samples_per_case": 2, "iterations_per_sample": 3,
            "source_manifest_sha256": "source-bundle", "source_sha256": {"goose_wire/name_index.goose": "source"},
            "goose_sha256": "compiler", "runtime_evidence_sha256": {"runtime": "runtime-source"},
            "complexity_qualifications": complexity_qualifications(), "workload_selection": "smoke",
            "complete_matrix_selected": False, "measurement_status": "completed-selected-matrix",
        }
        return metadata, [], {}

    def add_case(self, inputs, operation, count=7, profile="ordered", kind="json", mode="cold", value=10):
        metadata, summary, groups = inputs
        workload = f"wide-{count}-{profile}"
        if not any(item["workload"] == workload and item["format"] == kind for item in metadata["workloads"]):
            metadata["workloads"].append({"workload": workload, "format": kind,
                                         "input_sha256": workload + kind, "source_bytes": 100})
        entry = {
            "backend": "goose-typed", "workload": workload, "format": kind, "root": f"Wide{count}",
            "operation": operation, "workspace": mode, "samples": 2, "operations": 6,
            "p50_ns": value, "p95_ns": value * 2, "p99_ns": value * 3,
            "batch_mean_ns_median": value, "bytes_per_second": value * 100, "values_per_second": value,
            "max_process_peak_rss_bytes": value * 1024, "observed_metric_maxima": {},
        }
        summary.append(entry)
        key = ("goose-typed", workload, kind, f"Wide{count}", operation, mode)
        groups[key] = [{
            "sample": sample, "iterations": 3, "input_sha256": workload + kind, "source_bytes": 100,
            "source_manifest_sha256": "source-bundle", "measurement_executable_sha256": "typed-executable",
        } for sample in range(2)]
        return entry, groups[key]

    def test_joins_same_case_tail_matcher_and_raw_bindings(self):
        inputs = self.inputs()
        generated, _ = self.add_case(inputs, "generated", value=12)
        self.add_case(inputs, "handwritten", value=10)
        matcher, _ = self.add_case(inputs, "matcher", value=2)
        generated["observed_metric_maxima"]["parse_component_peak_logical_bytes.decoded_text"] = 24
        report = threshold_report(*inputs)
        width = report["widths"][0]
        tradeoff = width["same_case_tradeoffs"][0]
        self.assertEqual(tradeoff["whole_decode_metrics"]["p99_ns"],
                         {"generated": 36, "handwritten": 30, "generated_minus_handwritten": 6,
                          "generated_over_handwritten": 1.2})
        self.assertEqual(tradeoff["matcher"]["summary"], matcher)
        self.assertEqual(tradeoff["generated_raw_samples"]["sample_ids"], [0, 1])
        self.assertEqual(tradeoff["generated_raw_samples"]["input_sha256"], "wide-7-orderedjson")
        self.assertEqual(tradeoff["generated_raw_samples"]["executable_sha256"], "typed-executable")
        self.assertEqual(report["evidence_binding"]["source_manifest_sha256"], "source-bundle")
        metric = tradeoff["observed_metric_maxima"]["parse_component_peak_logical_bytes.decoded_text"]
        self.assertEqual(metric, {"generated": 24, "handwritten": None, "generated_minus_handwritten": None})
        self.assertIsNone(report["thresholds_accepted"])

    def test_never_pairs_different_width_profile_format_or_workspace(self):
        for other in ({"count": 8}, {"profile": "alias"}, {"kind": "cbor"}, {"mode": "reused"}):
            with self.subTest(other=other):
                inputs = self.inputs()
                self.add_case(inputs, "generated")
                self.add_case(inputs, "handwritten", **other)
                report = threshold_report(*inputs)
                self.assertFalse(any(width["same_case_tradeoffs"] for width in report["widths"]))
                self.assertTrue(report["widths"][0]["coverage"]["missing_whole_decode_pairs"])

    def test_rejects_repetition_or_input_source_and_executable_mismatches(self):
        for field, value in (("sample", 0), ("iterations", 2), ("input_sha256", "other-input"),
                             ("source_bytes", 99), ("source_manifest_sha256", "other-source"),
                             ("measurement_executable_sha256", "other-executable")):
            with self.subTest(field=field):
                inputs = self.inputs()
                _, records = self.add_case(inputs, "generated")
                self.add_case(inputs, "handwritten")
                records[1][field] = value
                with self.assertRaises(RuntimeError):
                    threshold_report(*inputs)

    def test_preserves_zero_observation_without_inventing_ratio_or_missing_memory(self):
        inputs = self.inputs()
        self.add_case(inputs, "generated")
        handwritten, _ = self.add_case(inputs, "handwritten", value=0)
        handwritten["observed_metric_maxima"]["codec_peak_scratch_bytes"] = 0
        tradeoff = threshold_report(*inputs)["widths"][0]["same_case_tradeoffs"][0]
        self.assertIsNone(tradeoff["whole_decode_metrics"]["p50_ns"]["generated_over_handwritten"])
        self.assertEqual(tradeoff["observed_metric_maxima"]["codec_peak_scratch_bytes"],
                         {"generated": None, "handwritten": 0, "generated_minus_handwritten": None})

    def test_completed_smoke_keeps_missing_sweep_and_isolated_builds_explicit(self):
        inputs = self.inputs()
        self.add_case(inputs, "generated")
        self.add_case(inputs, "handwritten")
        report = threshold_report(*inputs)
        self.assertFalse(report["review_basis"]["full_matrix_selected"])
        self.assertEqual(report["review_basis"]["measurement_status"], "completed-selected-matrix")
        self.assertEqual(report["widths"][0]["coverage"]["observed_whole_decode_pairs"], 1)
        self.assertEqual(len(report["widths"][0]["coverage"]["missing_whole_decode_pairs"]), 25)
        self.assertEqual(len(report["widths"][0]["coverage"]["missing_json_matchers"]), 8)
        self.assertIsNone(report["widths"][0]["isolated_width_build"])
        self.assertFalse(report["widths"][0]["coverage"]["isolated_width_build_observed"])
        self.assertFalse(report["widths"][2]["same_case_tradeoffs"])

    def test_isolated_width_uses_its_own_executable_manifest_and_build_records(self):
        inputs = self.inputs()
        _, generated = self.add_case(inputs, "generated")
        _, handwritten = self.add_case(inputs, "handwritten")
        inputs[0]["code_sizes"]["Wide7"] = {
            "executable_sha256": "wide7-executable", "executable_bytes": 1234,
            "lookup_contracts": {"bench_models::Wide7": [{"algorithm": "linear"}]},
        }
        inputs[0]["builds"] = [{"stage": "Wide7-cc", "wall_seconds": 0.25},
                               {"stage": "Wide8-cc", "wall_seconds": 0.5}]
        with self.assertRaises(RuntimeError):
            threshold_report(*inputs)
        for record in generated + handwritten:
            record["measurement_executable_sha256"] = "wide7-executable"
        width = threshold_report(*inputs)["widths"][0]
        self.assertEqual(width["lookup_contracts"], [{"algorithm": "linear"}])
        self.assertEqual(width["isolated_width_build"]["executable_bytes"], 1234)
        self.assertEqual(width["isolated_width_build_records"], [{"stage": "Wide7-cc", "wall_seconds": 0.25}])
        self.assertTrue(width["coverage"]["isolated_width_build_observed"])




if __name__ == "__main__":
    unittest.main()
