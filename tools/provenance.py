#!/usr/bin/env python3
"""Validate discovered input locks and inventory the exact local native sources."""
import argparse
import hashlib
import importlib.metadata
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]


class PrerequisiteError(RuntimeError):
    pass


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":")).encode()


def sha256(path):
    with Path(path).open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256")
    return digest.hexdigest()


def digest(value):
    return hashlib.sha256(canonical(value)).hexdigest()


def required(path):
    path = Path(path)
    if not path.is_file():
        raise PrerequisiteError(f"missing required file: {path}")
    return path


def capture(command, *, cwd=ROOT, env=None):
    return subprocess.check_output([str(arg) for arg in command], cwd=cwd, env=env)


def inventory(directory, paths=None):
    directory = Path(directory)
    if not directory.is_dir():
        raise PrerequisiteError(f"missing required directory: {directory}")
    candidates = directory.rglob("*") if paths is None else (directory / name for name in paths)
    rows = []
    for path in candidates:
        relative = path.relative_to(directory)
        if ".git" in relative.parts:
            continue
        if path.is_file():
            rows.append({"path": relative.as_posix(), "sha256": sha256(path)})
        elif paths is not None:
            raise PrerequisiteError(f"source inventory member is missing or not a file: {path}")
    rows.sort(key=lambda row: row["path"])
    return {"sha256": digest(rows), "file_count": len(rows), "files": rows}


def repository(directory):
    """Hash actual source bytes without inspecting applied-change state."""
    directory = Path(directory)
    head = capture(["git", "rev-parse", "HEAD"], cwd=directory).decode().strip()
    base_tree = capture(["git", "rev-parse", "HEAD^{tree}"], cwd=directory).decode().strip()
    names = capture(["git", "ls-files", "--cached", "--others", "--exclude-standard", "-z"], cwd=directory)
    paths = sorted(set(os.fsdecode(name) for name in names.split(b"\0") if name))
    existing = [name for name in paths if (directory / name).is_file()]
    result = inventory(directory, existing)
    identity = {"base_commit": head, "base_tree": base_tree,
                "actual_source_tree_sha256": result["sha256"]}
    result.update({"head": head, "base_tree": base_tree,
                   "local_source_identity": identity, "local_source_sha256": digest(identity)})
    return result


def python_dependencies(lock):
    if platform.python_implementation() != lock["implementation"] or platform.python_version() != lock["version"]:
        raise PrerequisiteError(f"Python must be {lock['implementation']} {lock['version']}; use .venv/bin/python")
    found = {}
    for distribution in importlib.metadata.distributions():
        name = distribution.metadata["Name"].lower().replace("_", "-")
        rows = []
        for member in distribution.files or []:
            if member.suffix == ".pyc" or "__pycache__" in member.parts:
                continue
            location = Path(distribution.locate_file(member))
            if not location.is_file():
                raise PrerequisiteError(f"installed {name} file is missing: {location}")
            rows.append({"path": str(member), "sha256": sha256(location)})
        rows.sort(key=lambda item: item["path"])
        found[name] = {"version": distribution.version, "sha256": digest(rows), "files": rows}
    actual = {name: item["version"] for name, item in found.items()}
    if actual != lock["distributions"]:
        raise PrerequisiteError(f"installed Python distributions differ from requirements.lock.json: {actual}")
    return found


def toolchain(lock):
    if platform.system() != lock["system"] or platform.machine() != lock["machine"]:
        raise PrerequisiteError(f"native recipe requires {lock['system']} {lock['machine']}")
    tools = {}
    for name, entry in lock["tools"].items():
        executable = shutil.which(entry["command"][0])
        if executable is None:
            raise PrerequisiteError(f"missing executable: {entry['command'][0]}")
        version = capture(entry["command"]).decode().strip()
        if version.splitlines()[0] != entry["version_line"]:
            raise PrerequisiteError(f"{name} differs from toolchain.lock.json: {version.splitlines()[0]}")
        tools[name] = {"path": executable, "sha256": sha256(executable), "version": version}
    if shutil.which("git") is None:
        raise PrerequisiteError("git is required for base revision and source-path metadata")
    return tools


def inputs():
    requirements_path = required(ROOT / "requirements.lock.json")
    toolchain_path = required(ROOT / "toolchain.lock.json")
    lock = json.loads(requirements_path.read_text())
    tools = toolchain(json.loads(toolchain_path.read_text()))
    dependencies = python_dependencies(lock["python"])
    design = required(ROOT / lock["design"]["path"])
    if sha256(design) != lock["design"]["sha256"]:
        raise PrerequisiteError("normative design DOCX differs from requirements.lock.json")
    distribution = lock["original_distribution"]["path"]
    original = {"path": distribution, **inventory(ROOT / distribution)}
    if original["sha256"] != lock["original_distribution"]["tree_sha256"] or original["file_count"] != lock["original_distribution"]["file_count"]:
        raise PrerequisiteError("provided original compiler distribution differs from its source lock")
    compiler = repository(ROOT / lock["compiler"]["path"])
    if compiler["head"] != lock["compiler"]["base_commit"]:
        raise PrerequisiteError("vendored compiler base commit differs from requirements.lock.json")
    compiler["integration_contracts"] = [
        {**contract, "source_inventory": [{"path": name, "sha256": sha256(required(ROOT / name))}
                                         for name in contract["source_files"]],
         "regression_inventory": [{"path": name, "sha256": sha256(required(ROOT / name))}
                                  for name in contract["regression_files"]]}
        for contract in lock["compiler"]["integration_contracts"]]
    repositories = {}
    for entry in lock["source_repositories"]:
        source = repository(ROOT / entry["path"])
        if source["head"] != entry["commit"]:
            raise PrerequisiteError(f"source pin mismatch: {entry['path']}")
        if source["base_tree"] != entry["committed_tree"] or source["sha256"] != entry["tree_sha256"] or source["file_count"] != entry["file_count"]:
            raise PrerequisiteError(f"pinned dependency source inventory differs from its committed tree lock: {entry['path']}")
        repositories[entry["path"]] = source
    child_locks = {}
    for entry in lock["dependency_lock_files"]:
        actual = sha256(required(ROOT / entry["path"]))
        if actual != entry["sha256"]:
            raise PrerequisiteError(f"dependency lock changed: {entry['path']}")
        child_locks[entry["path"]] = {"sha256": actual}
    for name in lock["reference_lock_files_if_present"]:
        if (ROOT / name).is_file():
            child_locks[name] = {"sha256": sha256(ROOT / name)}
            if name.endswith(".json"):
                child_locks[name]["contents"] = json.loads((ROOT / name).read_text())
    attribution = source_attribution(lock["source_attribution_locks"])
    libraries = {"compiler/stdlib": inventory(ROOT / "compiler/stdlib")}
    # Only source inputs, not generated executables or Python bytecode, belong here.
    for name, directory in (("goose_wire", ROOT / "goose_wire"), ("derive", ROOT / "derive")):
        paths = [p.relative_to(directory).as_posix() for p in directory.rglob("*")
                 if p.is_file() and p.suffix in {".goose", ".json", ".in", ".sh", ".py"}
                 and "__pycache__" not in p.parts and "_goose_wire_generated" not in p.parts]
        libraries[name] = inventory(directory, paths)
    build_sources = {}
    for name in ("tools", "interop", "bench/reference", "source-attribution", "compiler-conformance"):
        directory = ROOT / name
        paths = [p.relative_to(directory).as_posix() for p in directory.rglob("*")
                 if p.is_file() and p.suffix in {".goose", ".py", ".sh", ".rs", ".go", ".c", ".cpp", ".h", ".hpp", ".patch",
                                                ".toml", ".mod", ".sum", ".lock", ".json", ".in", ".mjs", ".java", ".capnp", ".fbs"}
                 and not any(part in {"__pycache__", "target", ".git", "results"} for part in p.relative_to(directory).parts)]
        build_sources[name] = inventory(directory, paths)
    return {"schema_version": 1, "scope": "Build inputs only; no acceptance result is asserted.",
            "locks": {"requirements.lock.json": sha256(requirements_path), "toolchain.lock.json": sha256(toolchain_path)},
            "design": {"path": lock["design"]["path"], "sha256": sha256(design)},
            "compiler": compiler, "original_distribution": original, "source_repositories": repositories,
            "python": {"executable": sys.executable, "version": sys.version, "distributions": dependencies},
            "toolchain": tools, "dependency_locks": child_locks, "libraries": libraries,
            "build_sources": build_sources, "source_attribution": attribution,
            "host": platform.platform()}


def generated(goose, facade, types=None):
    goose, facade = required(goose).resolve(), required(facade).resolve()
    metadata_bytes = capture([goose, ROOT / "derive/main.goose", "--", "--manifest", facade])
    metadata = json.loads(metadata_bytes)
    schemas = json.loads((ROOT / "requirements.lock.json").read_text())["metadata_schemas"]
    if metadata.get("schema") != schemas["generation"] or metadata.get("schema_revision") != schemas["generation_revision"] or metadata.get("generator") != schemas["generator"]:
        raise PrerequisiteError("generated facade has an incompatible metadata schema")
    source = Path(os.fsdecode(capture([goose, ROOT / "derive/main.goose", "--", "--source", facade])).strip())
    result = {"facade": str(facade), "facade_sha256": sha256(facade),
              "source": str(source), "source_sha256": sha256(required(source)),
              "manifest": metadata, "manifest_sha256": hashlib.sha256(metadata_bytes).hexdigest()}
    if metadata.get("digest_algorithm") != "sha256" or metadata.get("generated_source_digest") != result["source_sha256"]:
        raise PrerequisiteError("generated source does not match its SHA256 generation manifest")
    if source.parent.name != "g" + result["source_sha256"] + result["manifest_sha256"]:
        raise PrerequisiteError("generation directory is not its full content-addressed source/manifest identity")
    if metadata.get("compiler_executable_digest") != sha256(goose):
        raise PrerequisiteError("generation selected compiler executable differs")
    generator_parts = [b"goose.goose_wire-generator-source/2"]
    for member in metadata["dependencies"]:
        path = Path(member["module"])
        if member["kind"] == "generator_source" and member["module"].startswith("stdlib/"):
            path = ROOT / "compiler" / path
        elif not path.is_absolute():
            path = ROOT / path
        actual = sha256(required(path))
        if actual != member["digest"]:
            raise PrerequisiteError("generation dependency source changed: " + member["module"])
        if member["kind"] == "generator_source":
            generator_parts.extend((member["module"].encode(), bytes.fromhex(actual)))
    if metadata["generator_source_revision"] != framed_sha256(generator_parts):
        raise PrerequisiteError("compiled generator source revision differs from actual source dependencies")
    input_parts = [b"goose.goose_wire-inputs/2"]
    for key in ("generator_source_revision", "export_digest", "policy_digest", "compiler_executable_digest"):
        input_parts.append(bytes.fromhex(metadata[key]))
    input_parts.extend((metadata["settings"]["model_module"].encode(),
                        metadata["settings"]["runtime_directory"].encode()))
    for member in metadata["dependencies"]:
        input_parts.extend((member["module"].encode(), bytes.fromhex(member["digest"]), member["kind"].encode()))
    if metadata["input_digest"] != framed_sha256(input_parts):
        raise PrerequisiteError("generation input identity differs from actual digests, settings and ordered dependencies")
    if types is not None:
        type_bytes = required(types).read_bytes()
        type_metadata = json.loads(type_bytes)
        if type_metadata.get("schema") != schemas["resolved_types"] or type_metadata.get("schema_revision") != schemas["resolved_types_revision"] or type_metadata.get("schema_digest") != schemas["resolved_types_digest"]:
            raise PrerequisiteError("resolved type export has an incompatible metadata schema")
        export_digest = hashlib.sha256(type_bytes).hexdigest()
        if metadata.get("export_digest") != export_digest or metadata.get("compiler_commit") != type_metadata.get("compiler_commit"):
            raise PrerequisiteError("provided resolved types do not match the facade generation")
        result["types"] = {"path": str(types), "sha256": hashlib.sha256(type_bytes).hexdigest(),
                           "contents": type_metadata}
    return result


def fnv1a(data):
    value = 14695981039346656037
    for byte in data:
        value = ((value ^ byte) * 1099511628211) & ((1 << 64) - 1)
    return f"{value:016x}"


def framed_sha256(parts):
    state = hashlib.sha256()
    for value in parts:
        state.update(len(value).to_bytes(8, "big"))
        state.update(value)
    return state.hexdigest()




def file_record(path):
    path = required(path).resolve()
    return {"path": str(path), "sha256": sha256(path), "bytes": path.stat().st_size}


def source_attribution(lock_paths):
    records = {}
    for name in lock_paths:
        path = required(ROOT / name)
        lock = json.loads(path.read_text())
        if lock["schema"] != "goose.source-attribution/1" or not lock["components"]:
            raise PrerequisiteError(f"invalid source attribution lock: {name}")
        for category in ("licenses", "revision_evidence", "upstream_file_inventory"):
            for member in lock.get(category, []):
                if sha256(required(ROOT / member["path"])) != member["sha256"]:
                    raise PrerequisiteError(f"preserved attribution metadata changed: {member['path']}")
        components = []
        for component in lock["components"]:
            for field in ("id", "upstream", "local_files", "modifications", "preserved_vectors", "conformance"):
                if field not in component:
                    raise PrerequisiteError(f"source attribution component omits {field}: {name}")
            for member in [*component["upstream"], *component["preserved_vectors"]]:
                if sha256(required(ROOT / member["path"])) != member["sha256"]:
                    raise PrerequisiteError(f"preserved upstream source/vector changed: {member['path']}")
            for upstream in component["upstream"]:
                if not upstream["revision"] or not upstream["license"] or not upstream["url"]:
                    raise PrerequisiteError(f"upstream attribution is incomplete: {component['id']}")
            local = []
            for member in component["local_files"]:
                source = member["path"] if isinstance(member, dict) else member
                local.append({"path": source, "sha256": sha256(required(ROOT / source))})
            components.append({**component, "actual_local_files": local})
        records[name] = {"sha256": sha256(path), "components": components,
                         "preserved_inventory": inventory(path.parent)}
    return records


def golden_metadata():
    corpus_path = required(ROOT / "fixtures/exact/vectors.json")
    corpus = json.loads(corpus_path.read_text())
    declarations = json.loads(required(ROOT / corpus["declarations"]).read_text())
    references = {reference["id"]: reference for reference in corpus["references"]}
    vectors = []
    seen = set()
    for vector in corpus["vectors"]:
        for key in ("id", "backend", "profile", "type", "type_declaration", "input_hex",
                    "sha256", "source", "limits", "options", "reference_invocation", "expected_category"):
            if key not in vector:
                raise PrerequisiteError(f"exact vector omits {key}: {vector.get('id')}")
        if vector["id"] in seen:
            raise PrerequisiteError("duplicate exact vector identity: " + vector["id"])
        seen.add(vector["id"])
        if hashlib.sha256(bytes.fromhex(vector["input_hex"])).hexdigest() != vector["sha256"]:
            raise PrerequisiteError("exact vector input checksum mismatch: " + vector["id"])
        if vector["type"] not in declarations["types"] or not vector["type_declaration"]:
            raise PrerequisiteError("exact vector declaration is absent: " + vector["id"])
        matches = [value for key, value in references.items() if vector["source"].startswith(key)]
        if len(matches) != 1 or not matches[0]["revision"] or not matches[0]["license"]:
            raise PrerequisiteError("exact vector reference revision/license is ambiguous: " + vector["id"])
        vectors.append({**vector, "generation_command": corpus["generation_command"],
                        "resolved_type_declaration": declarations["types"][vector["type"]],
                        "reference": matches[0]})
    if not vectors or not corpus["generation_command"]:
        raise PrerequisiteError("empty exact corpus or generation command")
    return {"manifest": file_record(corpus_path), "declarations": file_record(ROOT / corpus["declarations"]),
            "vectors": vectors, "count": len(vectors)}


def package_manifests(build, policy_path, probe, compile_commands):
    """Materialize contracts from actual exporter/generator/probe observations."""
    generation = build["generation"]
    metadata = generation["types"]["contents"]
    emitted = generation["manifest"]
    policy_path = required(policy_path)
    policy_bytes = policy_path.read_bytes()
    policy = json.loads(policy_bytes)
    if emitted["policy_digest"] != hashlib.sha256(policy_bytes).hexdigest():
        raise PrerequisiteError("policy does not belong to the generated mapping")
    tool_lock = json.loads((ROOT / "toolchain.lock.json").read_text())
    source_lock = json.loads((ROOT / "requirements.lock.json").read_text())
    if metadata["target"] != tool_lock["target"] or metadata["schema_digest"] != source_lock["metadata_schemas"]["resolved_types_digest"]:
        raise PrerequisiteError("exported target/schema differs from the discovered toolchain lock")
    if not compile_commands or not any(str(item["file"]).endswith("main.cpp") for item in compile_commands):
        raise PrerequisiteError("compiler compile database omits the native compiler translation unit")
    dependencies = []
    for member in metadata["dependencies"]:
        path = Path(member["module"])
        if not path.is_absolute():
            path = ROOT / path
        data = required(path).read_bytes()
        checked_bytes = data if member.get("kind") == "build_configuration" else data.removeprefix(b"\xef\xbb\xbf")
        if fnv1a(checked_bytes) != member["digest"]:
            raise PrerequisiteError("exported import changed: " + member["module"])
        dependencies.append({**member, "sha256": hashlib.sha256(data).hexdigest()})
    types = {item["id"]: item for item in metadata["types"]}
    signatures = []
    for callable_record in metadata["callables"]:
        signatures.append({**callable_record,
                           "argument_types": [types[item]["spelling"] for item in callable_record["arguments"]],
                           "result_types": [types[item]["spelling"] for item in callable_record["results"]]})
    default_helpers = []
    for record in metadata["types"]:
        fields = list(record.get("fields", []))
        for variant in record.get("variants", []):
            fields.extend(variant["fields"])
        for field in fields:
            helper = field.get("default")
            if helper:
                default_helpers.append({"owner_type": record["spelling"], "field": field["name"], **helper})
    runtime = inventory(ROOT / "compiler/src/runtime")
    runtime_bytes = b"".join(required(ROOT / "compiler/src/runtime" / name).read_bytes()
                             for name in ("runtime.h", "runtime_impl.h", "runtime_threads.h",
                                          "runtime_ext.h", "runtime_os.h", "goose.h", "jit_c.h"))
    expected_runtime_version = fnv1a(runtime_bytes)[:12]
    emission = build["runtime_emission"]
    if sha256(required(emission["path"])) != emission["sha256"]:
        raise PrerequisiteError("embedded runtime source artifact changed")
    emitted_versions = [line.split()[-1] for line in Path(emission["path"]).read_text().splitlines()
                        if line.startswith("#define GS_RUNTIME_VERSION ")]
    if emitted_versions != [expected_runtime_version]:
        raise PrerequisiteError("compiler embedded runtime version differs from actual patched runtime sources")
    package = {"schema": "goose.package-manifest/1", "build_type": build["build_type"],
               "compiler": {"base_commit": build["compiler"]["head"],
                            "local_source_sha256": build["compiler"]["local_source_sha256"],
                            "source_tree_sha256": build["compiler"]["sha256"],
                            "integration_contracts": build["compiler"]["integration_contracts"],
                            "binary": build["compiler_binary"],
                            "runtime": {**runtime, "inline_sha256": build["runtime_inline_sha256"],
                                        "version": expected_runtime_version, "emitted_source": emission},
                            "target": metadata["target"],
                            "c_compiler": build["toolchain"]["cc"], "cxx_compiler": build["toolchain"]["c++"],
                            "actual_compile_commands": compile_commands,
                            "cmake_cache_sha256": hashlib.sha256(build["cmake_cache"].encode()).hexdigest()},
               "generator": {"label": emitted["generator"], "revision": emitted["generator_source_revision"],
                             "source_tree_revision": build["libraries"]["derive"]["sha256"],
                             "sources": build["libraries"]["derive"]},
               "metadata_schema": {"id": metadata["schema"], "revision": metadata["schema_revision"],
                                   "digest": metadata["schema_digest"], "digest_algorithm": metadata["digest_algorithm"],
                                   "exporter_source": file_record(ROOT / "compiler/src/describe_types.h"),
                                   "generator_contract": file_record(ROOT / "derive/contract.json")},
               "package_sources": build["libraries"], "source_locks": build["locks"],
               "source_attribution": build["source_attribution"],
               "generation": {key: generation[key] for key in ("facade", "facade_sha256", "source", "source_sha256", "manifest_sha256")}}
    profiles = {"model": ["typed"], "json": ["strict", "jcs"], "cbor": ["default", "deterministic"],
                "msgpack": ["named", "positional"], "postcard": ["descriptor-directed"]}
    profiles.update({name: ["document"] for name in emitted["document_formats"]})
    mapping = {"schema": "goose.mapping-manifest/1", "package_identity": digest(package),
               "exports": generation["types"], "policy": {**file_record(policy_path), "digest": hashlib.sha256(policy_bytes).hexdigest(), "contents": policy},
               "input_digest": emitted["input_digest"], "generator_source_revision": emitted["generator_source_revision"],
               "settings": emitted["settings"],
               "source_dependencies": emitted["dependencies"], "compiler_import_digest_algorithm": metadata["digest_algorithm"],
               "imports": dependencies, "root_declarations": [types[item] for item in metadata["roots"]],
               "concrete_types": metadata["types"], "roots": emitted["roots"],
               "formats": [{"format": name, "profiles": profiles[name]} for name in policy.get("formats", ["model"])],
               "adapter_signatures": signatures, "default_helper_signatures": default_helpers,
               "adapter_registrations": policy.get("adapters", {}), "external_backends": emitted["external_backends"]}
    ownership = {"schema": "goose.ownership-manifest/1", "mapping_identity": digest(mapping),
                 "bits": {"owned": 1, "input_borrow": 2, "retained_text_borrow": 4, "caller_root_owned": 8},
                 "roots": [{"type": root["type"], "bits": root["ownership_bits"],
                            "result_contains_native_borrows": root.get("result_contains_native_borrows", False),
                            "input_owner_required": root.get("decode_requires_borrow_context", False),
                            "retained_owner_required_for_transformation": root.get("decode_requires_borrow_context", False),
                            "owned_output": not bool(root["ownership_bits"] & 14),
                            "caller_owned": root.get("caller_owned", False),
                            "decode_borrowed": root.get("decode_borrowed", root.get("decode_borrowed_into")),
                            "decode_retained": root.get("decode_retained", root.get("decode_retained_into")),
                            "publishes_partial_value": root.get("publishes_partial_value", False)}
                           for root in emitted["roots"]],
                 "types": [{"type": item["type"], "bits": item["ownership_bits"]} for item in emitted["types"]],
                 "buffering": emitted["resumption"],
                 "contracts": json.loads((ROOT / "derive/contract.json").read_text())["public_runtime"]}
    effect_declarations = policy.get("effects", {})
    effects = {"schema": "goose.effects-manifest/1", "mapping_identity": digest(mapping),
               "declarations": effect_declarations, "callable_signatures": signatures,
               "declaration_default_helpers": default_helpers,
               "classifications": {"replayable": "Explicit opt-in permits speculative retry; structural code is replayable.",
                                   "contextual": "Undeclared/default contextual hooks are never speculated.",
                                   "transactional": "Speculative hooks require a custom decoder with transaction callbacks.",
                                   "synchronous_capture": "Captured dynamic members are consumed synchronously in declaration order."},
               "fields": [{"type": item["type"], "field": field["declared_name"],
                           "serialize_with": field["serialize_with"], "deserialize_with": field["deserialize_with"],
                           "default_callable": field["default_callable"], "capture": field.get("capture", False),
                           "composition": field.get("composition")}
                          for item in emitted["types"] for shape in item["shapes"] for field in shape["fields"]],
               "registrations": policy.get("adapters", {})}
    rejection_rules = [
        {"id": "postcard.read_any", "format": "postcard", "operation": "read_any", "reason": "descriptor required"},
        {"id": "msgpack.integer128", "format": "msgpack", "operation": "integer128", "reason": "native integer mapping is at most 64 bits"},
        {"id": "postcard.omission", "format": "postcard", "operation": "static generation",
         "combinations": ["skip_serializing", "skip_deserializing", "presence", "flatten", "skip_serializing_if", "custom hook without wire_type"],
         "reason": "Postcard requires a fixed shared positional mapping; omission and custom hooks need an explicit schema-aware adapter"},
        {"id": "postcard.capture", "format": "postcard", "operation": "static generation",
         "reason": "Postcard cannot decode arbitrary captured values without a concrete value schema"},
        {"id": "postcard.capture_bag", "format": "postcard", "operation": "static generation",
         "reason": "Postcard cannot decode an arbitrary captured-value bag without a concrete value schema"}]
    capabilities = {"schema": "goose.capabilities-manifest/1", "mapping_identity": digest(mapping),
                    "native_capabilities": probe["capabilities"], "native_rejections": probe["rejections"], "static_rejections": rejection_rules,
                    "generated_roots": [{"type": root["type"], "serialize": root["serialize"], "deserialize": root["deserialize"]}
                                        for root in emitted["roots"]],
                    "selected_formats": mapping["formats"], "external_backends": emitted["external_backends"]}
    lookup = emitted["settings"]["lookup"]
    algorithm = {"schema": "goose.algorithm-manifest/1", "mapping_identity": digest(mapping),
                 "thresholds": {"linear_max_names": lookup["linear_max"], "decision_tree_max_names": lookup["tree_max"],
                                "displacements_per_bucket_per_capacity": 1024, "capacity_doublings": 1,
                                "hash_byte_work_cap": 262144},
                 "probe_cases": probe["lookup"],
                 "types": [{"type": item["type"], "shapes": [{"variant_index": shape["variant_index"], **shape["lookup"]}
                                                          for shape in item["shapes"]]} for item in emitted["types"]],
                 "fallback": "balanced-exact-byte-decision-tree",
                 "fallback_reason": "bounded capacity/displacement search or shared 262144 hash-byte work cap exhausted",
                 "algorithm_sources": emitted["algorithm_sources"]}
    validation = {"schema": "goose.validation-plan/1", "status": "not_run", "package_identity": digest(package),
                  "exact_vectors": golden_metadata(), "reference_locks": build["dependency_locks"],
                  "source_attribution": build["source_attribution"],
                  "reference_options": {name: json.loads((ROOT / name).read_text())
                                        for name in ("interop/configuration.json", "interop/fxamacker/configuration.json")},
                  "required_evidence": ["native conformance", "four-format bidirectional interoperability",
                                        "exact corpus", "fuzz-guided", "fuzz-sanitizer", "full benchmarks"],
                  "seal_owner": "tools/accept.py terminal evidence evaluator"}
    return {"package": package, "mapping": mapping, "ownership": ownership, "effects": effects,
            "capabilities": capabilities, "algorithm": algorithm, "validation.plan": validation}


def validate_build_manifests(build, goose, current_inputs):
    if build["build_type"] != "Release" or build["compiler_binary"]["sha256"] != sha256(required(goose)):
        raise PrerequisiteError("build compiler identity or Release configuration differs")
    for key, value in current_inputs.items():
        if build.get(key) != value:
            raise PrerequisiteError("build source/dependency identity changed: " + key)
    for command in build["commands"]:
        if command["returncode"] != 0:
            raise PrerequisiteError("build contains a failed command")
    record = build["compile_commands_file"]
    if sha256(required(record["path"])) != record["sha256"]:
        raise PrerequisiteError("build compiler flags artifact changed")
    compile_commands = json.loads(Path(record["path"]).read_text())
    if compile_commands != build["compile_commands"]:
        raise PrerequisiteError("build compiler flags differ from the recorded compile database")
    probe_record = build["native_probe"]["report"]
    if sha256(required(probe_record["path"])) != probe_record["sha256"]:
        raise PrerequisiteError("native build probe artifact changed")
    probe = json.loads(Path(probe_record["path"]).read_text())
    if probe != build["native_probe"]["observed"]:
        raise PrerequisiteError("native build probe observation differs")
    generation = generated(goose, build["generation"]["facade"], build["generation"]["types"]["path"])
    if generation != build["generation"]:
        raise PrerequisiteError("authoritative generation no longer matches build provenance")
    expected = package_manifests(build, Path(generation["facade"]).parent / "goose_wire.json", probe, compile_commands)
    if set(build["manifests"]) != set(expected):
        raise PrerequisiteError("build manifest set is incomplete")
    for name, value in expected.items():
        record = build["manifests"][name]
        if sha256(required(record["path"])) != record["sha256"]:
            raise PrerequisiteError("build manifest file changed: " + name)
        if json.loads(Path(record["path"]).read_text()) != value:
            raise PrerequisiteError("build manifest contents do not match actual inputs: " + name)
    return expected


def validation_manifest(command_records, source_identity):
    """Join current observed command artifacts, never acceptance-row membership."""
    if source_identity.get("input_id") != digest(source_identity["inputs"]):
        raise PrerequisiteError("validation source identity digest is invalid")
    if not command_records:
        raise PrerequisiteError("validation requires observed command records")
    commands, reports, failures = [], [], []
    identities = set()
    for command in command_records:
        identity = command["id"]
        if identity in identities:
            raise PrerequisiteError("duplicate validation command identity: " + identity)
        identities.add(identity)
        records = [*command.get("artifacts", {}).values(),
                   *[command[key] for key in ("stdout", "stderr", "stdin", "executable") if key in command]]
        for record in records:
            if sha256(required(record["path"])) != record["sha256"]:
                raise PrerequisiteError("validation artifact changed: " + record["path"])
        passed = command["status"] == "passed" and command.get("returncode") == 0
        if not passed:
            failures.append(identity)
        commands.append(command)
        for label, record in command.get("artifacts", {}).items():
            if Path(record["path"]).suffix == ".json":
                reports.append({"command": identity, "label": label, **record,
                                "contents": json.loads(Path(record["path"]).read_text())})
    required_ids = {"rust-interop", "generated-interop", "fxamacker", "fuzz-consumer", "fuzz-guided", "fuzz-sanitizer", "build-conformance"}
    missing = sorted(required_ids - identities)
    status = "passed" if not failures and not missing else "failed"
    return {"schema": "goose.validation-manifest/1", "status": status, "source_identity": source_identity,
            "commands": commands, "reports": reports, "failed_commands": failures, "missing_commands": missing,
            "exact_vectors": golden_metadata(),
            "reference_options": {name: json.loads((ROOT / name).read_text())
                                  for name in ("interop/configuration.json", "interop/fxamacker/configuration.json")},
            "acceptance_rows_sealed": False}


def save(path, value):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    # A failed inventory never replaces the preceding complete manifest.
    temporary = path.with_name(path.name + f".{os.getpid()}.tmp")
    temporary.write_text(json.dumps(value, sort_keys=True, indent=2) + "\n")
    temporary.replace(path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--goose", type=Path)
    parser.add_argument("--facade", type=Path)
    parser.add_argument("--types", type=Path)
    parser.add_argument("--validation-commands", type=Path)
    parser.add_argument("--source-identity", type=Path)
    args = parser.parse_args()
    if bool(args.goose) != bool(args.facade) or (args.types and not args.facade):
        parser.error("--goose and --facade are required together; --types requires both")
    if bool(args.validation_commands) != bool(args.source_identity):
        parser.error("--validation-commands and --source-identity are required together")
    if args.validation_commands and (args.goose or args.facade or args.types):
        parser.error("validation mode cannot be combined with generation inspection")
    try:
        if args.validation_commands:
            result = validation_manifest(json.loads(required(args.validation_commands).read_text()),
                                         json.loads(required(args.source_identity).read_text()))
        else:
            result = inputs()
            if args.facade:
                result["generation"] = generated(args.goose, args.facade, args.types)
                result["compiler_binary"] = {"path": str(args.goose.resolve()), "sha256": sha256(args.goose)}
        save(args.out, result)
        if args.validation_commands and result["status"] != "passed":
            parser.exit(1, "provenance: observed validation commands are failed, blocked, or incomplete\n")
    except (PrerequisiteError, OSError, subprocess.CalledProcessError, json.JSONDecodeError) as error:
        parser.exit(1, f"provenance: {error}\n")


if __name__ == "__main__":
    main()
