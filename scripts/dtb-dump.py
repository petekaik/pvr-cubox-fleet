#!/usr/bin/env python3
"""Minimal flattened-device-tree (DTB) walker.

No dtc/libfdt needed. Usage:
    scripts/dtb-dump.py <file.dtb> [substring-filter]

With a filter, prints every node whose path or compatible contains it:
    /soc/tempmon
      compatible:   fsl,imx6q-tempmon
      status:       disabled

With no filter, lists every node carrying an explicit non-okay status -- the
quickest way to see what a board file or uBoot has switched off.
"""
import struct
import sys

FDT_BEGIN_NODE, FDT_END_NODE, FDT_PROP, FDT_NOP, FDT_END = 1, 2, 3, 4, 9


def load(path):
    with open(path, "rb") as fh:
        blob = fh.read()
    magic = struct.unpack_from(">I", blob, 0)[0]
    if magic != 0xD00DFEED:
        raise SystemExit(f"not a DTB: magic {magic:#x}")
    off_struct = struct.unpack_from(">I", blob, 8)[0]
    off_strings = struct.unpack_from(">I", blob, 12)[0]
    size_strings = struct.unpack_from(">I", blob, 32)[0]
    size_struct = struct.unpack_from(">I", blob, 36)[0]
    return (blob[off_struct:off_struct + size_struct],
            blob[off_strings:off_strings + size_strings])


def cstr(buf, off):
    return buf[off:buf.index(b"\0", off)].decode("utf-8", "replace")


def walk(struct_blk, strings):
    """Yield (path, props) for every node, deepest-first as END_NODE is seen."""
    pos = 0
    stack, props = [], []           # parallel stacks; props[-1] = current node
    while pos < len(struct_blk):
        tok = struct.unpack_from(">I", struct_blk, pos)[0]
        pos += 4
        if tok == FDT_BEGIN_NODE:
            name = cstr(struct_blk, pos)
            pos += (len(name) + 1 + 3) & ~3
            stack.append(name)
            props.append({})
        elif tok == FDT_END_NODE:
            name = stack.pop()
            node = props.pop()
            yield "/" + "/".join([c for c in stack + [name] if c]), node
        elif tok == FDT_PROP:
            plen, nameoff = struct.unpack_from(">2I", struct_blk, pos)
            pos += 8
            if not props:
                raise SystemExit("malformed: property outside any node")
            props[-1][cstr(strings, nameoff)] = struct_blk[pos:pos + plen]
            pos += (plen + 3) & ~3
        elif tok == FDT_NOP:
            continue
        elif tok == FDT_END:
            return
        else:
            raise SystemExit(f"malformed token {tok} at offset {pos - 4}")


def prop(node, key):
    raw = node.get(key)
    if raw is None:
        return None
    return " | ".join(p.decode("utf-8", "replace") for p in raw.split(b"\0") if p)


def main():
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    struct_blk, strings = load(sys.argv[1])
    filt = sys.argv[2].lower() if len(sys.argv) > 2 else None

    if filt is None:
        off = []
        for path, node in walk(struct_blk, strings):
            st = prop(node, "status")
            if st and st != "okay":
                off.append((path, st))
        print(f"{len(off)} node(s) with an explicit non-okay status:\n")
        for path, st in sorted(off):
            print(f"  {st:12s} {path}")
        return

    hits = 0
    for path, node in walk(struct_blk, strings):
        if filt in (path + " " + (prop(node, "compatible") or "")).lower():
            hits += 1
            print(path)
            for key in ("compatible", "status"):
                val = prop(node, key)
                print(f"    {key + ':':14s}{val if val is not None else '(none: enabled by default)'}")
    print(f"\n{hits} node(s) matched {filt!r}")


if __name__ == "__main__":
    main()
