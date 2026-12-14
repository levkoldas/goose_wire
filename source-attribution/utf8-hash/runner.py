#!/usr/bin/env python3
"""Exercise pinned upstream vectors against the actual native Goose components."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def literal(data):
    return '"' + ''.join(f'\\x{byte:02X}' for byte in data) + '"'


def pinned_vectors(lock, name):
    path = HERE / name
    pins = [pin for component in lock['components']
            for pin in component['preserved_vectors'] if pin['path'] == path.relative_to(ROOT).as_posix()]
    if not pins or any(pin['sha256'] != sha256(path) for pin in pins):
        raise ValueError(f'unpinned or modified vector file: {path}')
    value = json.loads(path.read_text())
    if any(pin['count'] != len(value['cases']) for pin in pins):
        raise ValueError(f'vector count differs from lock: {path}')
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--goose', required=True, type=Path)
    parser.add_argument('--out', required=True, type=Path, help='JSON evidence report path')
    args = parser.parse_args()
    goose, out = args.goose.resolve(strict=True), args.out.resolve()
    # Never leave a stale successful report if this invocation fails.
    out.parent.mkdir(parents=True, exist_ok=True)
    out.unlink(missing_ok=True)
    work = out.parent / (out.stem + '-native')
    work.mkdir(parents=True, exist_ok=True)
    lock = json.loads((HERE / 'lock.json').read_text())
    for component in lock['components']:
        for upstream in component['upstream']:
            if sha256(ROOT / upstream['path']) != upstream['sha256']:
                raise ValueError(f'modified upstream input: {upstream["path"]}')
    utf8 = pinned_vectors(lock, 'utf8-cases.json')
    sip = pinned_vectors(lock, 'siphash24-vectors.json')
    fnv = pinned_vectors(lock, 'fnv1a64-vectors.json')
    sha = pinned_vectors(lock, 'sha256-vectors.json')
    framed = pinned_vectors(lock, 'sha256-framed-vectors.json')
    if len(sip['cases']) != 64 or [row['length'] for row in sip['cases']] != list(range(64)):
        raise ValueError('official SipHash-2-4 vector set must contain lengths 0..63')
    raw_utf8 = (ROOT / utf8['upstream_path']).read_bytes()
    for case in utf8['cases']:
        start = case['source_offset']
        if raw_utf8[start:start + case['source_length']] != bytes.fromhex(case['hex']):
            raise ValueError(f'UTF-8 vector payload differs from upstream: {case["id"]}')
    commands = []

    def native(path):
        executable = work / f'native-{len(commands)}'
        for command in ([str(goose), 'build', str(path), '-o', str(executable), '--cc', 'cc'],
                        [str(executable)]):
            result = subprocess.run(command, cwd=ROOT, check=False, text=True, capture_output=True)
            commands.append({'argv': command, 'cwd': str(ROOT), 'returncode': result.returncode,
                             'source_sha256': sha256(path),
                             'stdout': result.stdout, 'stderr': result.stderr})
            if result.returncode != 0:
                raise RuntimeError(f'native command failed ({result.returncode}): {command!r}\n'
                                   f'stdout:\n{result.stdout}\nstderr:\n{result.stderr}')
        return result.stdout

    imports = (f'import std;\nimport os;\nimport goose_wire from {json.dumps(str(ROOT / "goose_wire"))};\n'
               'import goose_wire.unicode;\nimport goose_wire.siphash;\nimport goose_wire.workspace;\nimport goose_wire.error;\n'
               f'import derive from {json.dumps(str(ROOT / "derive"))};\n'
               'import derive.lookup;\nimport derive.input;\nimport derive.hash;\n')
    generator = work / 'emit_hash_helpers.goose'
    generator.write_text(imports + 'fn main() { var out: u8[>..] = []; goose_wire_derive_lookup::helpers(out); ::write_stdout(out); }\n')
    helpers = native(generator)
    if 'fn field_hash(' not in helpers or 'fn field_compare(' not in helpers:
        raise ValueError('native derive helper generator omitted required functions')
    lines = [imports, helpers, '''
fn sha256_vector(input: const u8[:], expected: const u8[:]) {
    let digest = goose_wire_derive_hash::digest(input);
    var text: u8[>..] = [];
    goose_wire_derive_hash::hex(text, digest);
    assert(text == expected);
    if input.len <= 64 {
        for split in 0..input.len + 1 {
            var state = goose_wire_derive_hash::State {};
            goose_wire_derive_hash::update(state, input[..split]);
            goose_wire_derive_hash::update(state, input[split..]);
            assert(goose_wire_derive_hash::finish(state) == digest);
        }
    } else {
        let splits: i64[9] = [0, 1, 55, 56, 63, 64, input.len / 2, input.len - 1, input.len];
        for split in splits {
            var state = goose_wire_derive_hash::State {};
            goose_wire_derive_hash::update(state, input[..split]);
            goose_wire_derive_hash::update(state, input[split..]);
            assert(goose_wire_derive_hash::finish(state) == digest);
        }
    }
}
fn scalar_roundtrip(input: const u8[:], expected: const u32[:]) {
    var offset: i64 = 0;
    var encoded: u8[>..] = [];
    for scalar in expected {
        let actual, next, ok = goose_wire_unicode::scan_scalar(input, offset);
        assert(ok && actual == scalar && next > offset);
        assert(goose_wire_unicode::append_scalar(encoded, scalar));
        offset = next;
    }
    assert(offset == input.len && encoded == input);
    let unused, next, ok = goose_wire_unicode::scan_scalar(input, offset);
    assert(!ok && next == offset);
}
fn swar_vectors() {
    var bytes: u8[8] = [65; 8];
    for lane in 8 {
        for value in 256 {
            bytes[lane] = value as u8;
            let expected = value >= 32 && value < 128 && value != 34 && value != 92;
            assert(goose_wire_unicode::json_ascii_block(bytes, 0) == expected);
            bytes[lane] = 65;
        }
    }
    // Adjacent lanes expose subtraction borrow propagation, not only isolated bytes.
    for lane in 7 {
        for x in 256 {
            bytes[lane] = x as u8;
            for y in 256 {
                bytes[lane + 1] = y as u8;
                let a = x >= 32 && x < 128 && x != 34 && x != 92;
                let b = y >= 32 && y < 128 && y != 34 && y != 92;
                assert(goose_wire_unicode::json_ascii_block(bytes, 0) == (a && b));
            }
            bytes[lane + 1] = 65;
        }
        bytes[lane] = 65;
    }
    for size in 8 { assert(!goose_wire_unicode::json_ascii_block(bytes[..size], 0)); }
    assert(!goose_wire_unicode::json_ascii_block(bytes, -1));
}
fn main() {
    assert(goose_wire_unicode::validate(""));
    swar_vectors();
''']
    for case in utf8['cases']:
        text = literal(bytes.fromhex(case['hex']))
        lines.append(f'    assert(goose_wire_unicode::validate({text}) == {str(case["valid"]).lower()});\n')
        if case['valid']:
            scalars = ', '.join(str(value) for value in case['scalars'])
            lines.append(f'    scalar_roundtrip({text}, [{scalars}]);\n')
    key = bytes.fromhex(sip['key_hex'])
    low, high = int.from_bytes(key[:8], 'little'), int.from_bytes(key[8:], 'little')
    for case in sip['cases']:
        text = literal(bytes.fromhex(case['message_hex']))
        expected = int(case['digest_u64_hex'], 16)
        lines.append(f'    assert(goose_wire_siphash::hash24(0x{low:016X}, 0x{high:016X}, {text}) == 0x{expected:016X});\n')
    lines.append('    var ws = goose_wire_workspace::DecodeWorkspace {};\n')
    for case in fnv['cases']:
        text = literal(bytes.fromhex(case['message_hex']))
        expected = int(case['digest_u64_hex'], 16)
        lines.append(f'    assert(goose_wire_derive_lookup::hash({text}, goose_wire_derive_lookup::SEED1) == 0x{expected:016X});\n')
        lines.append(f'    assert(goose_wire_derive_input::digest({text}) == 0x{expected:016X});\n')
        lines.append(f'    assert(field_hash({text}, goose_wire_derive_lookup::SEED1, ws) == 0x{expected:016X});\n')
        lines.append('    assert(ws.error.category == goose_wire_error::Category.None);\n')
    for case in sha['cases']:
        lines.append(f'    sha256_vector({literal(bytes.fromhex(case["message_hex"]))}, {json.dumps(case["digest_hex"])});\n')
    for index, case in enumerate(framed['cases']):
        lines.append(f'    var framed{index} = goose_wire_derive_hash::State {{}};\n')
        for frame in case['frames_hex']:
            lines.append(f'    goose_wire_derive_hash::frame(framed{index}, {literal(bytes.fromhex(frame))});\n')
        lines.append(f'    let framed_digest{index} = goose_wire_derive_hash::finish(framed{index});\n')
        lines.append(f'    var framed_text{index}: u8[>..] = [];\n')
        lines.append(f'    goose_wire_derive_hash::hex(framed_text{index}, framed_digest{index});\n')
        lines.append(f'    assert(framed_text{index} == {json.dumps(case["digest_hex"])});\n')
        lines.append(f'    sha256_vector({literal(bytes.fromhex(case["encoded_hex"]))}, {json.dumps(case["digest_hex"])});\n')
    marker = (f'utf8-hash vectors passed: utf8={len(utf8["cases"])} siphash24=64 fnv1a64={len(fnv["cases"])}'
              f' sha256={len(sha["cases"])} framed={len(framed["cases"])}')
    lines.append(f'    print({json.dumps(marker)});\n}}\n')
    harness = work / 'vectors.goose'
    harness.write_text(''.join(lines))
    if native(harness).strip() != marker:
        raise ValueError('native vector harness did not report complete execution')
    for relative in ('goose_wire/scanner_test.goose', 'goose_wire/encode_test.goose',
                     'goose_wire/name_index_test.goose', 'goose_wire/name_index_host_test.goose',
                     'derive/derive_test.goose', 'derive/hash_test.goose'):
        native(ROOT / relative)
    local_paths = sorted({entry['path'] for component in lock['components'] for entry in component['local_files']})
    vector_paths = sorted({entry['path'] for component in lock['components'] for entry in component['preserved_vectors']})
    evidence = {'schema': 'goose.source-attribution-conformance/1', 'status': 'passed',
                'runner': {'path': str(Path(__file__).resolve()), 'sha256': sha256(__file__)},
                'compiler': {'path': str(goose), 'sha256': sha256(goose)},
                'lock': {'path': str(HERE / 'lock.json'), 'sha256': sha256(HERE / 'lock.json')},
                'vectors': [{'path': path, 'sha256': sha256(ROOT / path)} for path in vector_paths],
                'local_files': [{'path': path, 'sha256': sha256(ROOT / path)} for path in local_paths],
                'generated_harness': {'path': str(harness), 'sha256': sha256(harness)},
                'emitted_helpers': {'path': str(generator), 'sha256': sha256(generator),
                                    'output_sha256': hashlib.sha256(helpers.encode()).hexdigest()},
                'counts': {'utf8': len(utf8['cases']), 'siphash24': 64, 'fnv1a64': len(fnv['cases']),
                           'sha256': len(sha['cases']), 'sha256_framed': len(framed['cases']),
                           'swar_isolated_lanes': 8 * 256, 'swar_adjacent_lanes': 7 * 256 * 256},
                'commands': commands}
    out.write_text(json.dumps(evidence, indent=2) + '\n')


if __name__ == '__main__':
    main()
