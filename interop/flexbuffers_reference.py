"""Independent, test-only interop with Google's flatbuffers.flexbuffers package."""

import math
from pathlib import Path
from random import Random
import struct
import subprocess
import sys
import tempfile

from flatbuffers import flexbuffers as fb

ROOT = Path(__file__).resolve().parents[1]


def sample(rng, depth):
    if depth and rng.randrange(3):
        if rng.getrandbits(1):
            return [sample(rng, depth - 1) for _ in range(rng.randrange(6))]
        return {f"k{i}": sample(rng, depth - 1) for i in rng.sample(range(80), rng.randrange(6))}
    return rng.choice([None, True, False, rng.randrange(-(2**63), 2**63), -0.0,
                       rng.random(), "naïve\0a", "", rng.randbytes(rng.randrange(70))])


def fixture():
    b = fb.Builder(share_keys=True, share_strings=True)
    with b.Vector():
        b.Add({"seed": 12345, "nested": [[], {}, "", b"", "a\0b", "Ελληνικά"]})
        b.IndirectInt(-(2**63))
        b.IndirectUInt(2**64 - 1)
        b.IndirectFloat(math.pi)
        b.ReuseValue(b.LastValue)
        b.Key("standalone")
        b.UInt(2**64 - 1)
        b.Float(-0.0)
        b.Float(math.inf)
        b.Float(-math.inf)
        b.Blob(bytes(range(256)) * 257)
        b.String("界" * 300)
        for tag, values in ((fb.Type.INT, [-129, 0, 127, 128, 2**62]),
                            (fb.Type.UINT, [0, 255, 256, 2**32, 2**64 - 1]),
                            (fb.Type.FLOAT, [1.25, -0.0, math.pi, math.inf, 0.1])):
            b.TypedVectorFromElements(values, tag)
            for n in (2, 3, 4):
                b.FixedTypedVectorFromElements(values[:n], tag)
        b.TypedVectorFromElements([True, False, True], fb.Type.BOOL)
        b.TypedVectorFromElements(["shared", "key"], fb.Type.KEY)
        b.TypedVectorFromElements(["hello", "long" * 80], fb.Type.STRING)
        b.TypedVectorFromElements(range(256), fb.Type.UINT)
        b.Add({f"entry-{i}": {"shared": "repeated"} for i in reversed(range(300))})
        rng = Random(87412)
        for _ in range(100):
            b.Add(sample(rng, 4))
    return b.Finish()


def equal(a, b):
    if type(a) is not type(b):
        raise AssertionError((type(a), type(b)))
    if isinstance(a, list):
        for x, y in zip(a, b, strict=True):
            equal(x, y)
    elif isinstance(a, dict):
        assert list(a) == list(b)
        for key in a:
            equal(a[key], b[key])
    elif isinstance(a, float):
        assert struct.pack('<d', a) == struct.pack('<d', b)
    else:
        assert a == b


def main():
    compiler = Path(sys.argv[1]).resolve(strict=True)
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        binary = folder / 'native'
        source = folder / 'input'
        own = folder / 'own'
        echo = folder / 'echo'
        source.write_bytes(fixture())
        subprocess.run([compiler, 'build', 'interop/flexbuffers_native.goose', '--debug',
                        '--offline', '-o', binary], cwd=ROOT, check=True)
        subprocess.run([binary, source, own, echo], cwd=ROOT, check=True)
        equal(fb.Loads(own.read_bytes()), {
            'bits': [False, True], 'fixed': [0, 500, 65535], 'name': 'météo',
            'values': [-(2**63), 2**64 - 1, math.pi, None, True, b'\xff\x00\x01', 'a\0b', 'name'],
        })
        before = fb.GetRoot(source.read_bytes()).AsVector
        after = fb.GetRoot(echo.read_bytes()).AsVector
        equal(before.Value, after.Value)
        # Ref exposes no public tag for distinguishing direct/indirect numerics.
        assert [x._type for x in before] == [x._type for x in after]
        print(f'FlexBuffers Python ↔ Goose: independent builder and {len(before)} reference values passed')


if __name__ == '__main__':
    main()
