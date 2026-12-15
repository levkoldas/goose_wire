#!/usr/bin/env python3
"""Bidirectional differential checks against the upstream Zstandard CLI."""
from pathlib import Path
from random import Random
from subprocess import PIPE, run
from sys import argv
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]


def corpus():
    rng = Random(8878)
    for n in (0, 1, 11, 12, 32, 255, 256, 257, 65791, 65792, 131071, 131072, 131073):
        yield f"extent {n}", rng.randbytes(n)
    yield "RLE", b"7" * 300_000
    yield "small tree", bytes(rng.randrange(7) for _ in range(376))
    yield "single stream", bytes(rng.choice(b"abcdefgzyx") for _ in range(920))
    yield "binary weights", bytes(rng.randrange(64) + 192 for _ in range(290_000))
    yield "changing alphabets", b"".join(bytes(rng.randrange(k) for _ in range(2048)) for k in range(2, 200))
    yield "sequence counts", b"".join(i.to_bytes(4, "little") for i in range(63_000))
    yield "short matches", b"".join(rng.randbytes(5) + b"x4tw" for _ in range(12000))
    yield "records", b"".join(f"[row={i},id={i ** 2},key={rng.randrange(99)},note=short text]\n".encode() for i in range(11000))
    yield "extended frame", (rng.randbytes(1024) + b"a" * 100 + b"b" * 967) * 550
    yield "skewed literals", bytes(int(256 * rng.random() ** 5) for _ in range(131072))
    yield "multi-block offsets", b"".join((rng.randbytes(n) * 4) for n in range(127, 1330, 7))


def main():
    if len(argv) != 2:
        raise SystemExit("usage: python3 interop/zstd_check.py /path/to/goose")
    with TemporaryDirectory() as tmp:
        native = Path(tmp) / "codec"
        source = Path(tmp) / "source"
        target = Path(tmp) / "target"
        run([argv[1], "build", ROOT / "interop/zstd_native.goose", "--offline", "--debug", "-o", native], check=True)

        def goose(action, data):
            source.write_bytes(data)
            target.unlink(missing_ok=True)
            run([native, action, source, target], check=True)
            if action != "reject":
                return target.read_bytes()

        def zstd(data, *args):
            return run(["zstd", "-qc", *args], input=data, check=True, stdout=PIPE).stdout

        count = 0
        for label, plain in corpus():
            own = goose("encode", plain)
            assert zstd(own, "-d") == plain, label
            assert goose("decode", own) == plain, label
            if label in ("binary weights", "records", "extended frame", "sequence counts"):
                assert len(own) < len(plain), label
            frames = [zstd(plain, "-1"), zstd(plain, "-9", "--compress-literals"),
                      zstd(plain, "-4", "--no-check", f"--stream-size={len(plain)}"),
                      zstd(plain, "-3", "--target-compressed-block-size=2048")]
            for frame in frames:
                assert goose("decode", frame) == plain, label
            joined = frames[0] + bytes.fromhex("502a4d1803000000010203") + frames[2]
            assert goose("decode", joined) == zstd(joined, "-d") == plain * 2, label
            for bad in (frames[0][:-1], own[:-1] + bytes([own[-1] ^ 1]), joined + b"x"):
                goose("reject", bad)
            count += 1
        print(f"Zstandard: {count} bidirectional cases, {4*count} upstream frames, {3*count} corrupt streams passed")


if __name__ == "__main__":
    main()
