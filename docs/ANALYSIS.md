# RVPC analysis (2026-12-20)

State of the emulator, what is unfinished, and where the time goes. Items are
ticked as they land; details of each fix are in the [engineering log](ENGINEERING-LOG.md).

## What works

- SeaBIOS + VGA BIOS POST, CD / floppy / hard-disk boot, FreeDOS 1.3 install.
- Windows 98 SE: Setup to the end, cold boot to the desktop, keyboard, PS/2
  mouse, PCI bus, PIIX3 bus-master IDE, warm reboot, shutdown.
- The same core under Lune (headless) and in Roblox Studio (Edit and Play), with
  the disk streamed from 127.0.0.1.
- Snapshots: the whole machine saved as a delta, so any boot stage can be replayed.
- 2153 assertions, formatter, linter and strict type check pass locally.

## Speed

Measured under Lune with `win98_run --load SNAP --bench 20000000 --bench-run 1`:

| Workload | Before |
| --- | --- |
| Windows 98 boot, busy (`cold.snap.100000m`) | 0.79 M instructions/s |
| Windows 98 desktop, mostly idle (`cold.snap.101200m`) | 3.91 M steps/s |

Every instruction is fetched and decoded from scratch. Hot spots, largest first:

1. **Decode on every step**: prefix loop, ModRM/SIB walk and operand fetch,
   each through several function calls. Windows re-runs the same code, so
   decoded instructions should be cached per physical code page.
2. **Registers as two 16-bit halves** (`r` / `rHi`): a 32-bit read is two table
   loads, a shift and an OR.
3. **Data access**: `linear()` then `translatePage()` then range checks, ~0.1 us
   per access even on a TLB hit.
4. **Eager flags**: ZF/SF/PF/AF/CF/OF computed by every ALU instruction, though
   the next one usually overwrites them.
5. **REP MOVS/STOS** one element per step through the generic path.
6. **VGA**: planar rendering and text redraw without native code or lookup tables.

## Unfinished

CPU
- [ ] Decoded-instruction cache, 32-bit register file, data TLB, lazy flags, REP chunks.
- [ ] SHLD/SHRD OF, PUSHFD VM/RF, 32-bit BOUND, LEAVE stack size.
- [ ] Undefined opcodes in real mode stop the host instead of raising #UD.

FPU
- [ ] FXTRACT result order, FBSTP indefinite, FSAVE/FSTENV real-mode layout.

Devices
- [ ] UART IRQ4 never raised by the machine loop.
- [ ] ATA error register after reset/diagnostics; ATAPI byte-count chunking.
- [ ] NE2000 receive ring: long frames, BNRY, wrap-around.
- [ ] FDC VERIFY and ND bit; RTC periodic flag; XMS error codes.

Video
- [ ] VGA 3C2/3C0/3DA read-back.
- [ ] VBE linear framebuffer path checked end to end.

Project
- [ ] CI is red: `rokit` installs `luau` but not `luau-analyze`, so the type check cannot start.
- [ ] README CI badge points at the old repository name.
- [ ] Final Windows 98 cold boot and input check under Lune and in Studio Play.
