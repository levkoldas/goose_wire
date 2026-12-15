#!/usr/bin/env python3
"""Command-level describe-types conformance; pass the newly built compiler."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: python3 compiler-conformance/describe_types_test.py path/to/goose")
    compiler = str(Path(sys.argv[1]).resolve())
    fixtures = Path(__file__).resolve().parent
    with tempfile.TemporaryDirectory(prefix="goose-describe-types-") as directory:
        work = Path(directory)
        for name in ("models.goose", "dependency.goose", "expanding.goose", "invalid_default.goose"):
            shutil.copyfile(fixtures / name, work / name)

        def run(*args, success=True):
            result = subprocess.run([compiler, *args], cwd=work, text=True,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            assert (result.returncode == 0) == success, (args, result.returncode, result.stdout, result.stderr)
            return result

        args = ["describe-types", "models.goose", "--offline", "--schema", "goose.describe-types/1"]
        roots = ["model::Shapes", "model::Defaults", "model::Box<u8>", "model::Box<u16>",
                 "model::Selected", "model::GenericDefault<u16>", "model::Event..", "model::RefOnce<u8>",
                 "model::Shared<u8>", "model::Cascade<u8,u8,u8>", "model::Reset<u8>"]
        for root in roots:
            args.extend(["--type", root])
        args.extend(["--callable", "model::adapter"])
        first = run(*args)
        second = run(*args)
        assert first.stdout == second.stdout, "export is not byte-deterministic"
        assert "DEFAULT_HOOK_EXECUTED" not in first.stdout, "export executed a default hook"
        graph = json.loads(first.stdout)
        assert graph["schema_revision"] == 1
        assert graph["schema"] == "goose.describe-types/1"
        assert len(graph["compiler_commit"]) == 40
        assert graph["target"]["pointer_bits"] in (32, 64)
        assert graph["digest_algorithm"] == "fnv1a64"
        types = {item["id"]: item for item in graph["types"]}
        assert set(types) == set(range(len(types)))
        assert len(graph["roots"]) == len(roots)
        assert graph["roots"] == sorted(graph["roots"])
        keys = [item["ordering_key"] for item in graph["types"]]
        assert keys == sorted(set(keys))
        canonical = ["import .models;"]
        canonical.extend(f"type ExportedType_{i} = {record['spelling']};"
                         for i, record in enumerate(graph["types"]) if record["kind"] != "unit")
        (work / "spellings.goose").write_text("\n".join(canonical), encoding="utf-8")
        run("check", "spellings.goose", "--offline")
        for record in graph["types"]:
            for key in ("element", "pointee", "enum"):
                if key in record:
                    assert record[key] in types
            for key in ("arguments", "results"):
                for ref in record.get(key, []):
                    assert ref in types
            for fields in [record.get("fields", [])] + [v["fields"] for v in record.get("variants", [])]:
                assert [f["index"] for f in fields] == list(range(len(fields)))
                for field in fields:
                    assert field["type"] is None or field["type"] in types
                    assert field["source"]["end_line"] >= field["source"]["line"]
        shapes = next(t for t in types.values() if t.get("origin") == "model::Shapes")
        assert shapes["placement"] == "root"
        fields = {f["name"]: types[f["type"]] for f in shapes["fields"]}
        assert fields["fixed"]["array_kind"] == "fixed" and fields["fixed"]["extent"] == 3
        assert fields["limited"]["array_kind"] == "limited" and fields["limited"]["extent"] == 255
        assert fields["dynamic_capacity"]["extent"] is None
        assert fields["sized"]["length_storage"] == "varint"
        assert fields["grow"]["array_kind"] == "grow"
        assert fields["grow_shrink"]["array_kind"] == "grow_shrink"
        assert fields["borrowed"]["kind"] == "slice" and fields["borrowed"]["const"]
        assert fields["relative"]["offset_storage"] == "u32" and fields["relative"]["optional"]
        assert fields["frozen"]["const"]
        assert fields["imported"]["origin"] == "dependency::Record"
        event = next(t for t in types.values() if t.get("origin") == "model::Event")
        assert event["storage"] == "variable"
        assert [(v["index"], v["name"], v["payload"]) for v in event["variants"]] == [
            (0, "None", "unit"), (1, "Empty", "struct"), (2, "Number", "struct"), (3, "Text", "struct")]
        boxes = [t for t in types.values() if t.get("origin") == "model::Box" and not t["const"]]
        assert {types[t["arguments"][0]]["storage"] for t in boxes} == {"u8", "u16", "u32"}
        # A constructor can wrap a different formal parameter (even when
        # both bind to the same concrete node), or a constant. Follow the
        # actual exported edges all the way to the stabilizing self-loop.
        for name, expected in (
            ("Shift", [(0, 0), (1, 0)]),
            ("Cascade", [(0, 0, 0), (1, 1, 0), (2, 1, 0)]),
            ("Reset", [(0,), (1,)]),
        ):
            instances = [t for t in types.values() if t.get("origin") == f"model::{name}"]
            assert len(instances) == len(expected), instances
            current = next(t for t in instances if all(types[a].get("storage") == "u8" for a in t["arguments"]))
            for depths in expected:
                assert len(current["arguments"]) == len(depths)
                for arg, depth in zip(current["arguments"], depths):
                    for _ in range(depth):
                        arg = types[arg]["element"]
                    assert types[arg]["storage"] == "u8"
                payload = current["variants"][1] if name == "Cascade" else current
                ref = types[payload["fields"][0]["type"]]
                assert ref["optional"]
                following = types[ref["pointee"]]
                assert following in instances
                if depths == expected[-1]:
                    assert following["id"] == current["id"]
                current = following
        assert len(graph["callables"]) == 2
        assert all(c["name"] == "model::adapter" and len(c["arguments"]) == len(c["results"]) == 1
                   for c in graph["callables"])
        for callable_ in graph["callables"]:
            assert callable_["effects"]["declaration"] == "goose-static-effects"
            assert all(ref in types for ref in callable_["arguments"] + callable_["results"])
        defaults = [f["default"] for t in types.values() for f in t.get("fields", []) if f["default"]]
        assert len(defaults) == 4
        assert any(d["written"] == "dep::initial()" for d in defaults)
        assert any(d["written"] == "next_default()" for d in defaults)
        assert all(d["helper_arguments"] == [] and len(d["helper_results"]) == 1 for d in defaults)
        helper_sources = {d["helper_name"]: d["helper_source"] for d in defaults}
        wrappers = []
        for index, default in enumerate(defaults):
            parameters = ", ".join(types[i]["spelling"] for i in default["type_arguments"])
            call = default["helper_name"] + ("<" + parameters + ">" if parameters else "") + "()"
            wrappers.append(f"fn validate_default_{index}() {{ let value = {call}; }}")
        (work / "helpers.goose").write_text("import .models;\n" + "\n".join(helper_sources.values()) +
                                            "\n" + "\n".join(wrappers), encoding="utf-8")
        run("check", "helpers.goose", "--offline")
        dependencies = {d["module"]: d["digest"] for d in graph["dependencies"]}
        assert "models.goose" in dependencies and any(p.endswith("dependency.goose") for p in dependencies)
        (work / "dependency.goose").write_text((work / "dependency.goose").read_text() + "\n// changed input\n")
        changed = json.loads(run(*args).stdout)
        updated = {d["module"]: d["digest"] for d in changed["dependencies"]}
        assert dependencies != updated, "imported input changes must change dependency digests"
        json_diagnostics = run(*args, "--diagnostics", "json")
        json.loads(json_diagnostics.stdout)
        json.loads(json_diagnostics.stderr)
        failures = [
            (["describe-types", "models.goose"], "--type"),
            (["describe-types", "models.goose", "--type", "model::Missing"], "unknown type"),
            (["describe-types", "models.goose", "--type", "model::Box"], "type argument"),
            (["describe-types", "models.goose", "--type", "model::Handle"], "linear ownership"),
            (["describe-types", "models.goose", "--type", "model::counter"], "coroutine frames"),
            (["describe-types", "models.goose", "--type", "i64", "--callable", "model::counter"], "not a synchronous callable"),
            (["describe-types", "models.goose", "--type", "i64; print(1)"], "complete exported type"),
            (["describe-types", "models.goose", "--type", "i64", "--schema", "goose.describe-types/2"], "unsupported schema"),
            (["describe-types", "models.goose", "--type", "i64", "--callable", "model::generic_adapter"], "concrete typed parameters"),
            (["describe-types", "models.goose", "--type", "i64", "--callable", "model::absent"], "unknown callable"),
            (["describe-types", "models.goose", "--type", "i64", "--target", "other"], "unsupported option"),
            (["describe-types", "expanding.goose", "--type", "expanding::Grow<u8>"], "expanding generic type graph"),
            (["describe-types", "invalid_default.goose", "--type", "invalid_default::Model<u8>"], "missing_default_factory"),
        ]
        for command, message in failures:
            result = run(*command, success=False)
            assert result.stdout == "", (command, "partial metadata escaped on failure", result.stdout)
            assert message in result.stderr, (command, message, result.stderr)
        for root, field, next_type in (
            ("Rotate<u8, u16>", "advance", "Rotate<u16[], u8>"),
            ("Hidden<u8>", "wrapped", "Hidden<u8[]>"),
            ("Indirect<u8>", "wrapped", "Indirect<u8[]>"),
        ):
            result = run("describe-types", "expanding.goose", "--offline", "--type",
                         f"expanding::{root}", success=False)
            assert result.returncode > 0 and not result.stdout
            assert "expanding generic type graph" in result.stderr, result.stderr
            assert root in result.stderr and next_type in result.stderr, result.stderr
            assert f"originating field {field} at expanding.goose:" in result.stderr, result.stderr
    print("describe-types conformance passed")


if __name__ == "__main__":
    main()
