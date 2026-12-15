# /// script
# dependencies = ["python-snappy==0.7.3", "cramjam==2.15.0", "lz4==4.4.5"]
# ///
"""uv run --isolated --no-project interop/snappy_lz.py"""
from pathlib import Path
from random import Random
from struct import pack, unpack
import subprocess
from tempfile import TemporaryDirectory

import lz4.block
import lz4.frame
import snappy


ROOT = Path(__file__).resolve().parents[1]


def corpus():
    rng = Random(15101)
    for n in (0, 1, 4, 5, 12, 13, 14, 15, 16, 18, 19, 60, 61, 64, 65, 67, 68,
              127, 128, 255, 256, 257, 270, 2047, 2048, 16383, 16384,
              65535, 65536, 65537, 131073):
        yield rng.randbytes(n)
        yield (b"abacaba" * (n // 7 + 1))[:n]
    for _ in range(32):
        prefix = rng.randbytes(rng.randrange(1, 3500))
        yield prefix * rng.randrange(2, 8) + rng.randbytes(rng.randrange(100))
    # Stored first block followed by linked copies with near-maximum offsets.
    prefix = rng.randbytes(65535)
    yield prefix * 3
    yield (b"arrow" + bytes(27)) * 8195


def reference(data, i):
    yield data
    yield snappy.compress(data)
    # python-snappy emits no bytes at all for a write of zero bytes. A
    # standalone empty framed stream still requires its identifier (§4.1).
    yield snappy.StreamCompressor().add_chunk(data) if data else b"\xff\x06\0\0sNaPpY"
    mode = "high_compression" if i % 2 else "default"
    yield lz4.block.compress(data, store_size=False, mode=mode)
    sizes = (lz4.frame.BLOCKSIZE_MAX64KB, lz4.frame.BLOCKSIZE_MAX256KB,
             lz4.frame.BLOCKSIZE_MAX1MB, lz4.frame.BLOCKSIZE_MAX4MB)
    yield lz4.frame.compress(data, block_linked=not (i & 1), block_size=sizes[(i >> 1) & 3],
                             block_checksum=bool(i & 2), content_checksum=bool(i & 4),
                             store_size=bool(i & 8))


def take(stream):
    (n,) = unpack("<I", stream.read(4))
    data = stream.read(n)
    assert len(data) == n
    return data


def main():
    with TemporaryDirectory() as temp:
        source, target = Path(temp) / "reference", Path(temp) / "native"
        inputs = list(corpus())
        with source.open("wb") as stream:
            for i, plain in enumerate(inputs):
                for data in reference(plain, i):
                    stream.write(pack("<I", len(data)))
                    stream.write(data)
        subprocess.run([ROOT / "compiler/build/reproducible/goose", "run", "interop/snappy_lz.goose",
                        "--offline", "--debug", "--", source, target], cwd=ROOT, check=True)
        with target.open("rb") as stream:
            for i, plain in enumerate(inputs):
                assert snappy.decompress(take(stream)) == plain, i
                assert snappy.StreamDecompressor().decompress(take(stream)) == plain, i
                assert lz4.block.decompress(take(stream), uncompressed_size=len(plain)) == plain, i
                frame = take(stream)
                assert lz4.frame.decompress(frame, return_bytes_read=True) == (plain, len(frame)), i
            assert not stream.read(1)
        print(f"Snappy and LZ4: {len(inputs)} inputs x 4 formats x 2 directions passed")


if __name__ == "__main__":
    main()
