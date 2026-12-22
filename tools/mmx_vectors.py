"""mmx_vectors.py -- run every MMX instruction on this PC's own CPU (64-bit
Windows on x86) and print the checksums tests/MmxTests.lua compares with.

    python tools/mmx_vectors.py            the table for the test
    python tools/mmx_vectors.py 0xE5       each input and result of one opcode
"""

import ctypes
import struct
import sys

M32 = 0xFFFFFFFF
ROUNDS = 400
OPS = [
    0x60, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6A, 0x6B, 0x74, 0x75, 0x76,
    0xD1, 0xD2, 0xD3, 0xD5, 0xD8, 0xD9, 0xDB, 0xDC, 0xDD, 0xDF, 0xE1, 0xE2, 0xE5, 0xE8, 0xE9,
    0xEB, 0xEC, 0xED, 0xEF, 0xF1, 0xF2, 0xF3, 0xF5, 0xF8, 0xF9, 0xFA, 0xFC, 0xFD, 0xFE,
]
SHIFTS = {0xD1, 0xD2, 0xD3, 0xE1, 0xE2, 0xF1, 0xF2, 0xF3}
EDGES = [0, M32, 0x80008000, 0x7FFF7FFF, 0x80808080, 0x7F7F7F7F, 0x80000000, 0x7FFFFFFF, 0x00010001, 0x00FF0100]

kernel32 = ctypes.WinDLL("kernel32")
kernel32.VirtualAlloc.restype = ctypes.c_void_p
kernel32.VirtualAlloc.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_uint32, ctypes.c_uint32]


def native(code):
    page = kernel32.VirtualAlloc(None, 4096, 0x3000, 0x40)
    ctypes.memmove(page, code, len(code))
    return ctypes.CFUNCTYPE(None, ctypes.c_void_p)(page)


def binary(op):
    # movq mm0,[rcx]; movq mm1,[rcx+8]; OP mm0,mm1; movq [rcx],mm0; emms; ret
    return native(bytes([0x0F, 0x6F, 0x01, 0x0F, 0x6F, 0x49, 0x08, 0x0F, op, 0xC1, 0x0F, 0x7F, 0x01, 0x0F, 0x77, 0xC3]))


def inputs(op):
    seed = op

    def draw():
        nonlocal seed
        seed = (seed * 1664525 + 1013904223) & M32
        pick = seed >> 24
        return EDGES[pick % 10] if pick < 60 else seed ^ (seed >> 13)

    for _ in range(ROUNDS):
        dh, dl, sh, sl = draw(), draw(), draw(), draw()
        if op in SHIFTS:
            sh, sl = (sh if sh < 0x08000000 else 0), sl % 70
        yield dh, dl, sh, sl


def main():
    only = int(sys.argv[1], 0) if len(sys.argv) > 1 else None
    block = ctypes.create_string_buffer(16)
    for op in [only] if only is not None else OPS:
        run = binary(op)
        check = 0
        for dh, dl, sh, sl in inputs(op):
            struct.pack_into("<IIII", block, 0, dl, dh, sl, sh)
            run(ctypes.addressof(block))
            lo, hi = struct.unpack_from("<II", block, 0)
            check = ((check ^ hi) * 33 + lo) & M32
            if only is not None:
                print("%08X%08X %08X%08X -> %08X%08X" % (dh, dl, sh, sl, hi, lo))
        print("\t[0x%02X] = 0x%08X," % (op, check))


if __name__ == "__main__":
    main()
