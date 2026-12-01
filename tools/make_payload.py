#!/usr/bin/env python3
"""Pack a staging directory into the Supraland Online self-extracting payload.

Payload format (read by installer/sonet_logic.c):
    "SNPK" + u32 entry_count + entries
    entry = u32 name_len + name(utf8,'/') + u64 data_len + data
The build script appends this to the installer exe, then a 16-byte trailer:
    u64 payload_offset + "SONETPK1"
"""
import os
import struct
import sys


def pack(stage_dir: str, out_path: str) -> None:
    entries = []
    for root, _dirs, files in os.walk(stage_dir):
        for fn in sorted(files):
            full = os.path.join(root, fn)
            rel = os.path.relpath(full, stage_dir).replace(os.sep, "/")
            with open(full, "rb") as f:
                data = f.read()
            entries.append((rel, data))
    entries.sort(key=lambda e: e[0])
    with open(out_path, "wb") as out:
        out.write(b"SNPK")
        out.write(struct.pack("<I", len(entries)))
        for name, data in entries:
            nb = name.encode("utf-8")
            out.write(struct.pack("<I", len(nb)))
            out.write(nb)
            out.write(struct.pack("<Q", len(data)))
            out.write(data)
    total = sum(len(d) for _, d in entries)
    print(f"Packed {len(entries)} files ({total} bytes uncompressed) -> {out_path}")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print("usage: make_payload.py <stage_dir> <out_payload>")
        sys.exit(2)
    pack(sys.argv[1], sys.argv[2])