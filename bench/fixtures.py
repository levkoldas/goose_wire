"""Reference fixture construction only; measured serialization is native Goose."""
import json


def varint(value):
    out = bytearray()
    while value >= 128:
        out.append((value & 127) | 128)
        value >>= 7
    out.append(value)
    return bytes(out)


def cbor_head(major, value):
    if value < 24:
        return bytes([(major << 5) | value])
    for size, info in ((1, 24), (2, 25), (4, 26), (8, 27)):
        if value < 1 << (size * 8):
            return bytes([(major << 5) | info]) + value.to_bytes(size, "big")
    raise ValueError("fixture integer exceeds u64")


def msg_uint(value):
    if value < 128:
        return bytes([value])
    for size, marker in ((1, 0xCC), (2, 0xCD), (4, 0xCE), (8, 0xCF)):
        if value < 1 << (size * 8):
            return bytes([marker]) + value.to_bytes(size, "big")
    raise ValueError("fixture integer exceeds u64")


def documents(count):
    # A fixed arithmetic sequence, not an implementation-dependent PRNG.
    values = [(i * 104729) % (1 << 40) for i in range(count)]
    if count < 16:
        msg_head = bytes([0x90 | count])
    elif count < 65536:
        msg_head = b"\xdc" + count.to_bytes(2, "big")
    else:
        msg_head = b"\xdd" + count.to_bytes(4, "big")
    return {
        "json": json.dumps(values, separators=(",", ":")).encode("ascii"),
        "cbor": cbor_head(4, count) + b"".join(cbor_head(0, n) for n in values),
        "msgpack": msg_head + b"".join(msg_uint(n) for n in values),
        "postcard": varint(count) + b"".join(varint(n) for n in values),
    }


class MapPairs:
    """CBOR-only arbitrary keys, retained as ordered pairs rather than dict keys."""
    def __init__(self, pairs):
        self.pairs = pairs


def tree(value, kind, canonical=False):
    if kind == "json":
        return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if isinstance(value, int):
        if kind == "postcard":
            return varint(value)
        return cbor_head(0, value) if kind == "cbor" else msg_uint(value)
    if isinstance(value, str):
        payload = value.encode("utf-8")
        if kind == "postcard":
            return varint(len(payload)) + payload
        if kind == "cbor":
            return cbor_head(3, len(payload)) + payload
        size = len(payload)
        if size < 32:
            head = bytes([0xA0 | size])
        else:
            width, marker = next((w, m) for w, m in ((1, 0xD9), (2, 0xDA), (4, 0xDB)) if size < 1 << (8 * w))
            head = bytes([marker]) + size.to_bytes(width, "big")
        return head + payload
    if isinstance(value, (dict, MapPairs)):
        pairs = list(value.items()) if isinstance(value, dict) else value.pairs
        if kind == "postcard":
            # All Postcard dictionaries here are concrete generated structs.
            return b"".join(tree(v, kind) for _, v in pairs)
        encoded = [(tree(k, kind, canonical), tree(v, kind, canonical)) for k, v in pairs]
        if canonical:
            encoded.sort(key=lambda pair: pair[0])
        size = len(encoded)
        if kind == "cbor":
            head = cbor_head(5, size)
        elif size < 16:
            head = bytes([0x80 | size])
        else:
            width, marker = (2, 0xDE) if size < 65536 else (4, 0xDF)
            head = bytes([marker]) + size.to_bytes(width, "big")
        return head + b"".join(k + v for k, v in encoded)
    if isinstance(value, list):
        size = len(value)
        if kind == "postcard":
            head = varint(size)
        elif kind == "cbor":
            head = cbor_head(4, size)
        elif size < 16:
            head = bytes([0x90 | size])
        elif size < 65536:
            head = b"\xdc" + size.to_bytes(2, "big")
        else:
            head = b"\xdd" + size.to_bytes(4, "big")
        return head + b"".join(tree(item, kind, canonical) for item in value)
    raise TypeError(type(value).__name__)


def tokens(value):
    if isinstance(value, (dict, MapPairs)):
        pairs = list(value.items()) if isinstance(value, dict) else value.pairs
        return 1 + sum(tokens(k) + tokens(v) for k, v in pairs)
    if isinstance(value, list):
        return 1 + sum(tokens(item) for item in value)
    return 1


def padded_record(size):
    value = {"id": 7, "text": ""}
    value["text"] = "x" * (size - len(tree(value, "json")))
    assert len(tree(value, "json")) == size
    return value


def fnv(value, seed=14695981039346656037):
    for byte in value.encode("utf-8"):
        seed = ((seed ^ byte) * 1099511628211) & ((1 << 64) - 1)
    return seed


def workloads(elements, selection):
    from models import FIELD_COUNTS, PREFIX
    cases = [{"workload": "integer-sequence", "format": kind, "data": data,
              "tokens": elements + 1, "shape": "Seq<U64>", "values": elements}
             for kind, data in documents(elements).items()]
    if selection == "integer-sequence":
        return cases
    large_count = max(elements, 65536) if selection == "all" else elements
    if selection == "all":
        cases.extend({"workload": "large-integer-sequence", "format": kind, "data": data,
                      "tokens": large_count + 1, "shape": "Seq<U64>", "values": large_count}
                     for kind, data in documents(large_count).items())
    dynamic = [(f"text-{size}", "x" * (size - 2)) for size in (64, 1024, 100 * 1024, 2 * 1024 * 1024)]
    dynamic.append(("unicode-escapes", '漢é🙂"\\\n\t\b\f\r\x00\x1f' * 4096))
    nested_maps = {f"map_{i:03}": {"z": i, "a": {"𐀀": i, "\ue000": i + 1}} for i in range(128)}
    dynamic.append(("nested-canonical-maps", nested_maps))
    stream = [padded_record(128) for _ in range(16384)]
    dynamic.append(("multi-mib-stream", stream))
    for name, value in dynamic:
        for kind in ("json", "cbor", "msgpack"):
            cases.append({"workload": name, "format": kind, "data": tree(value, kind),
                          "tokens": tokens(value), "shape": "dynamic", "values": len(value) if isinstance(value, list) else 1,
                          **({"canonical": tree(value, "cbor", True)} if kind == "cbor" and name == "nested-canonical-maps" else {})})
    compound = 0
    for _ in range(32):
        compound = [compound]
    value = MapPairs([(compound, {"z": 2, "a": 1}), ([1, [2, [3]]], 4)])
    cases.append({"workload": "deep-compound-keys", "format": "cbor", "data": tree(value, "cbor"),
                  "canonical": tree(value, "cbor", True), "tokens": tokens(value), "shape": "CBOR compound map keys", "values": 1})
    typed = [("message-64", "Record", padded_record(64)),
             ("record-large", "Record", padded_record(2 * 1024 * 1024)),
             ("long-escaped-record", "Record", {"id": 7, "text": '漢é🙂\"\\\\\\n\\t' * 4096})]
    web = {"id": 7, "method": "POST", "path": "/api/records", "agent": "goose-bench", "body": ""}
    web["body"] = "x" * (1024 - len(tree(web, "json")))
    typed.append(("web-1k", "Web", web))
    nested = {"records": [padded_record(128) for _ in range(700)]}
    padding = 100 * 1024 - len(tree(nested, "json"))
    nested["records"][-1]["text"] += "x" * padding
    assert len(tree(nested, "json")) == 100 * 1024
    typed.append(("nested-100k", "Nested", nested))
    typed.append(("typed-multi-mib", "Nested", {"records": stream}))
    typed.append(("typed-numeric-array", "Numbers", {"values": [(i * 104729) % (1 << 40) for i in range(large_count)]}))
    for count in FIELD_COUNTS:
        ordered = {f"{PREFIX}{i:03}": i * 104729 for i in range(count)}
        typed.append((f"wide-{count}-ordered", f"Wide{count}", ordered))
        typed.append((f"wide-{count}-reordered", f"Wide{count}", dict(reversed(list(ordered.items())))))
        aliased = dict(ordered)
        aliased["alias_000"] = aliased.pop(f"{PREFIX}000")
        typed.append((f"wide-{count}-alias", f"Wide{count}", aliased))
        # Unknowns deliberately share the primary hash bucket of field zero.
        target = fnv(f"{PREFIX}000") % (count + 1)
        unknown = dict(ordered)
        candidate = 0
        while len(unknown) < count + 8:
            key = f"{PREFIX}unknown_{candidate:06}"
            if fnv(key) % (count + 1) == target:
                unknown[key] = candidate
            candidate += 1
        typed.append((f"wide-{count}-unknown-collision-bucket", f"Wide{count}", unknown))
    for name, root, value in typed:
        if root.startswith("Wide"):
            count = int(root[4:])
            expected = {f"{PREFIX}{i:03}": i * 104729 for i in range(count)}
        else:
            expected = value
        # Aliases, reorderings and unknown names have no positional wire analogue.
        formats = ("json", "cbor", "msgpack", "postcard") if list(expected.items()) == list(value.items()) else ("json", "cbor", "msgpack")
        for kind in formats:
            data = tree(value, kind)
            if kind == "json" and root.startswith("Wide") and name.endswith("ordered"):
                # Escaped member spellings must use decoded-name dispatch.
                data = data.replace(PREFIX.encode(), b"\\u006cong_common_prefix_for_dispatch_field_", 1)
            cases.append({"workload": name, "format": kind, "data": data,
                          "dynamic_expected": tree(value, kind),
                          "expected": tree(expected, kind), "tokens": tokens(value),
                          "shape": root, "root": root,
                          "values": len(value["records"]) if root == "Nested" else len(value["values"]) if root == "Numbers" else 1,
                          "borrowed_root": f"Borrowed{root}" if root in ("Record", "Web", "Nested") else None,
                          "matcher_checksum": sum(range(count)) + (8 * 0xFFFFFFFF if "unknown" in name else 0) if root.startswith("Wide") else None})
    if selection == "smoke":
        names = {"integer-sequence", "typed-numeric-array", "message-64", "web-1k", "nested-100k", "wide-7-ordered", "wide-8-alias", "wide-63-ordered", "wide-64-unknown-collision-bucket", "nested-canonical-maps", "deep-compound-keys"}
        return [case for case in cases if case["workload"] in names]
    return cases
