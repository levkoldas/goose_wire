#!/usr/bin/env python3
"""Bind real Token metadata and generated carrier to native sizeof/alignment evidence.

Only the parent verification command runs this harness. Generated source, native
headers, compiler identities, source-proof excerpts, commands and probe outputs
are retained beside the resulting manifest. No compiler type name is assumed.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]
HERE = Path(__file__).resolve().parent
IDENTIFIER = r"[A-Za-z_][A-Za-z_0-9]*"


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def require(condition, message):
    if not condition:
        raise RuntimeError("token layout conformance: " + message)


def packed_definition(text, carrier):
    pattern = rf"(?m)^struct\s+{re.escape(carrier)}\s*\{{(?P<body>[^{{}}]*)\}}\s*;"
    matches = list(re.finditer(pattern, text))
    require(len(matches) == 1, "carrier must have exactly one actual named struct definition")
    match = matches[0]
    pushes = list(re.finditer(r"(?m)^\s*#pragma\s+pack\(\s*push\s*,\s*1\s*\)", text[:match.start()]))
    require(bool(pushes), "carrier has no preceding generated pack(push,1)")
    pops = re.search(r"(?m)^\s*#pragma\s+pack\(\s*pop\s*\)", text[pushes[-1].end():])
    require(pops is not None and pushes[-1].end() + pops.start() >= match.end(),
            "carrier is not inside the generated pack(1) region")
    body = match.group("body")
    declaration = rf"\b(uint(?:8|16|32|64)_t)\s+({IDENTIFIER})\s*;"
    fields = re.findall(declaration, body)
    require(not re.sub(declaration, "", body).strip(), "carrier contains unreviewed non-scalar/padding members")
    return {"declaration": match.group(0), "line": text.count("\n", 0, match.start()) + 1,
            "fields": fields}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", type=Path)
    parser.add_argument("--cc", default=os.environ.get("CC", "cc"))
    parser.add_argument("--output", type=Path, default=ROOT / "artifacts/token-layout/manifest.json")
    args = parser.parse_args()
    compiler = args.compiler.resolve()
    cc = shlex.split(args.cc)
    require(bool(cc), "empty C compiler command")
    output = args.output.resolve()
    directory = output.parent
    directory.mkdir(parents=True, exist_ok=True)
    contract_path = HERE / "token_layout_manifest.json"
    contract = json.loads(contract_path.read_text())
    require(contract["schema"] == "goose.token-layout-contract/1", "unknown contract schema")
    source = ROOT / contract["source"]
    native_probe = ROOT / contract["native_probe"]
    report = {"schema": "goose.token-layout-evidence/1", "capability": contract["capability"],
              "passed": False, "compiler": {"path": str(compiler), "sha256": sha256(compiler)},
              "contract": {"path": str(contract_path.relative_to(ROOT)), "sha256": sha256(contract_path)},
              "source": {"path": str(source.relative_to(ROOT)), "sha256": sha256(source)},
              "native_probe": {"path": str(native_probe.relative_to(ROOT)), "sha256": sha256(native_probe)},
              "harness": {"path": str(Path(__file__).resolve().relative_to(ROOT)), "sha256": sha256(__file__)},
              "host": {"platform": platform.platform(), "machine": platform.machine()},
              "alignment_scope": contract["alignment_scope"], "references": contract["references"],
              "commands": [], "codegen_proofs": [], "native_results": []}

    def run(command):
        command = [str(item) for item in command]
        result = subprocess.run(command, cwd=ROOT, capture_output=True, text=True, timeout=300)
        report["commands"].append({"command": command, "returncode": result.returncode,
                                   "stdout": result.stdout, "stderr": result.stderr})
        require(result.returncode == 0, f"command failed: {command}\n{result.stdout}{result.stderr}")
        return result

    try:
        report["compiler"]["version_output"] = run([compiler, "--version"]).stdout
        cc_path = shutil.which(cc[0])
        require(cc_path is not None, "C compiler executable is unavailable")
        report["c_compiler"] = {"command": cc, "path": str(Path(cc_path).resolve()),
                                "sha256": sha256(cc_path), "version_output": run(cc + ["--version"]).stdout,
                                "target": run(cc + ["-dumpmachine"]).stdout.strip()}
        for proof in contract["codegen_proofs"]:
            path = ROOT / proof["path"]
            text = path.read_text()
            require(text.count(proof["begin"]) == 1, f"ambiguous/missing source-proof marker in {path}")
            begin = text.index(proof["begin"])
            end = text.find(proof["end"], begin + len(proof["begin"]))
            require(end > begin, f"missing source-proof end marker in {path}")
            excerpt = text[begin:end]
            report["codegen_proofs"].append({"path": proof["path"], "sha256": sha256(path),
                "line": text.count("\n", 0, begin) + 1, "claim": proof["claim"], "excerpt": excerpt,
                "excerpt_sha256": hashlib.sha256(excerpt.encode()).hexdigest()})
        metadata_result = run([compiler, "describe-types", source, "--type", contract["type_origin"],
                               "--callable", "token_layout_roundtrip", "--schema", "goose.describe-types/1",
                               "--offline"])
        metadata = json.loads(metadata_result.stdout)
        metadata_path = directory / "token_layout_types.json"
        metadata_path.write_text(metadata_result.stdout)
        records = {record["id"]: record for record in metadata["types"]}
        tokens = [record for record in records.values()
                  if record.get("origin") == contract["type_origin"] and not record["const"]]
        require(len(tokens) == 1, "expected one resolved concrete Token origin")
        token = tokens[0]
        require(token["placement"] == contract["expected_placement"], "Token is not fixed native storage")
        require(token["id"] in metadata["roots"], "resolved Token is not the requested root")
        require([field["name"] for field in token["fields"]] == [field["name"] for field in contract["fields"]],
                "actual Token declaration fields changed")
        for actual, expected in zip(token["fields"], contract["fields"]):
            require(records[actual["type"]].get("storage") == expected["storage"], "Token scalar storage changed")
        callables = [item for item in metadata["callables"] if item["name"] == "token_layout_roundtrip"]
        require(len(callables) == 1 and callables[0]["arguments"] == [token["id"]]
                and callables[0]["results"] == [token["id"]], "export is not bound to the actual Token type")
        declaration_source = Path(token["declaration"]["file"])
        if not declaration_source.is_absolute():
            declaration_source = ROOT / declaration_source
        require(declaration_source.resolve() == ROOT / "goose_wire/model.goose", "Token declaration has the wrong source origin")
        report["resolved_type"] = {"record": token, "callable": callables[0],
            "source_sha256": sha256(declaration_source), "compiler_commit": metadata["compiler_commit"],
            "compiler_version": metadata["compiler_version"], "target": metadata["target"],
            "metadata_path": str(metadata_path), "metadata_sha256": sha256(metadata_path)}
        generated = directory / "token_layout_generated.c"
        header = directory / "token_layout_generated.h"
        run([compiler, "--standalone", "--header", header, "-o", generated, source, "--offline"])
        header_text = header.read_text()
        generated_text = generated.read_text()
        candidates = re.findall(rf"(?m)^({IDENTIFIER})\s+({IDENTIFIER})\(\s*({IDENTIFIER})\s+{IDENTIFIER}\s*\);",
                                header_text)
        candidates = [(result, symbol) for result, symbol, argument in candidates if result == argument and result != "void"]
        require(len(candidates) == 1, "cannot uniquely identify actual exported Token carrier")
        carrier, symbol = candidates[0]
        declared = packed_definition(header_text, carrier)
        implemented = packed_definition(generated_text, carrier)
        require(declared["declaration"] == implemented["declaration"], "host header and generated native carrier differ")
        require(len(declared["fields"]) == len(contract["fields"]), "carrier field count differs from resolved Token")
        for (c_type, _), expected in zip(declared["fields"], contract["fields"]):
            require(c_type == expected["c_type"], "actual carrier scalar spelling differs from type-derived storage")
        require(re.search(rf"\b{re.escape(carrier)}\s+{re.escape(symbol)}\(\s*{re.escape(carrier)}\s+{IDENTIFIER}\s*\)\s*\{{",
                          generated_text) is not None, "generated native export does not use the observed carrier")
        binding = directory / "token_layout_binding.h"
        definitions = ["#pragma once", '#include "token_layout_generated.h"',
                       f"#define TOKEN_LAYOUT_CARRIER {carrier}", f"#define TOKEN_LAYOUT_ROUNDTRIP {symbol}",
                       f"#define TOKEN_LAYOUT_EXPECTED_SIZE {contract['expected_size']}",
                       f"#define TOKEN_LAYOUT_EXPECTED_ALIGNMENT {contract['expected_alignment']}"]
        field_bindings = []
        for (_, c_name), expected in zip(declared["fields"], contract["fields"]):
            definitions.append(f"#define TOKEN_LAYOUT_FIELD_{expected['name'].upper()} {c_name}")
            field_bindings.append({"source_name": expected["name"], "c_name": c_name,
                                   "expected_offset": expected["offset"]})
        binding.write_text("\n".join(definitions) + "\n")
        report["native_carrier"] = {"c_type": carrier, "export_symbol": symbol,
            "header_definition_line": declared["line"], "implementation_definition_line": implemented["line"],
            "definition": declared["declaration"], "field_bindings": field_bindings,
            "header": {"path": str(header), "sha256": sha256(header)},
            "implementation": {"path": str(generated), "sha256": sha256(generated)},
            "binding": {"path": str(binding), "sha256": sha256(binding)},
            "classification": "actual_named_packed_C_struct_not_handwritten_byte_array",
            "abi_scope": "separate_translation_unit_C_value_roundtrip; register_lowering_not_inferred"}
        libraries = [] if sys.platform == "win32" else ["-lm", "-pthread"]
        if sys.platform.startswith("linux"):
            libraries.append("-ldl")
        for optimization in ("-O0", "-O2"):
            executable = directory / ("token_layout_" + optimization[1:] + (".exe" if sys.platform == "win32" else ""))
            run(cc + ["-std=c11", optimization, "-I", directory, generated, native_probe, "-o", executable] + libraries)
            result = run([executable])
            observed = json.loads(result.stdout)
            require(observed["sizeof"] == contract["expected_size"], "actual native sizeof differs")
            require(observed["alignof"] == contract["expected_alignment"], "actual native alignment differs")
            require(observed["array_stride"] == observed["sizeof"] and observed["embedded_offset"] == 1,
                    "actual native array/embedded image layout differs")
            require(observed["field_offsets"] == [field["offset"] for field in contract["fields"]],
                    "actual native field offsets differ")
            require(observed["pointer_bits"] == metadata["target"]["pointer_bits"] and
                    observed["byte_order"] == metadata["target"]["byte_order"], "C and Goose native targets differ")
            require(observed["abi_roundtrip"] == "passed", "native carrier roundtrip failed")
            report["native_results"].append({"optimization": optimization, "executable_sha256": sha256(executable),
                                              "observed": observed})
        report["passed"] = True
    finally:
        output.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    print(f"token layout conformance passed: actual {carrier} size=32 alignment=1; evidence {output}")


if __name__ == "__main__":
    main()
