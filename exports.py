#!/usr/bin/env python3
"""Prints the C API an MSVC archive defines, one symbol per line.

Reads the COFF symbol table of every archive member: an external symbol in a
section whose name starts with FPDF or FORM_ is one of the API's entry points,
and the rest of the archive is C++ internals.
"""
import struct
import sys

AR_MAGIC = b"!<arch>\n"
# Symbols that are not in a section: undefined, absolute, debug.
FIRST_SECTION = 1
EXTERNAL = 2


def members(data):
    if not data.startswith(AR_MAGIC):
        raise SystemExit("%s is not an archive" % sys.argv[1])
    at = len(AR_MAGIC)
    while at + 60 <= len(data):
        header = data[at:at + 60]
        name = header[:16].strip()
        size = int(header[48:58].strip() or b"0")
        body = data[at + 60:at + 60 + size]
        at += 60 + size + (size & 1)
        # The linker members: symbol index, long names, extended names.
        if name in (b"/", b"//") or name.startswith(b"/<"):
            continue
        yield body


def defined_api(body):
    if len(body) < 20 or struct.unpack_from("<H", body, 0)[0] != 0x8664:
        return
    symtab = struct.unpack_from("<I", body, 8)[0]
    count = struct.unpack_from("<I", body, 12)[0]
    if not symtab or not count:
        return
    strings = symtab + count * 18
    i = 0
    while i < count:
        at = symtab + i * 18
        ent = body[at:at + 18]
        if len(ent) < 18:
            return
        i += 1 + ent[17]  # skip this symbol's auxiliary records
        section = struct.unpack_from("<h", ent, 12)[0]
        if ent[16] != EXTERNAL or section < FIRST_SECTION:
            continue
        if ent[:4] == b"\0\0\0\0":
            start = strings + struct.unpack_from("<I", ent, 4)[0]
            name = body[start:body.find(b"\0", start)]
        else:
            name = ent[:8].rstrip(b"\0")
        if name.startswith((b"FPDF", b"FORM_")):
            yield name.decode()


data = open(sys.argv[1], "rb").read()
for name in sorted({n for body in members(data) for n in defined_api(body)}):
    print(name)
