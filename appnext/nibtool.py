#!/usr/bin/env python3
"""NIBArchive surgical string patcher.

Walks the values section of a NIBArchive, finds DATA values, and rewrites
selected string payloads, fixing the DATA length varints and the header's
offset_class_names. Everything else is copied byte-for-byte.
"""
import struct

MAGIC = b'NIBArchive'

def read_varint(buf, off):
    result = 0
    shift = 0
    start = off
    while True:
        b = buf[off]
        off += 1
        result |= (b & 0x7F) << shift
        shift += 7
        if b & 0x80:
            break
    return result, off - start

def encode_varint(value):
    out = bytearray()
    while True:
        b = value & 0x7F
        value >>= 7
        if value == 0:
            out.append(b | 0x80)
            break
        out.append(b)
    return bytes(out)

# value type -> fixed payload size (DATA handled specially, None = no payload)
FIXED = {0: 1, 1: 2, 2: 4, 3: 8, 4: 0, 5: 0, 6: 4, 7: 8, 9: 0, 10: 4}
DATA = 8

class NibFile:
    def __init__(self, raw: bytes):
        assert raw[:10] == MAGIC, 'not a nib'
        self.raw = raw
        fields = struct.unpack_from('<10i', raw, 10)
        (self.unknown_1, self.unknown_2, self.object_count, self.offset_objects,
         self.key_count, self.offset_keys, self.value_count, self.offset_values,
         self.class_name_count, self.offset_class_names) = fields
        self.values = []  # (span_start, span_end, type, data_start, data_end)
        self._walk_values()

    def _walk_values(self):
        buf = self.raw
        off = self.offset_values
        for _ in range(self.value_count):
            start = off
            _key, n = read_varint(buf, off)
            off += n
            vtype = buf[off]
            off += 1
            if vtype == DATA:
                length, n = read_varint(buf, off)
                off += n
                dstart = off
                off += length
                self.values.append((start, off, vtype, dstart, off))
            elif vtype in FIXED:
                off += FIXED[vtype]
                self.values.append((start, off, vtype, None, None))
            else:
                raise ValueError(f'unknown value type {vtype} at {start:#x}')
        self.values_end = off
        assert off == self.offset_class_names, \
            f'values end {off:#x} != class names offset {self.offset_class_names:#x}'

    def data_payloads(self):
        for (s, e, t, ds, de) in self.values:
            if t == DATA:
                yield s, e, ds, de, self.raw[ds:de]

    def rebuild(self, replacements: dict) -> bytes:
        """replacements: {span_start: new_payload_bytes} for DATA values."""
        out = bytearray()
        out += self.raw[:self.offset_values]
        for (s, e, t, ds, de) in self.values:
            if s in replacements:
                # keep original key varint + type byte, new length + payload
                type_off = s
                _k, n = read_varint(self.raw, type_off)
                type_off += n  # now at type byte
                len_start = type_off + 1
                _l, ln = read_varint(self.raw, len_start)
                out += self.raw[s:len_start]
                payload = replacements[s]
                out += encode_varint(len(payload))
                out += payload
            else:
                out += self.raw[s:e]
        delta = len(out) - self.offset_class_names
        out += self.raw[self.offset_class_names:]
        # patch header offset_class_names (9th int32 after magic => offset 10 + 9*4)
        new_ocn = self.offset_class_names + delta
        struct.pack_into('<i', out, 10 + 9 * 4, new_ocn)
        return bytes(out)

def process_nib(raw: bytes, transform) -> bytes:
    """transform(payload: bytes) -> new payload bytes or None (no change).
    Recurses into nested NIBArchives."""
    nib = NibFile(raw)
    replacements = {}
    for (s, e, ds, de, payload) in nib.data_payloads():
        new = None
        if payload[:10] == MAGIC and len(payload) > 10:
            try:
                sub = process_nib(payload, transform)
                if sub != payload:
                    new = sub
            except Exception:
                new = None
        else:
            new = transform(payload)
        if new is not None and new != payload:
            replacements[s] = new
    if not replacements:
        return raw
    out = nib.rebuild(replacements)
    # validate: reparse
    chk = NibFile(out)
    assert chk.value_count == nib.value_count
    return out
