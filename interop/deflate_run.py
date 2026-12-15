#!/usr/bin/env python3
"""Differential DEFLATE tests. Python zlib is a test oracle, not a codec dependency."""
import random
import struct
import subprocess
import tempfile
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WBITS = (-15, 15, 31)


def fixture(kind, data, level, strategy):
    enc = zlib.compressobj(level, zlib.DEFLATED, WBITS[kind], strategy=strategy)
    return enc.compress(data) + enc.flush()


def distance_limit(distance):
    # Nonfinal stored block + fixed length-258 match. Explicitly include the
    # last legal 32 KiB distance (zlib producers typically cap it earlier).
    prefix = bytes(i % 251 for i in range(distance))
    data = struct.pack('<BHH', 0, distance, 65535 - distance) + prefix
    bits = '110' + '11000101'  # BFINAL, fixed block, literal/length code 285
    if distance == 32768:
        bits += '11101' + '1' * 13
    else:
        assert distance == 257
        bits += '10000' + '0' * 7
    bits += '0000000'
    wire = data + int(bits[::-1], 2).to_bytes((len(bits) + 7) // 8, 'little')
    plain = prefix + (prefix * 2)[:258]
    assert zlib.decompress(wire, -15) == plain
    return wire, plain


def cases():
    rng = random.Random(0x1951)
    random_window = rng.randbytes(32768)
    row = b'{"sku":"item-17","qty":123,"tags":["blue","sale"]}\n'
    corpus = [b'', b'a', b'ab', b'abc', b'aaaa', bytes(range(256)), row,
              row * 1400, b'\0' * 65536, bytes(range(253)) * 290,
              random_window * 3, rng.randbytes(65535), rng.randbytes(65536),
              row * 1300 + rng.randbytes(65535) + row * 5,
              bytes(rng.randrange(16) for _ in range(17000))]
    for size in (17, 47, 48, 49, 255, 256, 257, 258, 259, 1024, 32767, 32769):
        corpus.append(rng.randbytes(size))
    for _ in range(50):
        size = rng.randrange(1, 4097)
        alphabet = rng.randrange(2, 128)
        corpus.append(bytes(rng.randrange(alphabet) for _ in range(size)))
    for index, plain in enumerate(corpus):
        for kind in range(3):
            yield kind, 0, plain, plain, len(plain)
            wire = fixture(kind, plain, index % 10, zlib.Z_DEFAULT_STRATEGY)
            yield kind, 1, wire + b'tail', plain, len(wire)
    for strategy in (zlib.Z_DEFAULT_STRATEGY, zlib.Z_FIXED, zlib.Z_HUFFMAN_ONLY,
                     zlib.Z_FILTERED, zlib.Z_RLE):
        for plain in (row * 71, corpus[14], random_window):
            wire = fixture(0, plain, 9, strategy)
            yield 0, 1, wire, plain, len(wire)
    for flush in (zlib.Z_BLOCK, zlib.Z_SYNC_FLUSH, zlib.Z_FULL_FLUSH):
        enc = zlib.compressobj(6, zlib.DEFLATED, -15)
        chunks = (row * 5, row * 17, random_window, row * 5)
        wire = b''.join(enc.compress(part) + enc.flush(flush) for part in chunks) + enc.flush()
        yield 0, 1, wire, b''.join(chunks), len(wire)
    for distance in (257, 32768):
        wire, plain = distance_limit(distance)
        yield 0, 1, wire, plain, len(wire)
        # Header declares a 256 byte window. The checksum is deliberately valid.
        yield 1, 2, b'\x08\x1d' + wire + struct.pack('>I', zlib.adler32(plain)), b'', 0
    # Short and corrupt streams, including mutants which remain legal. The
    # oracle decides acceptance and reports the prefix actually consumed.
    for kind in range(3):
        wire = fixture(kind, row * 80, 6, zlib.Z_DEFAULT_STRATEGY)
        for i in range(len(wire)):
            yield kind, 2, wire[:i], b'', 0
        for _ in range(100):
            mutant = bytearray(wire)
            mutant[rng.randrange(len(wire))] ^= 1 << rng.randrange(8)
            decoder = zlib.decompressobj(WBITS[kind])
            try:
                decoded = decoder.decompress(mutant)
            except zlib.error:
                yield kind, 2, mutant, b'', 0
            else:
                if decoder.eof:
                    yield kind, 1, mutant, decoded, len(mutant) - len(decoder.unused_data)
                else:
                    yield kind, 2, mutant, b'', 0


def main():
    tests = list(cases())
    with tempfile.TemporaryDirectory() as directory:
        source = Path(directory) / 'cases.bin'
        target = Path(directory) / 'results.bin'
        with source.open('wb') as stream:
            for kind, op, data, _, _ in tests:
                stream.write(struct.pack('<BBI', kind, op, len(data)))
                stream.write(data)
        subprocess.run(['compiler/build/reproducible/goose', 'run', 'interop/deflate_native.goose',
                        '--offline', '--debug', '--', source, target], cwd=ROOT, check=True)
        with target.open('rb') as result:
            blocks = set()
            for index, (kind, op, _, plain, consumed) in enumerate(tests):
                used, n = struct.unpack('<II', result.read(8))
                output = result.read(n)
                assert used == consumed and len(output) == n, index
                if op == 0:
                    if kind == 0:
                        blocks.add((output[0] >> 1) & 3)
                    decoder = zlib.decompressobj(WBITS[kind])
                    assert decoder.decompress(output) == plain, index
                    assert decoder.eof and not decoder.unused_data, index
                else:
                    assert output == plain, index
            assert blocks == {0, 1, 2} and not result.read(1)
    print(f'{len(tests)} DEFLATE/gzip/zlib differential cases passed ({zlib.ZLIB_RUNTIME_VERSION})')


if __name__ == '__main__':
    main()
