"""Tiny ELF64 shared objects for fixtures: a dynamic section with the run path,
needed libraries and interpreter a test names, and nothing else. They are never
run; eb-local reads their program headers."""
import struct

PT_LOAD, PT_DYNAMIC, PT_INTERP = 1, 2, 3
DT_NULL, DT_NEEDED, DT_STRTAB, DT_STRSZ, DT_RPATH, DT_RUNPATH = 0, 1, 5, 10, 15, 29


def elf(needed=(), rpath=None, runpath=None, interp=None):
    strtab = bytearray(b"\0")

    def add(text):
        off = len(strtab)
        strtab.extend(text.encode() + b"\0")
        return off

    entries = [(DT_NEEDED, add(name)) for name in needed]
    if rpath is not None:
        entries.append((DT_RPATH, add(rpath)))
    if runpath is not None:
        entries.append((DT_RUNPATH, add(runpath)))
    interp_bytes = interp.encode() + b"\0" if interp else b""
    phnum = 3 if interp else 2
    phoff = 64
    interp_off = phoff + 56 * phnum
    dyn_off = interp_off + len(interp_bytes)
    dyn_size = 16 * (len(entries) + 3)
    str_off = dyn_off + dyn_size
    entries += [(DT_STRTAB, str_off), (DT_STRSZ, len(strtab)), (DT_NULL, 0)]
    dynamic = b"".join(struct.pack("<qQ", tag, val) for tag, val in entries)
    total = str_off + len(strtab)
    ident = b"\x7fELF" + bytes([2, 1, 1, 0]) + bytes(8)
    header = struct.pack("<16sHHIQQQIHHHHHH", ident, 3, 62, 1, 0, phoff, 0, 0, 64, 56, phnum, 64, 0, 0)

    def phdr(kind, off, size):
        return struct.pack("<IIQQQQQQ", kind, 4, off, off, off, size, size, 8)

    phdrs = phdr(PT_LOAD, 0, total)
    if interp:
        phdrs += phdr(PT_INTERP, interp_off, len(interp_bytes))
    phdrs += phdr(PT_DYNAMIC, dyn_off, dyn_size)
    return header + phdrs + interp_bytes + dynamic + bytes(strtab)
