# RVPC analysis (2026-12-20)

State of the emulator, what was unfinished, and where the time went. Every item
below is done; details of each fix are in the [engineering log](ENGINEERING-LOG.md).

## What works

- SeaBIOS + VGA BIOS POST, CD / floppy / hard-disk boot, FreeDOS 1.3 install.
- Windows 98 SE: Setup to the end, cold boot to the desktop, keyboard, PS/2
  mouse, PCI bus, PIIX3 bus-master IDE, warm reboot, shutdown.
- The same core under Lune (headless) and in Roblox Studio (Edit and Play), with
  the disk streamed from 127.0.0.1.
- Snapshots: the whole machine saved as a delta, so any boot stage can be replayed.
- 10,000+ assertions; formatter, linter and strict type check pass locally and in CI.

## Speed

| Workload | Before | After |
| --- | --- | --- |
| Busy Windows 98 kernel code (`win98_run --load cold.snap.100000m --bench 20000000 --bench-run 1`) | 0.79 M instructions/s | 5.1 M/s |
| 16-bit protected-mode code (CAB unpacking during a driver install, `--bench 20000000 --bench-run 1`) | 1.9 M steps/s | 4.1 M/s |
| MS-DOS mode at the prompt (real-mode DOS and BIOS, `--bench 40000000 --bench-run 1`) | 2.3 M steps/s | 5.1 M/s |
| Windows drivers and system files loading (protected mode, `--bench 40000000 --bench-run 1`) | 3.2 M steps/s | 4.6 M/s |
| 3D Pipes screen saver (OpenGL in software, `--bench 8000000 --bench-run 1`) | 1.7 M steps/s | 3.5 M/s |
| Direct3D software renderer (MMX, DxDiag's cube, `--bench 15000000 --bench-run 1`) | 2.9 M steps/s | 4.4 M/s |
| `REP MOVSD` from RAM to a 640×480×16 screen (test program, Cirrus) | 3.2 frames/s | 1,900 frames/s |
| `REP MOVSD` from RAM to mode 13h (test program) | 23 frames/s | 47,000 frames/s |
| Mode 12h (16 colours): filling the screen with `REP STOSB` (test program) | 13 frames/s | 36,000 frames/s |
| Mode 12h: single pixels with a bit-mask write each (test program) | 1.0 M steps/s | 4.9 M/s |
| Mode X: `REP MOVSW` from RAM to one plane set (test program) | 55 frames/s | 80,000 frames/s |
| Mostly idle desktop (`lockstep.lua cold.snap.101200m`) | 3.5 M steps/s | 11.6 M/s |
| Power-on to desktop, headless (Lune) | ~1 hour | ~15 min (~3.1 M steps/s over the whole boot) |
| Power-on to desktop, Studio Play (30 ms per frame) | ~17 min at 1.3–1.4 M/s | ~13 min at 1.6–2.3 M/s; re-measured 2026-12-21: under 7 min on the Bochs disk, ~2.7 min on the Cirrus disk; 2026-12-22: under 2 min on the Cirrus disk, at ~2.8 M/s after the ring-change work |

Studio Play is bounded by the shell's frame budget (the emulator gets 30 ms of
each 33 ms frame), so it gains less than the headless runs.

The hot spots, largest first, and what replaced them:

1. **Decode on every step** -> `core/Fast.lua` decodes an instruction once into
   a closure with its operands bound, cached per physical code page; stores into
   a cached page drop only the instructions they overlap.
2. **Registers as two 16-bit halves** -> one 32-bit register buffer shared by
   the interpreter and the cache.
3. **Data access through `linear()` + `translatePage()`** -> a 1024-entry read
   and write TLB per privilege level whose hits are plain buffer accesses.
4. **Eager flags** -> lazy flags (the last ALU operation is kept and only turned
   into EFLAGS when something can look).
5. **REP MOVS/STOS one element per step** -> one `buffer.copy` / fill per page.
6. **VGA planar rendering and text redraw** -> whole-byte lookup tables,
   per-scanline dirty tracking, text redraws only changed cells.
7. **Segment loads in protected mode** -> the parsed descriptor is kept per
   selector and reused while its 8 bytes in the GDT/LDT are unchanged.
8. **Interpreter fallbacks** -> real-mode BIOS code, interrupt shadows,
   POPF/STI, I/O, segment loads, far transfers, bit ops, multiply/divide all
   run from the cache; under 1% of a Windows boot still goes to the interpreter.

9. **Real-mode DOS and BIOS code** -> the BIOS shadow (C0000-FFFFF) and SeaBIOS's
   stack in it use the data TLB, a store into a page with decoded code first
   looks up whether any instruction lies in those 16 bytes, and INT, far calls
   and returns reload only CS.
10. **Disk sectors one word at a time** -> `REP INS/OUTS` on an IDE data port
   copies up to a whole sector at once.
11. **Jumps between code pages in protected mode** -> a code TLB remembers the
   decoded page of each linear page.
12. **A device pass every 32 steps** -> the next pass is due at the next timer, RTC
   or sound event (at most 1024 steps), or 32 steps after a port access.
13. **Far calls, returns and IRET in protected mode and V86** -> done in the cache,
   with the CS descriptor remembered.
14. **Interrupts, faults and returns between rings** -> 32-bit gates to ring 0,
   V86 monitor traps and the way back are done in the cache.
15. **Page-table bookkeeping** -> a frame that is no longer a page table is plain
   RAM again, and a changed entry drops only the TLB slots that used it.

16. **x87 and MMX** -> decoded once and run from the cache, with the same code as the
    interpreter: floating point 3 to 5 times as fast.
17. **Video memory one byte at a time** -> string moves and single accesses use the
    linear framebuffer and the mode 13h window directly while the card would only
    store or return the bytes: a full-screen copy is hundreds of times as fast.
18. **The page directory rewritten on every process switch** -> a slot that keeps its
    value or was not present is a plain store.
19. **MMX through a stand-in for the CPU** -> each kind of MMX instruction has its own
    closure that reads and writes its 8 bytes at once.

Every cache path is checked against the interpreter: `tests/FastTests.lua`
runs small programs both ways at every chunk size and random ones in real mode,
rings 0 and 3 and V86 mode with page faults that restart, and `tools/lockstep.lua`
runs a Windows checkpoint on both and compares registers every chunk and all of
RAM periodically (identical over 4M steps on eight checkpoints after the latest change, and over
320M+ steps from power-on when the cache was written).

## Unfinished at the start, now done

CPU
- [x] Decoded-instruction cache, 32-bit register file, data TLB, lazy flags, REP chunks.
- [x] SHLD/SHRD OF, PUSHFD VM/RF, 32-bit BOUND, LEAVE stack size.
- [x] Pentium MMX: CPUID, MMX, CMPXCHG8B, RDTSC, MSRs (checked against a real CPU).
- [x] Undefined opcodes raise #UD everywhere instead of stopping the host;
      undeliverable faults double-fault and reset.

FPU
- [x] FXTRACT result order, FBSTP indefinite, FSAVE/FSTENV real-mode layout
      (whole x87 checked against a hardware FPU's results).

Devices
- [x] UART IRQ4 raised by the machine loop (gated by OUT2); COM1 and LPT1 reset with the machine.
- [x] COM1 loopback latches CTS, DSR and DCD changes and falling RI until the guest reads MSR. Modem status has the lowest interrupt priority.
- [x] ATA error register after reset/diagnostics; ATAPI byte-count chunking; DMA waits for START.
- [x] NE2000 receive ring: long frames, BNRY, wrap-around; virtual ISP answers DNS and HTTP.
- [x] FDC VERIFY and ND bit; RTC periodic flag; XMS error codes; PIT one-shot; SB16 commands.

Video
- [x] VGA 3C2/3C0/3DA read-back.
- [x] VBE linear framebuffer path checked end to end (`tests/VbeTests.lua`).

Project
- [x] CI installs `luau-analyze`, so the type check runs.
- [x] README CI badge points at the repository.
- [x] Final Windows 98 cold boot under Lune and in Studio Play: desktop,
      keyboard, mouse (pointer moved and clicked OK, Cancel and Start).

## Limits that are not emulator bugs

- **Colours:** Windows 98's own driver for a plain PCI VGA offers 640×480×16.
  For more, use the optional Cirrus CL-GD5446 card (`video = "cirrus"`):
  Windows installs its own Cirrus driver from the CD and runs up to 1280×1024
  in High Color. The Bochs VBE interface would need a third-party driver.
- **Teal is `#55AAAA` on the Bochs card:** Windows' 16-colour VGA driver sets that
  palette itself (headless and Studio agree); the Cirrus driver shows `#008080`.
- **Guest date:** the RTC starts at 2026-01-01 so runs are deterministic; a
  disk last used in another daylight-saving period shows Windows' one-off
  "New clock settings" notice at boot. Booting such a disk once with
  `win98_run --rtc-date 2026-01-01` and shutting down clears it for good.
- **Studio's synthetic mouse** (the MCP input tool) produces no relative motion
  while the mouse is locked, so automated pointer checks go through the shell's
  `RvpcCmd` `move` verb; a real mouse drives the guest directly.
