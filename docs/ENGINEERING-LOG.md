# Engineering log - RVPC

Windows 98 SE on a real 486/Pentium-class PC inside Roblox.

## Current state (2026-11-18) - read this first

## Update (later 2026-11-18): the IRQ0 stall is explained and fixed; a new derail follows it

**Root cause of the IRQ0 stall (fixed in `fa8e0d0`):** `IRQSTALL` starts at 1438M steps. The machine is in protected mode at
CPL 3 (selector 03A7, DPL 3) with IOPL=2 and a 16-bit TSS, so `out 0x20,al` (the extender's PIC EOI) raises #GP forever
(INT 0Dh at 03A7:287, about 220 per 100k steps) and IF stays 0. IOPL had been clobbered because POPF/IRET let ring-3 code
overwrite IOPL and IF. They now follow x86: only CPL 0 changes IOPL, IF changes only when CPL <= IOPL (`privilegedFlags`
in `core/Cpu.lua`, tests in `tests/Cpu386Tests.lua`).

**Checkpoint bug fixed (`cbb47f1`):** `vga.info` aliased the shared `MODES[3]` table, so restoring a checkpoint mutated a
module constant and every later fresh machine inherited the mode (a checkpoint saved from an already-loaded machine could not
be loaded). `vga.info` is now a per-machine copy. Checkpoints taken before this change and saved from loaded machines are
unusable; `win98.snap.*` from the original driver run are fine to load. `win98_run` now prints `IRQSTALL since N`.

**New failure after the fix (not understood yet):** from the corrected checkpoints SETUP now faults at 1438M instead
(`bad FF /7 at 06DF:8492`). Straight-line execution runs through DOS data (the CDS/directory cache) because a `retf` at
`4974:E27B` returns to `0000:0000` (a null far pointer; the IVT is then executed as code for ~1400 steps, then a DOS INT 21
return lands in 06DF:817B). So the question is where that null far pointer on the stack/table comes from (the routine at
4974:E246-E27B and its caller around 4974:CCA..F873). Reproduce in about 50 s: `lune run tools/win98_run.lua --load
tools/out/w98n.snap.1400m --budget 1440` (make `w98n.snap.1400m` with `--load tools/out/win98.snap.1250m --save-every 100
--save tools/out/w98n.snap --budget 1400`).

Narrowed further: the routine at 4974:E260 is an INT 10h hook (IVT[10h]=1B9F:191C) whose tail chains to the previous handler with `push [040F:010A]; push [040F:0108]; ... retf 2`. That slot (physical 0x41F8) is 0000:0000 for as long as I looked (since at least 1300M), so the first INT 10h the hook does not handle itself jumps to 0:0. The failing call is DOS's console output (INT 29h at FE2E:25A6 -> INT 10h at FFFF:6C8 in the HMA). Open question: who should have stored the old INT 10h vector in that slot (the hook's install code, or memory that was zeroed/overwritten afterwards)? Watch physical 0x41F8 from the start of the extender's load.

**Better lead than the null INT 10h slot (found later the same day):** the null-slot chain is a symptom. The real problem is that code at `4974:F5AE` is garbage. `6C77 push cs; call F5AE` (legit near call) enters a stretch that, in checkpoints 500m..1437m, holds a high-entropy byte pattern (`FA EE F8 6E 0C FB 17 73 ...`, physical 0x58CEE). In checkpoint 250m the same bytes were real code/data (`8C D8 90 45 55 8B` = mov ax,ds; nop; inc bp; push bp; mov bp,sp). So conventional memory that held resident extender/loader code at 250M was overwritten with what looks like CAB/file data during the copy phase (250M-500M), and the guest still calls into it at 1438M. Candidates: (1) our IDE/PIO/DMA path writing a sector buffer to the wrong physical address (check the PRD/DMA targets and `INT 13h` ES:BX handling for reads that cross 64 KiB or wrap), (2) an MCB/arena disagreement (guest freed or reused memory because INT 12h / the BIOS memory map / the XMS or UMB info we report differs from what it expects). Next step: diff conventional memory 0x40000-0x60000 between checkpoints 250m, 300m and 500m (make 300m..450m with `--save-every 50`) to find the first write into 0x58CEE and its source (which INT 13h/IDE read, buffer address and length).

**Who overwrites it (measured):** from `w98e.snap.375m` (made with `--load tools/out/win98.snap.250m --save-every 25 --save tools/out/w98e.snap --budget 500`; the loaded Windows code there is a real far-prolog `8C D8 90 45 55 8B EC` at 4974:F5C0) the first write into physical 0x58CEE happens between 382M and 383M steps, executed by a protected-mode instruction at `041F:11FF` (a rep move; DS=0427, ES=042F with base 0x58C40, DI about 0x121, A20 on, CR0=1, no paging). So the extender maps selector 042F onto real-mode memory at paragraph 0x58C4 and copies data into it, while a Windows code segment loaded at 4974 (physical 0x49740..0x59740) still occupies that range. Either the extender's allocation overlaps the module (its memory map comes from our INT 15h / INT 12h / XMS answers or the DOS arena) or DOS handed out paragraphs it had already given to the module. Next: log INT 21h AH=48h/49h/4Ah results and INT 15h AH=88h/E801h/E820h answers up to 383M and compare against the 4974 module's range.

**DOS arena at 375m (so the overlap is inside the guest's own heap):** `DOSSETUP` 22FF..4240, `dosxg` 424E..47C2, then `krnl386` 47D1..9FFF (0x582F paragraphs: it owns all remaining conventional memory). Both the module at 4974 and the block at 58C4 therefore live inside krnl386's private heap, so DOS did not hand out overlapping memory; krnl386's own sub-allocator (or a discard/reload of the 4974 segment) put new data at 58C4 and the later `call F5AE` still assumes the old contents. Note F5AE at 250m is a table (`09 08 07 06 06 05 ...`) followed by a far-prolog function at F5C0, so check whether the call target should be F5C0 (a call/offset computed 0x12 low) rather than assuming the data was overwritten. Reading the krnl386 heap (global arena headers in its first segment) at 375m vs 400m would show whether the 4974 segment was freed before 382M. A 16-bit disassembler is available: `python -c "import capstone"` (feed `m.mem:read8` bytes, mode CS_MODE_16).

**Correction after tracing selector 042F (supersedes the 'overwritten code' theory):** LDT selector 042F is a 1 KB data window (base 0x58C40, limit 0x3FF) created at 191M-192M steps by DOSX code at 0367:2B74/2B7C, and the 382M `rep movsb` (041F:11FF, 0x104 bytes from 0427:00DC) legitimately fills it. Base 0x58C40 equals `4974:F500`, so that window is the module's own data block at the end of segment 4974, and `4974:F5AE` is a table inside it (250m: `09 08 07 06 06 05 04 04 03 03 02 02 01 01 01 00 00 00`, then a far-prolog function at F5C0). The call at `4974:6C77` (`nop; push cs; call F5AE`, the loader's patched same-segment far call) therefore targets data: either the fixed-up target is 0x12 bytes low or the module image is displaced by 0x12 bytes relative to the layout the fixups assume (check how the module is read: INT 21h AH=3Fh into 4974:0 via `B4 3F CD 21` at F51D, any short read / offset handling in the guest's loader, or our ISO/IDE/PIO read returning a count or alignment the loader does not expect). The bytes executed at F5AE (`FA EE F8 6E` = cli; out dx,al; clc; outsb) also do stray port I/O. Tooling: `win98_run --watch PHYS --watch-len N [--watch-step 1] [--watch-stop 1]` prints every change (chunk mode) or the writing instruction (step mode, up to 40 hits); checkpoints from boot are `w98b.snap.25m` to `.250m` (every 25M).

**Probing technique that worked:** load a checkpoint, wrap `m.cpu.executeStep` with a function that records `cs:ip` into a
ring buffer, then call `m:run(1000000)` twice. Results depend on the `m:run` chunk size (IRQ delivery granularity), so use
the same 1M chunks as `win98_run` or the failure does not reproduce. Keys are injected by the driver every 80M steps after
580M; a bare probe misses those and diverges.

**Win98 SETUP is past the old faults but hangs at the graphical wizard.** The fix `7e17181` (retf #NP) is confirmed:
SETUP no longer Bad-Faults at 2761M steps. The wizard ("Preparing to run Windows 98 Setup", progress 100%) draws at about
580M steps and then nothing advances through 4.5B (`END budget`, no reboot). Evidence: `irqCount` is frozen at 12186 from
~1.5B on (no further IRQs, so no timer ticks), the screen text never changes, and the machine sits in a ~450 instruction
loop: PM<->RM switches via selectors 0053/0070/0078 (DOS extender), lots of `mov sreg`, `66`/`67` prefixes, `cr0` flips to 0
(checkpoint 4000m shows `cr0=0`, cs:ip 024C:17D). **First thing to find:** why IRQ0 stops. Check PIC IMR / the PIT channel-0
state at checkpoints 1500m vs 2000m (`probe_vga_inspect.lua` shows how to load one), whether `channel0Divisor` (set to 1 at
500M by the driver) or the guest masks IRQ0, and whether the extender's wait loop needs an RTC/IRQ8 tick instead.

**Tooling added this session (all committed, gate green):**
- `core/Snapshot.lua` + `tests/SnapshotTests.lua`: delta checkpoints of a whole Machine against a freshly built one.
  Verified identical resume at 150M steps. Not captured: functions/closures state, metatables.
- `tools/win98_run.lua`: headless Win98 SETUP driver. `--budget M`, `--save-every M --save path`, `--save-at M`,
  `--load path`, `--verify M --verify-span M`. Needs `media/win98se-ide.iso`, `media/win98-hdd-xms.img`,
  `media/win98-boot.img`, `roms/` (all git-ignored). Writes `tools/out/w98_NNN.ppm` every 80M steps after 580M.
- Checkpoints from the last run are in `tools/out/win98.snap.<N>m` (every 250M to 4500m, ~20 MiB each, git-ignored). Resume
  any of them in about 15 s instead of replaying: `lune run tools/win98_run.lua --load tools/out/win98.snap.2250m`.
- Local, git-ignored probes (names match `probe_*`): `probe_bench.lua` (steps/sec + register fingerprint from a checkpoint,
  `--span M`), `probe_hist.lua` (address/opcode histogram), `probe_micro.lua`/`probe_micro2.lua` (synthetic loops),
  `probe_vga_inspect.lua` (CRTC dump). Recreate from `win98_run.lua`'s `build()` if they are missing.
- Use `tools/bin/lune.exe` (the Downloads copy of lune was deleted). Never `taskkill /IM lune.exe`: it kills other jobs.

**Rendering defects seen in the headless screenshots (not fixed):** (1) the first ~32 scanlines show stable stale
text-mode-looking junk (identical in every shot; CRTC line compare is 0x3FF so it is not split screen; start address 0);
(2) wide glyphs `W`/`w` render blank ("Windows" -> "jndo  s"), 'i' looks like 'j'; suspect a guest font-blit path or an
emulated instruction, not the host presenter. RVPC has never been visually verified in Studio.

**Performance (measured, details for whoever picks this up):** about 0.64-0.9M emulated steps/s in Lune (a real 486 is 50x+
faster). Findings so far:
- Per-step cost is dominated by `Cpu.executeStep` itself, not `Machine.run` (synthetic NOP loop: executeStep alone ~= through
  `run`). `fetch8` is only ~0.12 us.
- `Cpu.step` (used when CR0.PG is set) allocated a closure per instruction for `pcall`; now `pcall(executeStep, self)`
  (committed; no measurable effect on the real-mode checkpoints because none has paging on).
- In a minimal-config machine, assigning `nil` to the absent fields `oseg`/`osegReg`/`rep`/`faultIP`/`faultCS` at the top of
  `executeStep` triggered a Luau table rehash every instruction (~2 us of ~2.5 us; synthetic loops ran 3.5-5.7x faster when
  guarded with read-before-write). **On the real Win98 machine that change was 6-10% SLOWER** (best-of-3 at checkpoint
  500m: old ~830k, nil-guard ~700-780k), so it was reverted. The cliff depends on how full the `Cpu` table is; do not
  assume it applies. A prefix-byte lookup table (`PREFIX_BYTES[op]`) looked neutral-to-positive (within noise).
- Benchmark protocol that works: `probe_bench.lua --load <snap> --span 4`, best of 3, nothing else running; compare the
  printed `FINGERPRINT` line between old and new code (must be identical) before trusting a speedup. Single runs vary +-10%.
- Untested ideas: decoded-instruction cache, cheaper segment-register loads (the hang loop is dominated by them), cache the
  per-instruction `baseOperand32` state, hoist the per-step device polling in `Machine.run`.

**Repo state:** `master` and `main` pushed. `.mcp.json` has an uncommitted local change (GitHub MCP entry removed): leave it.
`gh` is logged in as `claykrs`. Rules: no Co-Authored-By trailers, never commit media/ROMs/ISOs, gate must print CHECK PASSED,
`main` is a single squash commit refreshed with `git commit-tree master^{tree}` and pushed by commit id (the branch is checked out
in another worktree, so do not `branch -f` it).

## Win98 SETUP phase-2 temp-write error — RESOLVED (cpu: CMPS/SCAS flag width)

**Root cause (fixed in `core/Cpu.lua`):** `stringOp` passed its raw byte-count
width (2/4) to `doALU` as the flag-width argument, but `doALU`'s width mapper
only recognizes 32/16/true/8 — width 2 silently fell through to 8-bit flags.
Every REPE/REPNE CMPSW/CMPSD/SCASW therefore judged a 16/32-bit compare by the
LOW BYTE of the result only.

The visible Win98 failure chain: SETUP's AH=3Ch create of
`C:\WININST0.400\COMM.DRV` walks the BIOS-segment device-header chain with
`repz cmpsw` (FF39:8A65) comparing the parsed name against each device name.
"COMM    " vs "COM1    " differs at word 1 (0x314D vs 0x4D4D → result 0xE400,
high byte nonzero, low byte zero), but the 8-bit-flag compare called it EQUAL.
The kernel concluded the new file was the COM1 character device and initialized
its SFT entry (table 0x0BA1:0000 entry 0, JFT[7]=5) with device-info 0x00C0 and
the COM1 device-header pointer 0070:006A. The following AH=40h of COMM.DRV's
9280 bytes then took the cooked character-device write path: byte-at-a-time
device requests scanning for Ctrl-Z, finding the 0x1A byte at buffer offset
0x071B, and returning AX=1820 (0x071C) with CF=0 — a "successful" short write
with no ATA command, no INT 13h, and no FAT allocation. SETUP read AX<CX as
disk-full, printed the temp-directory error, and the kernel's rollback zeroed
its FAT cache and flushed it (lba 64/320). The identical GDI.EXE AX=0x071C
signature from the pre-ab997de state was the same mechanism one file earlier.

With the fix COMM.DRV's 9280 bytes write in full and the copy advances well
past it: the post-fix run reaches 188M steps (vs the old 137M failure),
int13=740, int21=12081 — 276 more file operations — and enters SETUP's
protected-mode transition (CR0.PE=1, segment 0367) before faulting on
`0F FF` at 0367:AF59. That `0F FF` is a NEW, separate frontier (an undefined
opcode inside the early PM phase; same class as the FreeDOS `0F 10` slide —
verify data before blaming the decoder).

Diagnosis tooling (gitignored probes): `probe_win98_phase2.lua` (per-command
IDE ring + INT watches + FAT write watch), `probe_win98_cabtrace2.lua`
(per-step CPU trace of the failing AH=40h with registers, opcode bytes and
FAT-cache writes), `probe_win98_sftwatch.lua` (SFT/JFT dump + write watch),
and `probe_win98_cabtrace3.lua` (create/write tracing with kernel-variable
snapshots). Evidence: int13=629, int21=11805, packet=496 every run — the IDE
layer is fully green (all 928 commands clean; writes land at the expected
LBAs), INT 13h never fails, and the failure is entirely DOS-internal.

Also landed: the IDE PIO write path now models the real media-commit delay —
after the last data word the device reports BSY and completes (DRDY + INTRQ)
only after `Ide.advance()` ticks (`WRITE_COMPLETION_DELAY` steps, wired
per-step in `Machine.run`). Previously the write completed instantly at the
last data write, so a driver polling status observed the completion before
the interrupt. Setup's phase-1 copy still runs identically with the delay.

## Pre-installed FreeDOS image (M2.5) — RESOLVED: boots to C:\>

A headless driver (`tools/_hinstall.lua`) drives the whole FreeDOS install in
the Lune harness: the settle-repress key pattern (keys pressed right after a
prompt paints are eaten by the installer's keyboard purge — press, settle
~12M steps, re-press) walks language → FDI → proceed/format prompts →
partition Success → reboot → format → sys-transfer. Dumping C: at
"Set active boot partition" (media/fd13-c.img, 1 MiB payload, 64K-alignable)
yields an image whose MBR→VBS→kernel chain boots. The install itself is
verified pristine: an instrumented replay (tools/_hinstall_trace.lua) dumps a
C: byte-identical to fd13-c.img.

The reported 0FF7:F7AF `0F 10` (SSE MOVUPS) fault was never a CPU bug. The
lost step that turned fd13-c.img into media/_test_hdd.img (32 MiB pad +
CONFIG.SYS/AUTOEXEC.BAT pre-write) corrupted the disk three ways: it shifted
KERNEL.SYS and COMMAND.COM forward by exactly 2 bytes (two leading zeros, two
tail bytes lost), claimed clusters 4/5 — the middle of COMMAND.COM's chain
3..44 — for the two small files, and stamped FAT1[4]=FAT1[5]=0xFFFF over that
chain (FAT2 kept the true chain; DOS reads FAT1). The kernel therefore read a
4 KB truncation of COMMAND.COM, and its exec jumped to the (correct) entry
0FF7:8410 inside zeroed memory; the CPU slid through `00 00` bytes until the
`0F 10` bytes of the exec handoff frame at 0FF7:F7AF faulted as an
unimplemented SSE opcode.

tools/_fixfd13.lua rebuilds _test_hdd.img from the pristine dump and
pre-writes CONFIG.SYS/AUTOEXEC.BAT correctly (root entries + both FAT copies
+ data on genuinely free clusters 68/69), then verifies every file chain in
both FATs. tools/_boothdd.lua on the rebuilt image reaches the prompt:
kernel banner → InitDisk → CONFIG.SYS (the DRIVPARM line logs a guest-syntax
warning and is skipped) → FreeCom 0.85a → AUTOEXEC → `C:\>` at ~10.8M steps.

CPU two-byte coverage touched while closing this: 0F B0/B1 CMPXCHG (the one
missing 486-era instruction) and the 0F 18-1F hintable-NOP family (as
modrm-consuming no-ops so newer toolchains' long NOPs run). MOVZX/MOVSX/
BSF/BSR/BSWAP/SHLD/SHRD/IMUL/Jcc/SETcc/LFS/LSS/LGS/BT* were already present,
and the 66-prefixed two-byte dispatch is now covered by tests (five new
CpuTests cases). The Win98-lane FF39 FAT-cache mis-execution is a different
frontier and is not reproduced by the FreeDOS boot.

Also landed this round: the OTI "No drives found" root cause (ab997de) —
empty IDE device positions now float the ISA bus (0xFF reads, lost writes,
no phantom ATAPI signatures), matching real hardware; Win98 SETUP passes CD
detection and reaches the CAB-copy blocker.

## Update (2026-11-18, module layout at 4974)

The 1438M call at `4974:6C77` (`nop; push cs; call F5AE`, same bytes from 192M on) targets the middle of a lookup table, 0x12 below the function at `F5C0`. The module is real-mode segment `4974` (phys `0x49740`); the loader (PM code at `02EF:7A1D`, step 191M-192M) writes the patched call. Memory layout at 192M, identical to 250M, so nothing overwrites it before the 382M fill:

- `4974:F500..F542` is the last function of a code segment ending in `pop bp; dec bp; retf`; it still holds an unresolved far call (`9A FFFF 0000`).
- `F544..F58E` is an NE relocation table (count 9, 8-byte records), then zeros, then a 32-byte lookup table at `F5A0`, then real functions from `F5C0` (a keyboard-controller poll routine).
- Unresolved `9A FFFF 0000` fixups exist only at `F52F`, `FA23`, `FAA4`: everything from F500 up is raw, unrelocated data, so the code segment is only `F543` bytes and the callers' target `F5AE` is outside it.
- Seven callers share target `F5AE`; every other call target below F500 lands on a prologue.

Reading: the loader computed the near-call target from a relocation record that does not belong to this segment (or segment 4974 was given a wrong size), so look at the segment-table/relocation read that feeds `02EF:7A1D` next. New tool: `tools/win98_run.lua --load SNAP --dump ADDR [--dump-len N]` prints physical bytes from a checkpoint and exits. Checkpoints `tools/out/w98b.snap191/192` bracket the load (ignored files).

## Update (2026-11-18, later: the 4974 call is a symptom, the real derail is a stack-return chain in the HMA)

Correction to the entry above. The call at `4974:6C77` is not the first bad event. Tracing from `tools/out/w98n_1437.snap` with the new `--ring-at CS:IP [--ring-len N]` option (prints the last N executed `cs:ip` and registers when that address is reached) shows:

- The `call far [cs:241C]` at `1B9F:18E0` (an interrupt-hook chain) normally reaches `1B67:0104`. On its fourth execution the instruction bytes had become `2E FF 1E 1C 6E`: the displacement byte at `1B9F:18E4` went from `24` to `6E`, so the pointer read came from ASCII text (`ultIcon"` = `4974:6C75`). That is how execution reached `4974:6C75` and then `F5AE`.
- The corruption is done by a zero sled: execution slides through `0575:0003..FFFF` (`add [bx+si],al` over zero bytes, hundreds of thousands of steps) and its writes damage nearby code. `--watch 0x1D2D3 --watch-step 1` names the writer as `0575:1D48`.
- The sled starts from a bad return: DOS code in the HMA (`FE2E:` = linear `0x100000+`, A20 is on) runs the BCD date routine at `FE2E:288F` (`INT 1Ah AH=4`), then `ret`s along a chain `FE2E:295D -> BCA3 -> A324 -> A3E2 -> 1E8B -> 1EDA` and the last `ret` pops `0575:0002`. The stack is `1B9F:2679` (the word there is `BCA3` before the window starts, so it was pushed earlier than 1437M).
- Nothing in the 4974 segment layout notes above needs fixing: segment 1 of that NE module is `C571` bytes with calls beyond it (those are the linker's `push cs; call` thunks into the module's other segments), and the data at `5896:0` is seg 2 loaded by the DOSX real-mode copier `1B9F:0479`.

Next step: find which `call`/`ret` pair on this chain is unbalanced, i.e. who pushed `BCA3` at `1B9F:2679` and why the chain from `A324` returns into `1E8B`. Take a checkpoint before 1437M (`tools/out/w98n.snap.1400m`) and `--ring-at FE2E:288F --ring-len 400` to see the entry. Tools added this pass: `--dump ADDR [--dump-len N]`, `--ring-at CS:IP [--ring-len N]`, and `--watch-step` now prints the pre-instruction `ecx/esi/edi/ds/es`.

## Update (2026-11-18, later still: the bad return chain is DOS console output via INT 29h)

Further narrowing of the 1438M derail (all from `tools/out/w98n.snap.1400m`, run with the driver):

- The HMA code involved is the DOS console path: `FE2E:259E` is a `les/mov al,es:[di]; int 29h; loop` string writer, `FFFF:06C0..06CE` is the INT 29h/INT 10h shim (`lcall [40h]`, `pop ds,bx,bp,di,si,ax; iret`), and `FE2E:E2A2..E430` is the I/O buffer routine that calls it.
- The INT 29h `iret` lands correctly at `FE2E:25A6`. The failure is the next `ret` at `25A9`, which pops `259A` (the middle of an instruction), then `259D` pops `E3D1` (also mid-instruction; the instruction there is the 5-byte `mov cx,ss:[607]` at `E3CE`). After that the chain `E430 -> 878B -> 252C -> 28A3` follows, then the zero sled.
- So the two words at `1B9F:2661..2664` hold `259A`/`E3D1` instead of a valid return address. The first writer from 1400M is `FE2E:E420` (`call E2A2`, pushes `E423`); later writers are `4689:074B/0750`, `FE2E:E2A2/E2A3` and SeaBIOS `F000:FE75/D378/D40D`. The next step is to watch `0x1E051` only inside the last pass (checkpoint just before the final INT 29h) to see which of those leaves `259A` there; compare with `1B9F:2663`.
- A reference emulator is not installed (no qemu/bochs/dosbox); nothing was downloaded.
- Tools: `--ring-at` also accepts a linear address (no colon), `tools/dis16.py SNAP SEG START LEN` disassembles 16-bit code straight from a checkpoint.

## Update (2026-11-18, 1438M derail FIXED: MOV SS / POP SS interrupt shadow)

Root cause of the 1438M failure: the real-mode INT hook wrapper at `4689:06F4..071C` switches stacks with `mov ss,[24C0]` / `mov sp,[24C2]` (and `pop ss` / `mov sp,[100]`). x86 holds interrupts off for one instruction after `MOV SS`/`POP SS` (and `LSS`) so SS:SP loads as a pair; the CPU only had that shadow after STI, POPF and IRET. A timer IRQ landing between the two instructions pushed its frame on the old stack with the new SS, the saved SS:SP slot was clobbered, and the wrapper later returned onto a stack inside the code of segment `1B9F` (`sp=8C4`), whose `and [bp+0Ah],300h` flag merge then overwrote code (`1B9F:08CC`), sending execution into the zero sled. Fix: `core/Cpu.lua` sets `irqDelay = 1` after POP SS, MOV SS and LSS; tests `mov_ss_inhibits_interrupts_for_one_instruction`, `pop_ss_...`, `mov_ds_does_not_inhibit_interrupts`. From `tools/out/w98n.snap.1400m` SETUP now runs past 1438M with no fault (1500M reached, VGA 640x480, IRQs flowing). Earlier entries about the 4974 call and the HMA return chain were symptoms of this single bug.

## Update (2026-11-18, 1641M fault fixed: segment limit violations are guest #GP/#SS)

SETUP's DOSX pointer validator (`0367:4B62`, `les bx,[bp+8]` then `mov al,es:[bx]`) probes a possibly null selector and relies on the #GP handler to resume it. `Cpu.linear` raised a host error for a limit violation, so the run died at 1641M (`#GP: es selector 0000`). It now delivers #GP(0) (#SS(0) for SS) through the IDT and unwinds the instruction with the existing abort sentinel; because that unwind needs a pcall, `Cpu.step` and `Machine.run` use it whenever CR0.PE or PG is set (about 25% slower in protected mode). SETUP now passes 1641M and reached 1700M from `w98f.snap.1500m`.

## Update (2026-11-18, Win98 SETUP now copies files; the blocker is run time)

State after the CPU fixes above (IOPL in POPF/IRET, MOV SS/POP SS interrupt shadow, guest #GP for limit and selector violations) and a 1.4x faster `Machine.run` (device pass every 8 steps, one pcall per run loop):

- SETUP boots from the CD, runs its real graphical wizard in 640x480x16, finishes "Collecting information" and is in "Copying Windows 98 files": "File copy progress" 7% at about 8.9B steps (`tools/out/w98j.snap.*`, `w98i.snap.*`; 223 minutes remaining on SETUP's own estimate). No fault since 4300M.
- It is CPU-bound (CAB decompression and INF parsing; hot spots are spread over many loops, no single routine). Progress is roughly 1% per 2B steps, so the copy phase needs on the order of 150-200B steps. At about 0.7M steps/s that is days of wall time, not a CPU bug. Resume with `tools/bin/lune.exe run tools/win98_run.lua --load tools/out/<latest>.snap.NNNNm --budget 400000 --save tools/out/w98k.snap --save-every 500` and watch for `FAULT`.
- To finish in reasonable time the interpreter needs a large speed-up (decoded-instruction/basic-block cache, cheaper segment and memory paths). `win98_run --bench N` measures the raw core (about 0.86M steps/s) and `--hist N` prints the hottest `cs:ip`.
- Open cosmetic defect: every `W`/`w` glyph in SETUP's text is blank while the advance width is kept ("indo s 98"). Not yet traced; the font bitmap for those two characters may be zero in memory or the planar write path may drop them.

## Update (2026-11-18, W/w/M glyph defect: where it is and where it is not)

Symptom: in SETUP's GDI text every `W`, `w` and `M` (the widest glyphs) comes out blank or as a white diagonal blob; the advance width is kept ("indo s 98"). What was ruled out and what is known:

- Not the CPU shift/rotate group: a brute-force check of SHL/SHR/SAR/ROL/ROR by CL (8/16-bit) and SHLD/SHRD (16/32-bit) against reference arithmetic found no mismatch. ROL/ROR/RCL/RCR/shift flag handling was also read.
- Not the VGA planar write path for the fills: dither and rectangle fills (`043F:C7C`, `043F:11AC`, `043F:E7C`) draw correctly.
- The text pixels are drawn by the VGA driver's monochrome-to-planar blitter at `043F:B99..C34` (`ror`/`and`/`or`/`stosw` loop at `043F:BD3`, plane select via `3C5`, colour via `3CE`). Its source rows already contain the blob (for example `00 00 .. F0 FF 0F FF` for a `w`), so the corruption is produced upstream, in the DIB engine that renders the glyph into a memory bitmap (selector `14FF`, base `0x580280`). The bytes of that bitmap are written by DIB-engine code at `0AE7:8219..83B6`, a byte-pipeline routine that looks like generated ("compiled blt") code.
- Next step: capture one full `w` glyph through `0AE7:8219..83B6` (`--hook 0AE7:8378 --hook-n ...` prints registers and source bytes; `--watch ADDR --watch-step 1` names writers) and compare with a hand-computed expected row; suspect an instruction used by that generated code (string ops with segment overrides, `66`-prefixed ops in 16-bit code, flags after `adc/sbb`).

Tools added: `--vgalog LO HI N [--vgalog-hist 1]` (who writes aperture offsets), `--hook CS:IP [--hook-di LO HI] [--hook-n N] [--hook-bytes B]` (regs plus DS:SI bytes at each hit), `--trace-after N` with `--ring-at` (instruction trace after a hit), `--ops N` (opcode histogram).

Progress check: file copy 22% at 14.7B steps (191 minutes left on SETUP's own estimate).

## Update (2026-11-19, SETUP copy finished; Win98's own boot reached)

- The file copy ran to 100% at about 43.5B steps (about 9.5 hours of wall time at 0.5-0.7M steps/s), Setup rebooted (SeaBIOS ran again at 43.9B), DOS booted and `WIN.COM` started the real Windows 98 kernel. Checkpoints: `tools/out/w98k.snap.NNNNNm` (44000m is just before the kernel start).
- Fixed on the way: `MOV CRn, r32` / `MOV r32, CRn` always use the full 32-bit register (WIN.COM writes CR0 = 805B0001h from real mode without a 0x66 prefix; the emulator read AX only, never enabled paging and executed the DOS device header table as code). PIC OCW3 now follows the datasheet: RR selects the register and RIS picks ISR vs IRR (0Ah previously selected ISR), and the poll command (P bit) is implemented.
- Current frontier: at about 44.078B steps the kernel prints "Invalid VxD dynamic link call to device number 3, service B. Your Windows configuration is invalid. Run the Windows Setup program again to correct this problem." (device 3 = VPICD, service 0Bh = Force_Default_Behavior) and the machine resets. The text goes out through the VGA BIOS teletype (`C000:1AE6`); no `int 20h` dynamic link is executed in the window (`--vxdlog any` logs none), so the message comes from the VMM's own import resolution or fault path, not from a plain VxD call. Next steps: find the VMM code that prints it (watch the text cells with `--watch 0xB8000 --watch-step 1`, then walk back with `--ring-at`/`--ring-fault`), check the VxD load order and whether VPICD (a static VxD in VMM32.VXD) initialises (PIC probes, `Sys_Critical_Init`), and compare with SYSTEM.INI/registry data on the C: image.
- New tools: `--ring-fault N` (last N instructions printed on a fault), `--ring-gdt 1`, `--vxdlog DEV|any`, `--hook-stack 1`, `--end-text 1` (text screen at the end of a run), `tools/dis32.py` (32-bit disassembly from a checkpoint). The long run and its monitors were stopped at 51B steps (it was looping in BIOS after the reset).

## Update (2026-11-19, Win98 VMM starts and keeps running)

The "Invalid VxD dynamic link" message was a symptom. Real causes, all fixed (gate green):

- 32-bit `PUSH/POP ES/DS/CS/SS` (operand size) pushed words, misaligning the VMM's interrupt stubs.
- Paged 16/32-bit reads/writes that straddle a 4 KiB boundary used physically contiguous bytes (the `int 20h` link word crosses pages).
- Far CALL/JMP through a bad selector is now a guest #GP, not a host error.
- 16-bit `POPF`/`IRET` keep the upper EFLAGS half (VM!); `POPFD` keeps VM/RF/VIF/VIP; `IRETD` loads all of ESP (V86 code addresses through ESP).
- V86 at IOPL<3 traps CLI/STI/PUSHF/POPF/INT n/IRET with #GP(0); software INT through a gate with DPL<CPL is a guest #GP(vector*8+2) (the VMM reflects V86 ints this way at IOPL 3).
- `ARPL` (0x63) is implemented; in real/V86 it is #UD. The VMM uses a `63` byte in ROM as the return marker of Simulate_Int (it was being executed as the 8086 `JNB` alias).

Frontier: the VMM now boots into Windows (Sys_VM running); long run from `tools/out/w98pm.snap`
(44.0779B steps, just before PM entry) with `--save-every 250`. Tools added: `--fault-log N [--fault-vec V]`,
`--v86ret N`, `--dr-log N`, `--pe-stop N`, `--triple-stop 1`, `--pte LINEAR`, `--ring-nth N`, `--ring-save PATH`,
`--ring-mem esp|ebp --ring-lin 1`, `--dump-lin 1`; `vxdlog` and `dis32.py` (set `LIN=1`) now read through paging.

## Update (2026-11-23, Win98 VMM idles; nothing signals it)

- After the V86/ARPL/IOPL fixes the VMM boots, runs DOS calls in the system VM (INT 21h via the HMA chain, VDS INT 4Bh, VMM reflecting INT 2Fh) and then idles from about 44.12B steps. A 70B-step run (to 114B) showed no change: same text screen, same scheduler PCs.
- Idle state (checkpoints `tools/out/w98a.snap` 44.106B, `w98c.snap` 44.128B): the VMM scheduler (`C0003621..C00036F7`, `C000A700..C000A884`) finds no runnable work and executes its HLT idle loop; the VM is resumed at the ARPL return marker (`FCB2:2FF7`) with stale client regs (AX=3DA0, an open of `C:\WINDOWS\KRNL386.EXE` that is never issued: `Simulate_Int` at `C022029D` is not called). A semaphore/event wait (`C000A4C0`, `C0032xxx`) is never signalled. Only IRQ0 fires; RTC regB=02 (no periodic IRQ); IRQ14 is pending in the slave IRR but masked.
- Ruled out by experiment: InDOS flag (`00C9:0321`) forced to 0; IRQ14 unmasked. Neither changes the idle.
- Next: identify the semaphore at `[esi+0x70]`-indexed table `C00351DA` and its Signal_Semaphore call sites; check why the VM_Event that should start the nested `Simulate_Int(21h, AX=3DA0)` is never queued (look at the previous call, AX=DC00, and `C0003995`/`C000A0EC` event queue code).
- New tools: `--poke LINEAR=BYTE`, `--unmask IRQ`, `--rtc 1`, `--irq-hist 1`, `--pic 1`, `--io-hist 1`; `tools/live_viewer.py` (serves `tools/out` on 127.0.0.1:8791 with `viewer.html`) and `tools/keep_running.sh` (self-resuming run, log only).

## Decisions

- **Target:** Windows 98 SE only (not 95, not 98 Gold).
- **Host:** Roblox/Luau client; core stays environment-pure.
- **Codebase:** forked from the original Windows 3.0 emulator as a reference, but the machine layer is
  rebuilt. Windows 3.x-specific DOS/VFS/NE hacks are not part of the target.
- **Firmware:** real SeaBIOS (prebuilt ROM, staged locally; not committed).
- **Install:** boot the 98 SE ISO, partition/format a virtual HDD, install, then boot from the HDD.
- **Network:** NE2000 + a host-side virtual ISP from the start.

## Milestones

- **M0 - machine skeleton: done.** 32-bit memory/A20/PAM, SeaBIOS POST, VGA
  text through EditableImage, Lune harness + Roblox shell. `docs/M0-REPORT.md`.
- **M1 - boot a real OS: done.** SeaBIOS boots FreeDOS (floppy-emulation and
  LiveCD ISOLINUX) to a shell; ATA/ATAPI PIO + BMIDE, KBC/PS/2, x87 486
  subset, NE2000 + virtual ISP, VBE SVGA. `docs/M1-REPORT.md`.
- **M2 - Windows 98 SE install: in progress.** Blocked on the OTI-91x ATAPI
  CD driver rejecting the CD after a completed INQUIRY (see Current frontier).
  Storage scale (512 MiB IDE), PIIX3, FDC, VBE, PAM, SMBIOS/APM are done;
  `docs/M2-REPORT.md`.
- **M3 - usable 98: blocked on M2.** SVGA/SB16/mouse polish, V86 DOS boxes,
  persistent images and snapshots come after a real install.
- **M4 - network: hardware done, guest blocked on M2.** NE2000 + ISP deliver
  DHCP/DNS/ICMP/TCP; guest-side usage needs a booted Windows.
- **M5 - platform: not started.** Machine library, cloud C:, releases.

## Current frontier

1. **Win98 Setup CAB/file write: fixed.** The blocker was the CPU's CMPS/SCAS
   flag-width bug (see the triage section above). Next: let the post-fix runs
   set the new frontier — the copy should continue toward "Setup is
   initializing" and the reboot into the GUI phase.
2. **Cold boot fixed (`c5be06b`).** `Ide.softReset`/SRST clears the stale
   OAKCDROM probe ERR and reloads both signatures; `Machine` resets the IDE
   channels on an INT 19 boot attempt or a return to `F000:FFF0`. A fresh
   blank HDD now reports `BDA 0x475=1` and reaches Setup Welcome/disk
   configuration. No further action unless a later reboot path bypasses both.
3. **ACPI HAL decision.** Win98 falls back to Standard PC (SMBIOS 2.4 + APM
   1.2 present). Only add ACPI if SETUP later refuses without it.

A paging TLB landed (commit `3957100`): epoch-flushed 1M-entry table with
per-entry U/S + R/W recheck, CR3/INVLPG invalidation, and page-table write
watching. The FreeDOS 24M-step benchmark is unchanged (paging stays off in
that workload; the win shows once VMM runs - see `docs/WIN98.md`).

## State (commits in order)

- **M0** (`7986985`): V86 interrupt delivery, 32-bit frame pops, #PF restart,
  PIC ISR priority/slave EOI. CPU/386/XMS suites in the gate.
- **M1** (`4fbd3bc`): `Ide.lua` ATA/ATAPI PIO, `Kbc.lua` 8042/PS2, PAM shadow
  locking; SeaBIOS detects HDD+CD and boots the CD entry.
- **M1** (`acae154`): ATAPI READ(10/12/16), GET CONFIGURATION, MODE SENSE,
  READ TOC/HEADER, VERIFY/SEEK, sense/status; FD13LIVE El Torito reads
  byte-exact.
- **M1** (`ea7f43d`): `Ne2000.lua` DP8390 + `Isp.lua` ARP/IP/ICMP/DHCP/DNS;
  `VgaSink.lua` presenter + Roblox `VgaView.lua`; client `InputMap`/`Shell`.
- **M1** (`8f202f5`): 32-bit SIB index fix and null LLDT fix; SeaBIOS enters
  `boot_cdrom`, FreeDOS reaches FreeCom.
- **x87** (`8f202f5`, `65d4faf`): FLDENV/FSTENV/FNSAVE/FRSTOR, m80/BCD,
  TS/EM lazy switching, V86 I/O bitmap traps, deferred `#MF`.
- **M2 storage** (`6b091a8`, `aceeaac`, `973c6f0`): dirty-sector write-back,
  MBR/no-emulation boot, PIIX3 dual IDE + BMIDE, 82077 FDC with DMA2/IRQ6,
  512 MiB IDE scale validation.
- **M2 platform** (`a846fd6`, `2c40d4e`): VBE/DISPI 8/16/32bpp + 4 MiB LFB,
  PIRQ routing, ELCR, SMBIOS 2.4, APM 1.2 (no ACPI).
- **M2 CPU/VGA** (`973c7ef`, `ce4c7d4`): 16-bit write high-half preservation,
  `MOV r32,Sreg` zero-extension (unblocked ISOLINUX/COM32); VGA mode 12h
  write/read modes, latches, set/reset/ALU, CRTC, palette banking.
- **M2 speed** (`49d13e9`): unpaged fast paths; FreeDOS 24M boot 90 s -> 33 s;
  mixed ~1.6M steps/s.
- **Paging TLB** (`3957100`): software TLB in `Cpu.translatePage` - 2^20
  entries, 7-bit epoch flush, U/S + R/W re-checked on every hit against the
  access and CR0.WP, 4 MiB/PSE entries with the reserved-bit condition,
  A/D bookkeeping on the walk (write-hits without a cached dirty bit fall
  back to the walk), CR3 reload + PG transitions flush, INVLPG single-entry,
  stores into tracked PD/PT frames invalidate what maps through them.
  `#PF` error codes are byte-identical to the uncached walker (test suite
  covers hits, invalidation, WP and A/D).
- **IDE ATAPI** (`8b98007`): DEVICE RESET (0x08) reloads the per-drive task
  file signature; post-reset signature reads (ATAPI 0x14/0xEB in the cylinder
  registers, cleared by task-file writes and commands); packet-phase interrupt
  reason (CoD/I/O) in the sector-count register and burst byte count in the
  cylinder registers. This is what gets the OTI-91x probe as far as INQUIRY.
- **Win98 Setup**: `ed95334` preserves the ATAPI signature after an aborted
  IDENTIFY DEVICE, so the OTI-91X driver reports `Number of drives : 1`;
  `e3bc272` models the PPI refresh bit so the AIC ASPI delay loop completes;
  `41c1608` models the MC146818 periodic IRQ8/status C so the stock image's
  INT 15h/AH=86h waits expire. Both stock and IDE-only images reach Setup's
  Formatting drive C; the current blocker is the guest temp-directory/CAB
  copy.
- **VGA cursor** (`7c1dff9`): CRTC cursor location/shape, blink phase and
  attribute blink rendered in RGBA snapshots; the Roblox presenter advances
  the phase (`238794f`).
- **RTC** (`41c1608`, `cd1b14a`): periodic/status C IRQ8 for INT 15h/AH=86h,
  then full wall-clock/date/alarm registers with BCD/binary and 12/24-hour
  modes, settable time and leap-year rollover.
- **IDE warm boot** (`c5be06b`): SRST/softReset clears stale ATAPI-probe
  errors and Machine resets the IDE channels on INT 19/reset-vector entry;
  a blank HDD now reports one disk to SeaBIOS after the partition restart.
- **Tools** (`beac165`, `3b5dae9`): local IDE-only Win98 boot-image builder and
  a Roblox model build that tolerates a missing fixtures tree.

**Tests:** `tools/bin/lune.exe run tools/check.lua` passes with 1877 assertions.

## Definition of done

Every change - core, tests, tools, docs - lands only with
`tools/bin/lune.exe run tools/check.lua` printing `CHECK PASSED`. The gate
runs stylua/lint/typecheck plus the full Luau suite; fix style with
`tools/bin/stylua.exe <file>`. Media, ROMs and disk images stay out of git
(`media/`, `roms/` are gitignored); never push; commit locally on the current
branch with natural lowercase messages.

## Hard rules

- `core/` is environment-pure and `--!strict`.
- No cycle accuracy requirement; compatibility and correctness win.
- Do not commit Microsoft media, SeaBIOS binaries or disk images.
- Every milestone must leave `lune run tools/check.lua` green.

## Update (2026-11-23, idle is after a finished disk read)
- From `w98a.snap` (44.106B) the guest writes FAT sector 7209 and directory sector 576 a few times (cmd 30), then reads 16 sectors at LBA 296976 (cmd 20, PIO), then issues no more IDE commands. The idle (`w98c.snap`) shows IDE status 50, no transfer pending, no bus-master activity; only IRQ14 stays latched in the slave PIC IRR (masked).
- So the stall is not a failed or repeating disk read: the read completes and nothing consumes the result. The V86 loop seen with `--fault-log` (INT 2Fh 4300 / VDS 8103/8104) is one DOS-side cycle around that I/O.
- New tools: `--ide-log N` (first N IDE command writes), `--ide-state 1` (IDE task-file and bus-master state at the end). Note `--budget` counts steps in thousands of the printed step number (1000 is a few steps; runs of several million take minutes).

## Update (2026-11-23, IRQ14 fix, speed-ups, compatibility-mode deadlock)
- Fixed: SeaBIOS writes disks with nIEN set and polls Status; the IDE kept INTRQ pending and fired it when Windows cleared nIEN, so VPICD saw an unowned IRQ14 and masked it for good. A Status read with nIEN set now drops the held interrupt (`core/Ide.lua`, test `polled_status_read_clears_masked_interrupt`). The bus-master interrupt bit is also set for PIO interrupts.
- Speed (Win98 paged code, 15M steps from `w98g.snap.44500m`): 26s -> 15s. One-page code-fetch cache keyed on the TLB entry, inline user check, prefix lookup table. Halted CPU skips to the next PIT edge. A software TLB already existed; a data-read page cache gave nothing and was dropped. A decoded-instruction cache would need the handlers to stop fetching their own operands (a rewrite).
- Tools: `--steps N` (millions, relative to `--load`; `--budget` is absolute), `--exec-count 1`, `--bt N` (ring-0 return addresses on the stack), `--pic-log N`, `--ide-log N` now prints device control and caller.
- Still idle after the fix. The VMM is not in HLT: it spins in the scheduler block loop (C00036xx) under Wait_Semaphore called from IOS (C00322BA, IOS DDB at C0034F88). Chain: VPICD (C0047AB4) -> VTD timer (C0049948) -> timeout callback C0262BA3 -> C025D94E (per-drive flag table C032903C, IFSMGR data) -> C02743CD -> IOS request + wait. ESDI_506 is not in memory, so IOS runs drives in MS-DOS compatibility mode (real-mode mapper through V86 INT 13h). Next: find why the protected-mode IDE driver is not loaded (PCI/IDE enumeration, registry hdc class) or why the real-mode mapper request never completes from a timer callback.

## Update (2026-11-24, the stall is an IOS wait inside the system critical section)
- PIIX3 IDETIM (PCI 00:01.1 offset 0x40) now keeps both words and defaults to 0x80008000 (decode enabled, as SeaBIOS programs). It did not change this boot: Win98 never touches PCI here (no PCI/ISAPNP/BIOS enumerator is loaded on the first boot after file copy), so IOS runs the drives in MS-DOS compatibility mode by design.
- Slowing the timer (`--timer-div 8` and `20`) gives the same stall: not a timing artefact.
- The stuck thread (`C29202B0`) owns the system critical section (`C0013EA4`, count 1) and blocks in Wait_Semaphore (flags 5) from IOS at `C00322B4`. IOS took that path because the calldown at `C0032205` left `[iop+0x6C] & 0x8000140` set (request pending). The semaphore is `C00351DA[[iop+0x70]]`. Its signal never comes. The scheduler's only queued event (`C1414394`, callback `C002A9AC`, flags `0B` = wait-for-STI, wait-not-crit, always-sched) is held back because the critical section is owned. The client frame shows the VM in a VMM callback at `FCB2:2FF7` doing INT 21h AX=3DA0 (open `KRNL386.EXE`).
- Next: identify which IOS layer returned "pending" (follow `[esi+0x10]` -> `[eax]` at `C0032205` in a probe just before the wait) and what should complete it (IRQ, V86 INT 13h, or that event).
- New tools: `--pci-log N`, `--timer-div N`.

## Update (2026-11-24, real cause of the idle: BTS bit offsets; next stop VKD init)
- Root cause of the 44.12B idle: `BT/BTS/BTR/BTC [mem], reg` wrapped the bit offset to the operand width instead of addressing past it. The VMM sets I/O trap bits with `BTS [IOPM], port`, so every trap bit landed in the first bitmap dword (`C000D80C: FF FF FF F8`, rest zero). Ports 20h/21h/60h/64h/3C0h... were never trapped; the VM's timer handler sent its EOI straight to the PIC, VPICD never saw the virtual EOI, the VM stayed flagged "in hardware interrupt" (`[VM+1Eh] bit 5`, set at `C0047534`, cleared at `C00482F8`), and RMM.PDR's restricted event (flags 131h, needs not-in-hw-int) only ever timed out and re-queued, so IOS waited forever. Fixed in `bitTest` (test `bts_register_offset_addresses_past_the_dword`).
- With ports trapped, I/O-permission #GP and LLDT #GP now push their error code (they pushed none, which misaligned the VMM's V86 fault frame -> protection error). Tests `v86_trapped_out_pushes_a_gp_error_code`, updated `v86_io_bitmap_trap`.
- Now: from `w98pm.snap` Windows reaches "While initializing device VKD: Windows protection error" at about 44.1059B. The last guest fault before it is a V86 #PF (err 6, CR2=A0000) at `C000:0833` (VGA BIOS `rep movsb` font load into A000:0000, ECX=10h), which VDD should handle by mapping video memory; the VMM then exits to real mode. Checkpoint `w98j.snap.44100m` is 6M steps before it.
- `--fault-log` now prints CR2 (last #PF address), DS:SI and ES:DI.
- IOS map from this hunt: IOS DDB `C0034F88`; request entry `C0032205` (`call [eax]`); per-device queue `C00316CC`/`C003172F` (busy slot `[dcb+107h]`); calldown `C003175F`; completion `C00316F2`; RMM.PDR (real-mode mapper) loaded at `C142B000` (request `C142B2C0`, restricted event `VMM 15Ah`, callback `C142B374`).

## Update (2026-11-24, VKD "protection error" was CR2)
- Root cause: `Cpu.pageFault` never loaded CR2, so `MOV r32,CR2` always read 0. VKD's init does INT 16h AH=0 to flush the BIOS key buffer; DOS's INT 16h hook removes the boot logo (INT 10h mode 3), the VGA BIOS font load faults on A0000 in V86, and the VMM's V86 #PF handler (`C0009748`, `mov esi,cr2`) looked up page 0, found no hook and declared a protection error. Fixed in `783c928` with a CR2 assert in `page_fault_restarts_faulting_instruction`.
- After the fix, device init continues through VCOMM, VCOND, VTDAPI, VDMAD, V86MMGR, SPOOLER, UDF, VFAT, VDEF.
- New tools: `--ring-jumps 1` (ring records only non-sequential steps, i.e. control flow), `--port-log 60,64 [--port-log-n N]`, `--dos-write 1` (prints BOOTLOG.TXT lines as the VMM writes them).
- Long run: `tools/out/w98k.log`, checkpoints `tools/out/w98k.snap.<N>m` every 250M steps.
- Next two CPU bugs after CR2, both hit right after device init:
  - Expand-down data segments were treated as expand-up (`ba278d7`). KRNL386's flat selector 16F is base 0, limit EE60, access F6, B=1, so `cmp [BFF71000],'KEXP'` faulted (fatal exception 0D at 0147:7F21).
  - `POP m` with an ESP base used the pre-pop ESP (`bdd3f42`). The 16->32 thunk at 0147:65xx does `pop dword [esp+8]` then `o32 retf`, so it overwrote the CS slot (fatal exception 0D at 0147:656A, error 53CC).
- With those fixed, Win98 reaches the GUI: 640x480, hourglass on blue, by 44.18B (`tools/out/w98_546.ppm`). Checkpoint `tools/out/w98k.snap.44200m`.
- Note: the runner presses Enter and takes a PPM shot every 80M steps after 580M (`tools/win98_run.lua` ~line 1271), and forces `pit.channel0Divisor = 1` after 500M.
- Fifth fix: interrupt/trap gates now clear NT and RF (`326a408`). A ring-3 NT leaked into the VMM, its IRET became a task return (#TS at C00015E1), recursed ~32 times, overflowed the ring-0 stack and reset the PC.
- Win98 SE first-boot Setup Wizard runs in the GUI: User Information (typed "RVPC" with the new `--keys`), License Agreement accepted (Alt+A, Enter), now on the **Windows Product Key** page. Checkpoint `tools/out/w98p.snap.44500m`, shot `tools/out/w98_552.ppm`.
- To continue: `tools/bin/lune.exe run tools/win98_run.lua --load tools/out/w98p.snap.44500m --steps 200 --no-auto-enter 1 --keys "<25 key chars, no dashes>{ENTER}" --keys-at 44502 --save tools/out/w98q.snap --save-every 20` (the boxes auto-advance).
- W/w/M glyph defect: gone. Wizard text in `tools/out/w98_548.ppm` renders "Windows", "Wizard", "below", "want", "work" correctly, so the DIB engine's compiled blt was hit by one of today's CPU bugs (most likely the `POP [ESP+n]` or expand-down fix).

## Update (2026-11-26, shutdown stall explained; first-boot derail was a V86 segment bug)
- **Shutdown stall: already fixed by `34a21d2`.** Replaying `w98g2.snap.63600m` (Setup's "Restart Now") on the current build resets through KBC `0xFE` at ~63.69B and returns to SeaBIOS; the VMM exit service is never entered. The old stall (`w98g2.snap.63800m`) was REBOOT's fallback once the KBC reset did nothing: REBOOT takes Begin_Critical_Section and calls Fatal_Error_Handler (`C00019ED`, message "Press CTRL+ALT+DEL again to restart your computer"). VMM hands the exit to the initial thread (`[C0013E7C]`, it patches that thread's saved return address) and forces the system critical section `C0013EA4` to it, but the sys-VM mutex `C0013EC4` that Begin_Critical_Section also takes stays owned by the REBOOT caller. The exit path's `_LinPageLock` (`C022D070` -> `C0005A80` -> `C0004EDF`) then waits on `C0013EC4` forever, while a Win32 thread waits on the Win16Mutex in VWIN32 (`C0284F71`). Covered by `pulse_reset_restarts_the_cpu`.
- **First-boot DOS derail (`FF39:43AC` IRET to `96C4:010D`): root cause was the CPU.** An interrupt or exception from V86 to ring 0 must load null into ES/DS/FS/GS after saving them in the frame; RVPC kept the V86 values. Win98's VMM IRQ path (`C0001590`..`C00015DD`) pushes and pops ES; an IRQ0 that landed at `C0001095`, before the VMM reloaded its selectors, pushed ES=7700 and the `POP ES` at `C00015DB` raised #GP(7700) in ring 0 -> "Windows protection error" (`C000B4FF` -> Fatal_Error_Handler). During that exit VKD flushes the keyboard with a nested `Exec_Int 21h AX=0C06` while the VMM's earlier nested `INT 21h AH=06` (return breakpoint `FCB2:2FF7`) was still inside DOS on its I/O stack (`00C9:0A6C`); AH=0Ch resets SP to `0AA0`, overwrites the nested caller's frame, and the final DOS exit IRETs into data. Whether the IRQ hits that window depends on when keys and timer ticks land, which is why it only reproduced from some checkpoints. Fixed in `cf9a176`, test `v86_interrupt_nulls_the_data_segments`; from `dr_144.snap` (g2.64000m + reset, auto-Enter on) the boot now runs past 64.16B with no protection error.
- DOS 7 note from the trace: its INT 21h entry (`FF39:420C`) saves the caller SS:SP at `[0x584]` and only one previous value at `[0x5F0]`, so a third nesting level, or any nested AH<=0Ch call made from the I/O stack, corrupts the return path.
- First boot after Setup then runs the RunOnce steps: an LZ decompression loop at `1B2F:0B00` (slow but progressing), "Copying Files...", then the Add New Hardware wizard (a misdetected "Tseng Labs ET4000", cancelled with Esc to keep the standard VGA driver) and "Communications Port". The runner's periodic auto-Enter lands on the focused Cancel of "Copying Files...", so long GUI runs should use `--no-auto-enter 1` and explicit `--keys`.
- Tools: `--dump-file PATH` (raw bytes for `--dump`), `--lwatch-max N`, `--pc-log-ss HEX`, `--pc-log-stack N`, `--shot-prefix NAME` (parallel runs no longer overwrite each other's `w98_<n>.ppm`).

## Update (2026-11-26, XLAT and the missing taskbar)
- **IE4UINIT invalid page fault (first boot, ~67.14B): XLAT ignored the address size.** KERNEL32's GetTempFileName formats a time value as hex with `MOV EBX,BFFC9F5Ch` / `XLATB`; RVPC masked EBX+AL to 16 bits and read page 9000h. Fixed in `1284607`, test `xlat_uses_ebx_with_32_bit_addressing`. From `tools/out/ie_crash.snap` the first boot then runs Active Setup's "Updating System Settings...".
- **Explorer then dies at `0167:00401F31`** (`mov ecx,[eax]`, EAX=0): `0x404F02` creates CLSID `{ECD4FC4D-521C-11D0-B792-00A0C90312E1}` (browseui's rebar band site) through an SHDOCVW import, gets NULL, and the global `[0x415024]` is QueryInterface'd anyway. browseui is not registered: this is the "browseui DllRegisterServer" error from Setup's final stage (problem 3), which ran on builds with the XLAT bug (DllRegisterServer goes through advpack's RegInstall, which writes its INF to a GetTempFileName file).
- No shell means no Run box (Ctrl+Esc does not start TASKMAN, and the Close Program dialog ignored keys). Repair path used: hard reset, boot the Win98 CD to its DOS prompt, type a `.reg` with `regsvr32 /s` entries for browseui, shdocvw, actxprxy, urlmon and mshtml under `HKLM\...\RunServicesOnce` and `RunOnce`, import it with real-mode `C:\WINDOWS\REGEDIT /L:... /R:...`, then boot Windows. A clean fix is to re-run Setup's final stage on the fixed build.
- Win98's IO.SYS did not show the Startup Menu for F8 or a held Ctrl during the CD-to-HDD boot (not investigated further).
- Tools: key scripts take `{CTRL+X}`, stacked modifiers (`{CTRL+ALT+DEL}`), `{HOLD+X}`/`{UP+X}` and `{DEL}`. Keys are injected at most once per 1M-step loop iteration, whatever `--keys-gap` says.

## Update (2026-11-27, Windows 98 desktop)
- **Desktop reached** at ~80.42B on the run `gx2`/`gx3` (`tools/out/gx3.snap.*`): Explorer, taskbar, Start button, tray clock, then the "Welcome to Windows 98" screen (`docs/images/desktop.png`).
- Two more CPU bugs on the way, both with tests:
  - `aaa8a0f`: a port the I/O bitmap denies raised #GP but the instruction ran on in the handler (REP INS kept looping, a trapped IN zeroed the handler's AL). With `cf9a176`'s null segments this became a ring-0 #GP and a triple fault in SeaBIOS's ATA PIO read right after the vnetbios prompt.
  - `e879997`: selectors 1-3 are null too. `POP DS` of `0003` in GDI.EXE raised #GP(0) and Rundll32 (Display Properties from the display-adapter prompt) died.
- Why Explorer kept crashing (`0x80040154` for `CLSID_RebarBandSite` `{ECD4FC4D-...}`, then `mov ecx,[eax]` at `0167:00401F31`): browseui's shell classes are written by its `DllInstall("I,ForceAssoc")` (Setup's `RunOnceEx\101` entry 006), not by `DllRegisterServer`. That entry ran during Setup on a build with the XLAT bug, failed, and was dropped from the queue; RunOnceEx itself is launched by Explorer, so a crashing Explorer never retried it. The repair that worked: from the Win98 CD's DOS prompt, import a `.reg` with `HKLM\...\RunServicesOnce` entries `regsvr32 /s /n /i:I,ForceAssoc browseui.dll` and the same for shdocvw.dll (real-mode `C:\WINDOWS\REGEDIT /L:... /R:...`), then boot. RunServicesOnce runs before Explorer. The clean path is to re-run Setup on the fixed build.
- Keys for this path: CD menu `1`, Enter for the "Cannot find a device file ... vnetbios.vxd" prompt, Enter for "Windows did not detect a mouse", Esc for "display adapter is not configured properly" (the leftover ET4000 device), Esc for Display Properties. The logon box remembers the blank password after the first boot.
- Open: Windows does not detect the PS/2 mouse; vnetbios.vxd is referenced but missing; the ET4000 device record left from before `9dbaf4e` still triggers the display prompt.
- Tools: `--idt HEX`; a scratch FAT reader was used to pull SYSTEM.DAT and logs out of `--export-hdd` images.

## Update (2026-11-27, PS/2 mouse)
- **Windows found no PS/2 mouse because the emulated mouse only ever answered 0xFA.** SeaBIOS's INT 15h C2 services and Windows' detection reset the mouse (`D4 FF`) and wait for BAT `0xAA` and device ID `0x00`. `f44b411` makes the mouse answer reset, identify (`F2`), status (`E9`: flags, resolution, rate), take the `F3`/`E8` parameter bytes, keep reporting off until `F4`, gate the aux clock with `A7`/`A8` (config bit 5), and answer the `A9` aux test on the controller rather than as mouse data.
- `479db16`: only the first byte of a 3-byte packet raised IRQ12 (the keyboard path re-armed per byte, the aux path did not). Handlers that read one byte per IRQ12 would have stalled mid-packet. Every queued byte now raises its own IRQ.
- Result: after a reboot (CD-menu checkpoint `cdc2.snap`, reset), Windows installs the mouse (Add New Hardware Wizard, no "did not detect a mouse" warning), the pointer tracks, and clicks work: Cancel on the display-adapter prompt and in Display Properties, the Welcome close box. The desktop with taskbar came up at ~77.8B (`tools/out/mn.snap.77800m`, `mo.snap.78*`).
- Windows sets the mouse to 40 samples/s and 8 counts/mm and moves the pointer two pixels per count at default speed; the runner's `{MOUSE:dx,dy,buttons}` takes screen pixels and sends half as many counts, one packet of at most 4 per tick once the previous one was read (a burst of queued packets was mostly lost).
- **Start menu still does not open, now shown not to be an input problem:** the mouse hovers Start ("Click here to begin.") and the click presses it, but no menu appears, same as Ctrl+Esc. After Welcome closes, the desktop also switches to a broken Web View (an unexpanded `%THISDIRNAME%` template and an empty pane). Both point at the IE4 shell pieces (browseui's menu band, shdocvw/mshtml Web View) whose registration Setup never finished; only browseui and shdocvw `DllInstall` were re-run by hand. Next step: run the whole RunOnceEx list (`rundll32 iernonce.dll,RunOnceExProcess`) or re-run Setup on the fixed build.
- Tools: `--kbc 1` prints the 8042 state (config, queue, mouse rate/resolution) of a loaded snapshot; `{MOUSE:...}` key-script moves.

## Update (2026-11-29, Start menu, interpreter speed, PCI bus)
- **Start menu fixed by replaying Setup's IE4 RunOnceEx list.** The whole list (~90 `DllRegisterServer`/`DllInstall` steps for browseui, shdocvw, mshtml, webvw, shell32, urlmon...) had failed on the XLAT-bug build and been consumed. It was recovered from `C:\SYSTEM.1ST` (Setup's registry snapshot), written as a .reg, and imported by real-mode `regedit /L:... /R:...` from a one-shot `AUTOEXEC.BAT`; both files were put straight into the exported disk image (FAT writer) and the image re-imported with `--import-hdd`. Windows replayed the list under "Updating System Settings" (~3.5B steps); afterwards the Start menu opens, Quick Launch appears and the desktop Web View renders.
- **Interpreter: 0.50 -> 0.77M instructions/s on busy Win98 code** (`008964f`, `3f452bb`, `033ca6b`), verified by replaying a Start-menu click from `ii.snap.84000m` pixel-for-pixel:
  - `--!native` on Cpu, Memory and Machine (+12%).
  - ~1000 internal `self:method()` calls in Cpu.lua go through module locals instead of a metatable lookup (+5%). Methods probes patch per instance (`executeStep`, `interrupt`, `fault`, `step`, `in8`/`out8`) stay methods.
  - Instruction fetch reads from a per-page code window (IPs on the current code page that map to plain RAM), validated once per instruction against CS selector/base, CR0, TLB epoch and entry, and A20 (fetch 0.157 -> 0.057 us/byte).
  - `linear()` fast path for loaded selectors, in-limit normal segments and expand-down Win9x stacks; paged reads/writes of plain RAM go straight to the buffer (writes only when no tool hooks `mem.write*`).
  - String ops no longer build eight closures per instruction; `Machine.run` executes bursts between device passes (DEVICE_BATCH stays 8, so timing is unchanged).
  - `--bench-parts N` times fetch, paged read, `linear`, `mem.read8` and a bare `executeStep` on a loaded state.
- **Why Windows never saw the PCI VGA (the "display adapter is not configured" prompt):** Setup ran while SeaBIOS's `$PnP` header was still visible, so detection recorded a PnP BIOS (`Root\*PNP0C00`) and left the PCI bus to it. SeaBIOS's PnP BIOS reports no nodes, so no PCI bus was ever enumerated, `pci.vxd` was never copied (it only installs with a detected PCI bus), and the VGA, PIIX IDE and bridges never appeared (`ESDI_506` also fails init and the disk runs in compatibility mode). A hand-made `Root\*PNP0A03` entry is not enumerated, so the fix is to delete the PnP BIOS node, install `pci.vxd` (extracted from the CD: the LZX folder in `BASE6.CAB` rewritten as a single-volume cabinet), and let Add New Hardware detection register the PCI bus with the header hidden. `INT 1Ah AX=B101` answers correctly (mechanism #1, version 2.10).
- The missing `vnetbios.vxd` prompt is gone (its `StaticVxD` key deleted).
- **PCI bus fixed (Windows now sees the graphics card).** With the stale PnP BIOS node deleted, the `$PnP` header hidden and `pci.vxd` in `SYSTEM\VMM32`, Add New Hardware detection registered the PCI bus. On the next boot Windows enumerated the 440FX host bridge, the PIIX3 ISA bridge, the "Intel 82371SB PCI Bus Master IDE Controller" and the "Standard PCI Graphics Adapter (VGA)" (MSDISP.INF). Their files came from the CD's CABs, copied into `C:\WINDOWS\SYSTEM\PRECOPY` (Setup's source path) on the exported image, because Windows could not read the CD before the PIIX IDE driver was installed. Do not leave the runner's auto-Enter on during driver installs: it lands on Cancel in "Copying Files" (the ISA bridge install failed that way once and was retried on the next boot).
- **Cold boot verified:** from `dx.snap.99700m` (a clean shutdown), `--reset-after-load 1` and only `1` at the CD menu, Windows reaches the desktop at ~1.6B steps with no prompts or wizards (`tools/out/cold.snap.*`, screenshot `docs/images/desktop.png`).
- **Display driver:** Display Properties now reads "Default Monitor on Standard PCI Graphics Adapter (VGA)" (was "(Unknown Monitor) on (Unknown Device)"). The stock Win98 driver for this card offers 640x480 at 2 or 16 colours only; more needs a third-party VBE driver and VBE linear-framebuffer support in RVPC.
- **Roblox Studio playtest** (local place built from `Rvpc.rbxmx` plus a test `RvpcBoot` module that embeds SeaBIOS, the VGA BIOS and the FreeDOS boot CD): SeaBIOS -> El Torito -> FreeDOS 1.3 installer, keyboard input reaches the guest. Text mode now draws from the plane-2 font the VGA BIOS loads (`c9a4f01`); before, everything above ASCII 126 drew as `?`. Speed on the same fresh-boot workload: ~1.0M steps/s in Studio (wall clock, with the shell's own machine running too) vs 0.89M under Lune, ending at the same instruction.

## Update (2026-12-01, Windows 98 inside Roblox Studio)
- **Windows 98 cold-boots to its desktop inside Roblox Studio** (`docs/images/roblox-studio-win98.jpg`): ~1.37B steps in ~22 minutes (~1M steps/s) in a local test place, Edit datamodel, run by `tools/studio/win98_loader.luau`. The 536 MB disk never enters the place: `tools/studio/disk_serve.py` serves it on 127.0.0.1 only and the loader fetches 256 KB blocks on demand through the new `Ide.fetchHook` (176 blocks, ~44 MB, to reach the desktop). The place is never published.
- **IDE bug found on the way (`0410218`):** with no slave on the primary channel, a status read after selecting device 1 returned floating `FFh` (BSY set), so SeaBIOS timed out and printed "could not read the boot disk". Every earlier Windows boot had the CD as that slave. Per ATA, device 0 answers a missing device 1's status with `00h`.
- **VgaView bug:** the packed dirty-region buffer only ever grew, so a smaller rectangle after a larger one went to `WritePixelsBuffer` with the wrong length and the view stopped drawing ("expects buffer length to equal size.X * size.Y * 4"). It is now sized exactly per region. Text mode always repaints the full frame, which is why the FreeDOS test never hit it.
- First boot in Studio showed a one-off "New clock settings" (Daylight Saving) notice: the emulated RTC follows the host date, which moved since the last Lune boot.


## Update (2026-12-02, Studio Play mode)
- **The client shell boots Windows 98 in a Studio Play session** (`docs/images/roblox-studio-play.jpg`). HttpService only works on the server, so `tools/studio/Win98DiskBridge.server.luau` exposes a RemoteFunction `RvpcDisk` that proxies 256 KB block requests to `disk_serve.py` on 127.0.0.1; `tools/studio/Win98Boot.luau` is the client's `RvpcBoot` (lazy disk, `Ide.fetchHook`). A block fetch yields mid-instruction, so `run()` is wrapped with a busy guard and the shell's per-frame call returns 0 until the fetch resumes.
- `tools/studio/mkplace.py win98|freedos` builds the local test places from `Rvpc.rbxmx`; the win98 place carries an `RvpcShellConfig` (30 ms budget per frame), which `Emulator.client.lua` now reads when present.
- Measured ~1.3–1.4M steps/s in Play (vs ~1.0M in the Edit-mode loader), reaching the boot logo. Desktop, F8 mouse capture and keyboard in Play are the next check.
- **Play mode reaches the desktop and takes keyboard input** (~1.3G steps, ~17 min). F8 capture works; synthetic mouse input can't produce relative motion, so pointer movement still needs a real mouse. Tab and Escape never reached the guest because Roblox flags them as processed and `Input` dropped every processed key press; it now drops one only while a text box has focus. The test place sets `Players.CharacterAutoLoads = false` (no floor, the avatar fell forever).
- **Mouse clicks never reached the guest while captured (`31a037a`).** With F8 capture the cursor is locked over the shell's full-screen GUI, so Roblox marks every press as processed and `Input` dropped them; button presses are now dropped as processed only while the mouse is not captured. Pointer motion already worked. Fix is pushed; confirmation in a real Play session with a physical mouse is pending.

## Update (2026-12-20, speed and the last audit items)
- **Decoded-instruction cache (`core/Fast.lua`).** Each instruction is decoded once into a closure with its registers, displacement and immediate bound, kept per physical code page; registers live in one buffer shared with the interpreter, flags are lazy, data accesses go through a per-privilege read/write TLB, and forward REP MOVS/STOS inside a page is one `buffer.copy`/fill. Anything without an exact cache path runs in `Cpu.executeStep`, so the two always agree.
- **Correctness net for the cache:** `tests/FastTests.lua` runs small programs through both paths at every chunk size; `tools/lockstep.lua` runs a checkpoint on two machines (cache vs interpreter) and compares registers every chunk and RAM periodically. Identical over 12M steps on four Windows checkpoints and over 320M+ steps from power-on (BIOS, DOS, protected mode, V86).
- **What still went to the interpreter, and why:** after STI/POPF/IRET/MOV SS the interrupt-shadow instruction also ran slow, which is why plain `E8`/`8B`/`74` showed up as real-mode slow steps; SeaBIOS's size-prefixed branches (`66 E8`), far transfers, INT/IRET, port I/O, segment loads, bit ops and 8/16-bit multiply/divide had no path. All now run from the cache; under 1% of a Windows boot is left to the interpreter.
- **Code and page-table stores** drop only what they change: a store into a cached code page clears the decoded entries it overlaps (through a separate code-page TLB), and a store into a page table that leaves the entry's value or a not-present entry unchanged no longer flushes the TLB.
- **Result:** Windows 98 power-on to desktop takes ~15 minutes headless (~3.1M steps/s over the whole boot, 5M+/s on busy kernel code) instead of ~1 hour, and ~13 minutes in a Studio Play session (1.6–2.3M steps/s inside a 30 ms frame budget). Device passes run every 32 instructions instead of 8.
- **Audit leftovers fixed:** UART IRQ4 (edge, gated by OUT2), ATA error register and signatures after reset, ATAPI byte-count blocks, DMA commands waiting for the bus master's START bit, NE2000 receive ring and remote-DMA wrap, ISP segmenting by MSS/window, FDC VERIFY/ND/terminal count, RTC periodic flag, PIT one-shot, XMS error codes, SB16 commands; `Machine.reset` also resets COM1 and LPT1. A new system test checks that guest stores and `REP STOSD` reach the VBE linear framebuffer.
- **Studio Play check:** the client reaches the desktop (Explorer, taskbar, Welcome screen; `docs/images/roblox-studio-play-desktop.jpg`), keyboard input works (Enter dismissed the clock notice), and click-to-capture / F8 release work. Studio's synthetic mouse tool cannot produce relative motion while the cursor is locked, so the shell's `RvpcCmd` gained a `move DX DY [BUTTONS]` verb that feeds the same input bridge a real mouse does. Through it the guest pointer moved onto the clock notice's OK, Date/Time's Cancel and the Start button, and each click landed: the Start menu opened (`docs/images/roblox-studio-play-desktop.jpg`).

## Update (2026-12-21, Windows 98 sound)
- **SB16 16-bit DMA (`53964cd`):** DSP 4 Bxh commands play signed/unsigned 16-bit mono/stereo through the high DMA channel (5 by default); mixer 80h/81h select the IRQ and DMA channels and 82h reports 8- or 16-bit interrupts, acknowledged by reading 22Eh/22Fh; the ASP (0Eh/0Fh), DSP RAM (F9h) and copyright (E3h) probes the Windows 98 driver waits on are answered.
- **Silence fixed:** the Windows 98 driver started 16-bit stereo autoinit playback (`B6 30`, 22050 Hz) and acknowledged each half-block interrupt, but the sink got nothing: RVPC muted output until D1h (speaker on), which the driver never sends. A DSP 4 does not mute on D3h; D1h/D3h only change what D8h reports. Checked by `sndrec32 /play /close c:\windows\media\tada.wav` from the Run dialog on a desktop checkpoint: 88,192 bytes reached the sink (0 before).

## Update (2026-12-21, Windows 98 network)
- **Windows 98 is on the network.** The guest's "NE2000 Compatible" adapter and TCP/IP get a DHCP lease from the virtual ISP (`10.0.2.15`, gateway `10.0.2.2`), `ping rvpc.local` gets 4/4 replies from `10.0.2.80`, and Internet Explorer loads `http://rvpc.local/` (`docs/images/win98-ie-network.png`). IE's first run opens the MSN signup wizard until `HKCU\Software\Microsoft\Internet Connection Wizard` `Completed` is set.
- **Wrong MAC (`52-52-54-54-00-00`):** the driver probes the PROM with 32 byte reads in byte mode (`WW` at 28-31 marks a 16-bit card), switches to word mode (DCR 49h) and then reads the station address with six byte `IN`s from a 12-byte remote read. On the real chip each data-port access in word mode moves a word, so a byte `IN` returns the low byte and the address advances by 2; RVPC advanced by 1 and handed the driver the doubled PROM bytes. Byte accesses in word mode now move a word (`tests/Ne2000Tests.lua` `word_mode_byte_access_moves_a_word`); after a restart `winipcfg` shows `52-54-00-12-34-56` (`docs/images/win98-winipcfg.png`).

## Update (2026-12-21, Cirrus CL-GD5446 and Windows 98 High Color)
- **Windows 98 runs at 800×600 High Color** on an emulated Cirrus CL-GD5446 (`core/Cirrus.lua` + `core/CirrusBlt.lua`, machine option `video = "cirrus"`). Cold-booted from `dx.snap.99700m` with the card swapped in, Plug and Play found "Cirrus Logic 5446 PCI", installed the driver from the CD and restarted; Display Properties then applied 800×600 High Color without a restart (`docs/images/win98-cirrus-800x600.png`).
- **VGA BIOS without a device:** SeaBIOS runs a fw_cfg `vgaroms/` file with no PCI bdf, so the Cirrus BIOS read BAR0 of device 0 and reported a linear framebuffer at 0. Naming the file `pci1013,00b8.rom` makes SeaBIOS run it bound to the card.
- **Missing desktop text:** GR30 bit 2 is the system-memory source and bit 1 the system-memory destination (QEMU `CIRRUS_BLTMODE_MEMSYSSRC` = 0x04); the engine had them swapped, so the driver's glyph blits (mode 8Ch: colour expand, transparent, CPU source) were dropped as video-to-system copies and icon labels and the clock never appeared. `win98_run --blit-log N` prints each blit.
- The card model was written against an old tree and ported onto the current renderer: it now feeds XRES/YRES/BPP into the packed-pixel path and resets the A0000 decode on mode changes.
- **More screen sizes:** Display Properties → Settings also applies 1024×768 and 1280×1024 High Color on the Cirrus card without a restart (`docs/images/win98-cirrus-1024x768.png`). Windows reverts a new size after 15 seconds unless "keep this setting?" gets a Yes; the earlier "tabs do not respond" report was a key script sent before the dialog existed, and keyboard (Ctrl+Tab) and mouse both switch tabs.
- **Studio Play on the Cirrus card:** `mkplace.py win98 --cirrus` with the exported driver disk (`--export-hdd`) boots to the 800×600 High Color desktop in a Play session (Enter dismisses the Daylight Saving notice Windows shows at boot).
- **Studio view over 1024 pixels:** Roblox refuses an `EditableImage` wider or taller than 1024 ("expects size.X and size.Y to be less than 1024"), so a 1280×1024 guest mode left the Studio shell on "EditableImage unavailable". `VgaView` now splits such a frame into a grid of images, each in its own label, and clips every dirty rectangle to the tiles it touches; checked in a Studio client with a 1280×1024 test pattern and a change across the seam.
- **Floppy under Windows 98:** from the Cirrus desktop checkpoint, `a:\` from Run opens the boot floppy in Explorer, and an MS-DOS Prompt window copies `WIN.INI` to `A:\RVPC.TXT`, lists it (6,469 bytes) and types it back. No emulator change needed.
- **Full-screen MS-DOS on the Cirrus card:** Alt+Enter in an MS-DOS Prompt window switches the card to 80×25 text (`ver` and `dir c:\` print normally), and Alt+Enter again returns to the 800×600 High Color desktop with the window and its text intact.
- **True Color:** Display Properties applies True Color (24 bit) at 800×600 without a restart ("Apply the new color settings without restarting"); the card runs 24 bpp with a 2400-byte pitch and the desktop draws correctly.

## Update (2026-12-21, Windows 98 COM1 and LPT1)
- **LPT1 printed nothing:** `echo hi>lpt1` in an MS-DOS Prompt answered "Not ready writing device LPT1". Two faults in `core/Lpt.lua`, each with a test in `tests/LptTests.lua`. The status port read `DFh`, and SeaBIOS INT 17h returns it XOR 48h, so reserved bit 0 reached DOS as "timeout"; it now reads `D8h`. After the strobe the BIOS waits for ACK (bit 6) to go low, which never happened, so every byte timed out; the first status read after a strobe now shows ACK low.
- **LPT1 verified:** `echo hi>lpt1` delivers `hi\r\n` and `copy c:\autoexec.bat lpt1` delivers the file (166 bytes in all).
- **COM1 verified, no bug found:** `mode com1:9600,n,8,1` then `echo hello>com1` delivers `hello\r\n`. The Modems control panel's detection goes through the protected-mode serial driver: 16 `ATE0Q0V1\r` probes (144 bytes) and 40 IRQ4s, then "did not find any new modems", as expected with nothing attached. Receiving from the host is covered in the next update.
- Device Manager lists Communications Port (COM1) and Printer Port (LPT1) without a warning mark (`docs/images/win98-ports.png`).
- Tools: `win98_run --com1-log PATH` and `--lpt-log PATH` save what the guest sent; the END line prints both byte counts. In key scripts, `{CTRL}` is a harmless filler key for waiting.
- **PCI ISA Bridge (Code 28):** Device Manager listed the PIIX3 function 0 under Other devices because its driver install had been cancelled during the PCI bring-up (the runner's auto-Enter landing on Cancel). Not an emulator fault: Reinstall Driver found "Intel 82371SB PCI to ISA bridge" (MACHINE2.INF) and it reports "working properly" without a restart; Device Manager has no warnings left. The fixed Cirrus disk was shut down through APM and exported.
- **Cirrus disk completed:** that disk descends from the pre-sound checkpoint, so it had no sound driver. Add New Hardware detection found the Sound Blaster 16, its gameport, the NE2000 and the standard floppy controller, installed them from the CD and restarted; afterwards `sndrec32 /play` of TADA.WAV delivers 88,192 bytes to the host sink and Device Manager lists no warnings. While the wizard sat idle Windows powered the monitor down (black text-mode frame); a mouse move restored the desktop.
- **Daylight Saving notice in Studio:** the disk's last guest date was June 1999 (Setup ran with `--rtc-date 1999-06-01`), while the RTC starts at 2026-01-01, so Windows applied the DST change and showed "New clock settings" on every Studio boot (Studio never writes the streamed disk back). One headless boot with `--rtc-date 2026-01-01`, OK on the notice and a clean shutdown settles the disk; the next cold boot at that date shows no notice.

## Update (2026-12-21, COM1 receive and printing under Windows 98)
- **COM1 receive verified, no bug found:** `win98_run --com1-modem 1` puts a stand-in modem on COM1 that echoes commands and answers each AT line with `OK`. The Modems wizard sends `ATE0Q0V1`, `ATI0` to `ATI10`, `AT%V`, `ATX3`, `ATX4` and `ATZ` through the protected-mode serial driver, reads every answer and reports a "Standard Modem" on COM1 (`docs/images/win98-modem.png`). Without the option it finds none.
- **Printing from Windows applications verified, no bug found:** Add Printer Wizard, Local printer, Generic / Text Only on LPT1 installs `TTY.DRV` and `UNIDRV.DLL` from the CD. The wizard's test page delivers 838 bytes to `--lpt-log` ("Congratulations! If you can read this information, you have correctly installed your Generic / Text Only."), and `notepad /p c:\autoexec.bat` prints the file with Notepad's header and "Page 1" footer.
- **16-bit protected-mode code was slow:** unpacking the driver CABs ran at 1.9M steps/s against 5M+ elsewhere. About one instruction in seven there loads ES or DS, and with paging on each load read the descriptor in seven separately translated accesses, built a table and flushed the lazy flags. `core/Fast.lua` now keeps the parsed result per selector and segment register and reuses it while the descriptor's address, table limit and 8 bytes are the same, so edits to the GDT or LDT are still seen at once. The same workload runs at 4.1M steps/s; `tools/lockstep.lua` is identical to the interpreter over 40M steps of it and 5M steps on three other checkpoints, and `tests/FastTests.lua` covers a guest that edits a descriptor between loads. `lockstep.lua` takes `cirrus` as a fifth argument for Cirrus checkpoints.

## Update (2026-12-21, FM music, sound timing and the floppy driver)
- **OPL3 (`core/Opl3.lua`):** the FM ports were latches with a status that always read 0, so AdLib detection failed and MIDI was silent. A YMF262 now renders all 36 operators, eight waveforms, four-op and rhythm modes, tremolo, vibrato and both timers, over 20 times faster than real time under Lune. Windows 98 lists it as "Creative Music Synth [220]"; Media Player plays a test file and a spectrum of `win98_run --wav` shows its seven notes at the right pitch, half a second each (`docs/images/win98-midi.png`).
- **Sound ran at the wrong pace:** a DMA block was read whole when it was started, with its interrupt at once, and the SB16 clock counted CPU steps instead of PIT counts (twice too fast at `timerDivisor` 2). DMA now moves in slices of 4 ms in guest time and the interrupt comes at the end of the block. High-speed (90h, 91h, 98h, 99h), silence (80h) and recording commands are answered too.
- **Windows' own floppy driver could not read a file:** the earlier floppy check ran before Add New Hardware installed the protected-mode driver (HSFLOP). With it, folders opened, but every file read ended in "General failure reading drive A" or an endless loop: the driver issues two READ IDs in a row and reset the controller after the second, because the interrupt came before it was waiting. `core/Fdc.lua` now takes time for seeks and transfers (four times as fast as a real drive), and READ ID reports the next sector each time. `copy` to A: and back compares equal with `fc /b`, and FreeDOS still boots from A:.
- **Studio audio:** Roblox documents `AudioStreamWriter` (`Write` takes Luau buffers, Studio only), but `Space` and `Write` raise "AudioStreamWriter is not enabled" in Edit and in Play, so the shell does not use it yet. The sink already says the rate and channels it would need.
- Tools: `win98_run --wav PATH` records the DSP and FM streams, `--insert-floppy PATH` changes the disk in A: after loading.

## Update (2026-12-21, CD-ROM reads in Windows and CD audio)
- **Windows' own CD driver read nothing:** `D:` opened as an empty window, because READ(12) took its sector count from packet bytes 6-8 instead of 6-9. The one-sector reads of the Windows 98 driver became zero-length reads that "succeeded" without data. DOS and Setup use READ(10), and the unit test had the same mistake, so nothing noticed. Explorer now lists the Windows 98 CD, and `copy` of `PRECOPY1.CAB` to C: compares equal with `fc /b`.
- **CD audio:** the drive refused every play command and the table of contents always said one data track. `core/Ide.lua` now holds a disc with data and audio tracks and answers PLAY AUDIO (10, 12, MSF, track), PAUSE/RESUME, STOP, READ SUB-CHANNEL, READ CD, MODE SELECT for the volume page, and MODE SENSE for changeable and default values. Play runs in guest time and a data read ends it. READ CD of a data sector returns zeros for EDC/ECC, and sub-channel data is refused.
- **`core/CueSheet.lua`** builds the disc from a CUE sheet: BINARY and WAVE files, MODE1 and MODE2 form 1 data tracks, pregaps.
- **Verified in Windows 98:** with a three-track disc inserted after loading, CD Player starts by itself (autoplay), shows the right track lengths and plays the disc to its end; every half-second note in the `win98_run --wav` recording has the right pitch and level. Explorer shows `Track01` to `Track03` (`docs/images/win98-cd-audio.png`).
- Tools: `win98_run --insert-cd PATH` changes the disc after loading, and `--iso` takes a `.cue` too. A checkpoint left without input blanks its screen after a while (monitor power-down); start key scripts with `{SHIFT}`.

## Update (2026-12-21, mixer volume and CD eject)
- **SB16 mixer applied:** the CT1745 volumes were stored but changed nothing. Each block a sink gets now carries the left and right gain of its source (`Format.left`/`right`: master x voice, MIDI or CD volume in 2 dB steps, the CD output switches and the output gain), and `Sb16.mixdown` turns it into 16-bit stereo at that level. The Sound Blaster Pro registers (04h, 22h, 26h, 28h, 2Eh) are views of the 5-bit ones, as on the chip. CD audio goes through the same mixer, like the cable in a real PC. A CT1745 powers up at -14 dB with the CD muted; RVPC starts at full volume because the host has no amplifier to make up for it. Treble and bass are stored, not modelled.
- **Checked in Windows 98** with `win98_run --wav`: Windows sets every line to E0h with x2 output gain, and a test CD comes out 6 dB below its file (RMS 3197 against 6364), which is what those registers add up to. One step down on Wave makes the same sounds 2 dB quieter, Mute gives silence, and Balance moved left changes TADA.WAV by -2 dB left and -4 dB right (registers D8h and D0h).
- **Eject:** START STOP UNIT with LoEj opens the tray unless the guest has locked it. Until it closes, or `Ide.insertCd` puts a disc in, commands that need a disc answer NOT READY, medium not present; INQUIRY, MODE SENSE/SELECT and the tray commands still work. Closing it reports a disc change. In Windows 98, File > Eject on `D:` opens it, `D:` then says "The device is not ready", and an audio CD put in afterwards starts CD Player.
- **Test keys:** typing right after Ctrl+Esc, R can land in the window behind while the Run dialog loads; Volume Control beeps at every such key, which looks like a looping sound in the recording.

## Update (2026-12-21, PC speaker)
- **`core/Speaker.lua`:** port 61h bit 1 and PIT channel 2 had no output. The speaker now follows the channel's output count by count and hands the sink mono 16-bit blocks at 49716 Hz (one sample per 24 PIT counts, the share of them the cone was driven, through a 20 Hz high-pass). It runs only while bit 1 is set or the high-pass settles. Port writes take effect at the next device pass (32 steps), so fast pulse-width playback has some jitter.
- **PIT mode 3 ran at half its frequency:** the output toggled once per period instead of twice, so port 61h bit 5 and the read-back status were wrong. Mode 2 toggled too, instead of staying high until its last count. `Pit.output` now derives both from the count.
- **Channel 2's gate (port 61h bit 0)** was ignored: low now pauses modes 0 and 4 and holds modes 2 and 3 high, and the rising edge restarts modes 2 and 3 and starts modes 1 and 5, which no longer start on the count write. Until the first write to port 61h the gate counts as high.
- **Checked in Windows 98:** cold boot to the desktop as before. `debug` in an MS-DOS Prompt with `o 43 b6`, `o 42 a9`, `o 42 4`, `o 61 3`, and `o 61 0` a few seconds later: `win98_run --wav` records 5.9 s at 1000 Hz and nothing else on the speaker. `echo ^G` in the same window does not reach the speaker: Windows plays its default beep through the Sound Blaster instead (0.9 s in the `.dsp.wav` recording).
- Not modelled: a new count in modes 2 and 3 takes effect at once instead of at the end of the half period, and the CT1745's PC speaker volume (3Bh) does nothing.

## Update (2026-12-21, Studio boot time and the disk bridge)
- **Studio Play re-measured on the current build:** the Cirrus disk showed the taskbar and first icons after ~200 s, the README still said ~13 minutes. A third of the frames did nothing but wait for a disk block.
- **Each 256 KB block took ~0.33 s, now ~0.13 s:** `disk_serve.py` listened on 127.0.0.1 only, and Windows tries `::1` first for `localhost`, which costs 0.2 s per request. It now answers on both loopback addresses. The bridge can't use the address instead: Roblox refuses it with "Request to private/reserved IP addresses is not allowed". Blocks also travel as buffers instead of base64.
- **Result:** the same boot reaches the same step count (267M, taskbar and first icons) in ~160 s, and the Bochs VGA disk is at its desktop in under 7 minutes, including Windows' "New clock settings" notice and its Date/Time window. The mouse (Cirrus disk) and the keyboard (Bochs disk) reach the guest.
- **1 MB blocks tried and dropped:** 98 round trips instead of 186, but each takes longer and the boot is no faster (241M steps after 150 s, against 247M).

## Update (2026-12-21, recording with the Sound Blaster)
- **Recording returned silence:** the DSP's recording commands moved the right number of bytes at the right pace, all of them zero level. They now carry what the CT1745's input mixer selects: CD audio and FM music through the switches in 3Dh (left) and 3Eh (right), their volumes, and the input gain in 3Fh/40h. A mono recording is the left input channel. The card's own wave output is not a recording source, as on the chip.
- **Timing:** a CD sector is 13 ms of sound and FM is rendered in blocks of 10 ms, but the recording DMA moves every 4 ms. Each source therefore passes a 20 ms delay line and is resampled to the recording rate, averaged over the step when that rate is lower.
- **Microphone:** the host may supply one with `microphone(frames, rate)` in the machine's config, asked only when the DMA channel can take the samples. `win98_run --mic PATH` plays a WAV into it.
- **Checked in Windows 98** with Sound Recorder and `win98_run --wav` of the playback: a 1 kHz microphone tone comes back as 2 s of 1000 Hz without a break, and a test CD's half-second notes (522, 659, 784 Hz) come back in order, each 0.5 s long. Recording Control selects every source after the driver is installed, so nothing had to be set first. MIDI recording is covered by a unit test only.
- Not modelled: there is no line-in source, and the microphone's automatic gain control (43h) does nothing. The Studio shell supplies no microphone.

## Update (2026-12-21, VGA modes for DOS programs)
- **CGA modes 4, 5 and 6 were a solid colour:** the renderer took them for planar modes. They are now drawn from the B8000 window, two banks of 8 KiB, with 2 or 1 bits per pixel. That window stays plain RAM as in text mode, so changed lines are found by comparing.
- **No smooth scrolling and no split screen:** attribute register 13h (pel panning), CRTC 08h bits 5-6 (byte panning) and CRTC 18h (line compare) were stored but not used. A side-scroller moved in steps of 8 pixels, and its status bar, shown by the line compare, was missing. Planar, mode 13h and mode X pictures follow them now, including attribute register 10h bit 5, which holds the lower part still.
- **Text was always 80x25:** columns, font height and row pitch now come from the CRTC, so 80x43, 80x50 and 40x25 work, and mode 7 reads B0000.
- **Checked in Windows 98** with a small test program on a floppy, on the Cirrus disk: modes 4 and 6, a panned EGA playfield above a fixed bar, panned mode X, and 50-line and 40-column text (`docs/images/win98-dos-graphics.png`). Alt+Enter takes the mode 4 and EGA screens to a window, where Windows draws them itself, and back to full screen with panning and split intact.
- `tests/VgaMode12Tests.lua` also writes around the edges of panned and split pictures and compares what the dirty rectangles repaint with a full redraw.
- Not modelled: panning and split screens in text and CGA modes, 9-dot characters, planar graphics through the B0000/B8000 windows, and register changes in the middle of a frame.

## Update (2026-12-21, Sound Blaster sound from DOS programs)
- **Direct DAC (10h):** samples a program writes one at a time reached the sink as single bytes without a rate, so nothing could play them. The level is now held in guest time and handed over as 8-bit mono at 49716 Hz, until 0.1 s after the last write.
- **ADPCM (16h, 17h, 1Fh, 74h-77h, 7Dh, 7Fh):** the 4, 2.6 and 2-bit formats were not known, and their length bytes ran as commands. They are decoded in `core/Sb16.lua` and take their playing time. Steps and bit order follow DOSBox's decoder.
- **Direct ADC (20h)** returns the microphone, CD or FM music through the input mixer, over the time since the last read, instead of silence.
- **Smaller commands:** E2h (DMA identification) writes its answer to memory, 45h/47h resume auto-init, and MIDI output (38h, UART modes 34h-37h) is swallowed, because no MIDI device is connected. The parameters of 04h and 08h no longer run as commands.
- **PIT mode 3 count reads** step by two and pass through the count twice per period, as on the chip. A program timing itself with the BIOS's own timer setting measured half the time.
- **Checked in Windows 98** with a small test program in an MS-DOS Prompt, which programs the card itself, and `win98_run --wav`:

| Program | Result |
| --- | --- |
| 3 single 8-bit blocks (14h) of 4096 bytes at 8 kHz | 3 interrupts, 1.54 s at 1000 Hz |
| 8 auto-init blocks (1Ch) of 2048 bytes | 8 interrupts, 2.05 s at 1000 Hz |
| 64 auto-init 16-bit stereo blocks (B6h) at 22050 Hz | 64 interrupts, 1.49 s at 2756 Hz |
| 2 blocks of 4-bit ADPCM (75h) | 2 interrupts, 1.02 s at 1000 Hz |
| direct DAC, polled, 8000 samples | about 16,000 samples/s, a steady tone |
| direct DAC from a 1000 Hz timer interrupt | tone about 10% low: Windows loses some of the interrupts |
| direct ADC and 8-bit DMA recording (24h) of a 1 kHz tone | 491 and 512 cycles in half a second, at the same level |

- **Limit:** a 4 kHz timer interrupt in a DOS box asks more of Windows than ~3 M guest steps/s can give. Windows then offers MS-DOS mode for the program ("SB may not run well unless it is run in MS-DOS mode").
- `win98_run --wav` writes sound at another rate than the source's first to its own file, because one WAV has one rate.

## Update (2026-12-21, MS-DOS mode and real-mode speed)
- **"Restart in MS-DOS mode" works:** Windows leaves protected mode and COMMAND.COM shows `C:\WINDOWS>`; `ver`, `mem` (604 KB free) and Sound Blaster programs run, and `exit` restarts Windows to the desktop (`docs/images/win98-msdos-mode.png`). Direct DAC playback from an 8 kHz timer interrupt, too much for a DOS box, gives 1001 Hz for the 1000 Hz test tone and 8000 samples in 18 ticks there. `D:` is missing because the disk's `CONFIG.SYS` loads no CD-ROM driver.
- **It was slow, though:** 2.3 M steps/s against 7 M/s for the desktop. Almost no instruction went to the interpreter (76 in 10 M); the cost was inside `core/Fast.lua`:
  - 26% of all steps were stores and 8% loads that missed the data TLB. It refused everything from A0000 to FFFFF, so each push and pop on SeaBIOS's stack at EA000 took the long way. Pages there now go into the TLB if they are RAM, and into the write TLB only while the PAM registers leave them unlocked; a changed lock flushes it.
  - DOS keeps code, data and stack in the same pages, and each store there searched the page's decoded instructions. One byte per 16 bytes of RAM now records whether an instruction may lie there.
  - 9% of steps moved the code window. A real-mode INT, far call or return reloaded all six segments and validated the page again; now only CS changes, and a page that already holds decoded code is reused.
- **Result:** 4.7 M steps/s in MS-DOS mode, 4.2 instead of 2.6 M/s for the first 60 M steps after power-on (BIOS and DOS), 7.6 instead of 7.0 M/s for a desktop with a DOS box.
- **Checked:** `tools/lockstep.lua` is identical over 15 M steps on each of four checkpoints (the DOS prompt, `exit` restarting Windows, the kernel starting, a desktop with a DOS box). It now compares the base a lazily loaded real-mode segment is going to have. Two new tests in `tests/FastTests.lua` patch the tail of an instruction and lock a cached BIOS page.
- `win98_run --bench N --bench-run 1 --slow-hist 1` lists the instructions the cache hands to the interpreter.

## Update (2026-12-21, Windows start-up speed)
- **Where a boot spent its time:** 340 M steps from reset on the Cirrus disk, timed in 20 M step slices. Three costs stood out:
  - **Disk reads.** Each `REP INSW` of a sector took 120-420 us, because every word went through the segment check, the translation, the port decoder and (in V86 code) the I/O permission bitmap. That was up to a fifth of the phases that load files. `core/Fast.lua` now checks the port once and copies runs of up to a sector between the IDE buffer and RAM (`Ide.block`). An element that crosses a page, a backward copy and any other port still go to the interpreter.
  - **Moves between code pages:** up to 0.9 M per 20 M steps in Windows, each validating CS and the translation again. A code TLB, flushed together with the data TLB, now answers 94% of them.
  - **Ring 0 writes to read-only pages.** Windows leaves CR0.WP clear and reads files into pages it has marked read-only. The data TLB refused them, so each store took the long way. They are cached now while WP is clear.
- **Bug found on the way:** `INS` read the port before translating the destination, so a page fault lost a word of the sector when the instruction restarted. The destination is translated first now, in the interpreter too.
- **A crash that was not ours:** one boot stopped right after writing a checkpoint because `CT`, a variable that is only ever given buffers, held a number. A 60-line script without any emulator code shows the cause: under Lune 0.11.1, `A, B, C = x, y, z` on captured variables holding buffers stores a stray value about once in 3 million times, apparently when the garbage collector is marking. One assignment per line never does, and Lune 0.11.2 did not in two runs. `refresh` in `core/Fast.lua` was the only place with that pattern (since the cache was written) and now assigns one at a time.
- **Result:** 340 M steps from reset take 77 s instead of 86 s; drivers and system files load at 3.8 instead of 3.2 M steps/s; MS-DOS mode is unchanged within 2%.
- **Checked:** `tools/lockstep.lua` is identical over 15 M steps on each of four checkpoints. New tests in `tests/FastTests.lua` read and write sectors aligned and across a page in the middle of a word, fault in the middle of a `REP INSW`, and remap a code page.
- **What is left** in that phase: protected-mode far calls, returns and interrupts, about 6% of the time, and the device pass every 32 steps, up to 10%.

## Update (2026-12-22, MIDI port and OpenGL)
- **MPU-401 at 330h:** the Sound Blaster had no MIDI port, and what the DSP's own MIDI commands sent was dropped. `core/Sb16.lua` now has both: the MPU-401 with reset and UART mode, its interrupt on the card's line and in bit 2 of mixer register 82h, and DSP commands 30h-38h, with input and time stamps. The host plugs in a device through `midi = { writeByte, readByte }` in the machine's config; input arrives at the 3125 bytes/s of a MIDI cable.
- `win98_run --midi PATH` writes what the guest sent as a standard MIDI file.
- **Checked in Windows 98:** the sound driver lists "SB16 MIDI Out [330]". With that selected, Media Player's output holds every note and program change of the test file in the right order, notes 476 to 480 ticks long instead of 480 (0.5 s).
- **Disks installed before this** have the card without the port, and a cold boot alone does not add it. In Device Manager, Sound Blaster 16, Resources: clear "Use automatic settings" and choose "Basic configuration 6" (220h, 330h, 388h, IRQ 5, DMA 1 and 5). No restart is needed.
- **Not checked:** whether a new Windows installation finds the port by itself; MIDI input is covered by unit tests only.
- **OpenGL:** the 3D Pipes, 3D Maze and 3D Flying Objects screen savers run and look right. They needed no change.

## Update (2026-12-22, joystick)
- **Gameport at 200h-207h:** Windows had a "Gameport Joystick" device loaded, but nothing answered its port. `core/Gameport.lua` has the four one-shot axis timers and four buttons. The timers run on the CPU's instruction count, not on the 32-step device pass, so a program counting reads in a loop gets the same number each time.
- **Host side:** `Machine:setJoystick`; the first gamepad in Roblox (left stick or D-pad, right stick as axes 3 and 4, A B X Y as buttons 1-4); `win98_run --joystick X,Y,BUTTONS` and `{JOY:X,Y,BUTTONS}` in `--keys`; `joy X Y BUTTONS` for the Studio shell's `RvpcCmd`.
- **Checked in Windows 98:** Game Controllers accepts a "2-axis, 4-button joystick", and its Test page shows the centre, the bottom left corner and buttons 1 and 3 as the host sets them, without calibration. In an MS-DOS Prompt a loop on port 201h read X = 253 and Y = 6 (stick at 50%, -100%) eight times out of eight.
- **Limits:** SeaBIOS has no INT 15h/84h, so programs that ask the BIOS for the joystick get "unsupported"; most read the port. Axes 3 and 4 are only unit-tested.

## Update (2026-12-22, device passes and protected-mode far transfers)
- **The device pass ran every 32 steps** whether or not a device had anything to do: up to 10% of the time while Windows starts. `Machine.run` now asks when the next event is due (timer channel 0, the RTC, the Sound Blaster's tick) and runs up to 1024 steps to it. A port access first brings the timers up to the current instruction and puts the next pass at most 32 steps away, so interrupts a driver starts arrive as fast as before. While the floppy drive or a disk write is busy, the pass stays at 32.
  - A program that reads the timer's count gets the exact one now, not the one of the last pass.
  - A halted CPU skips to the next timer or RTC event in one go. It used to halve the distance about ten times.
- **Protected-mode far calls, jumps, returns and IRET** went to the interpreter, 7-14 us each. `core/Fast.lua` does the ones that stay in their privilege level itself. A CS selector is remembered with the 8 bytes of its descriptor and is valid while those bytes stand, as for the data segments. V86 far transfers, and V86 IRET at IOPL 3, take the real-mode path. Gates, ring changes and new selectors still go to the interpreter.
- **Result** (old and new code side by side, Lune):

| Workload | Before | After |
| --- | --- | --- |
| Cold boot, first 340 M steps (Cirrus disk) | 85 s | 71 s |
| Kernel starting (`md5` checkpoint, 40 M steps) | 3.8 M steps/s | 4.65 M/s |
| Desktop with a DOS box | 7.7 M steps/s | 9.0 M/s |
| MS-DOS mode at the prompt | 4.4 M steps/s | 5.1 M/s |
| CAB unpacking (16-bit protected mode) | 3.2 M steps/s | 3.5 M/s |

- **Checked:** `tools/lockstep.lua` is identical over 15 M steps on each of four checkpoints. New tests in `tests/FastTests.lua`: far transfers in protected and V86 mode, a descriptor changed between two calls, and the timer's count and interrupt far away from any device pass.
- **Checked in Windows 98:** a cold boot reaches the same desktop, and the seven Sound Blaster test programs in an MS-DOS Prompt report the same interrupts and record the same pitches and lengths as on 2026-12-21.
- **Studio Play, Cirrus disk:** the desktop with all its icons is up in under 2 minutes (it took ~160 s to the first icons on 2026-12-21), at about 2.4 M steps/s; the mouse reaches the guest.

## Update (2026-12-22, ring changes and page tables)
- **Interrupts, faults and returns between rings** went to the interpreter, 18-31 us each and about 11% of a desktop with a DOS box. `core/Fast.lua` now delivers through 32-bit gates to ring 0 itself (INT n, its #GP when the gate is ring 0's own, and what V86 code below IOPL 3 traps on: INT, PUSHF, POPF, IRET, CLI, STI and the ARPL Windows plants as a call to its monitor), and IRETD and RETF return to ring 3 or V86 code. It walks the page tables without side effects first; a frame that crosses a page, a 16-bit gate, a task gate or a missing page goes to the interpreter with nothing changed. LAHF, SAHF, MOV from CRn, MOV CR3, LIDT, LAR and LSL are decoded too. Steps left to the interpreter on that desktop: 3,547 instead of 19,186 in 15 M.
- **A page table stayed one for good.** Stores to a frame that once held a page table took the slowest path for ever, even after Windows had reused it as data; a sector read into one took 1.5 ms instead of a few us. A frame no walk has used since the last CR3 load is now released on the next store.
- **One changed page-table entry cleared 1024 TLB slots**, spread over 16 MB: 81 us, 29,000 times in a boot. Now the live page directory tells which slots map that table, usually one or two.
- **TLB misses** whose translation the CPU still has are copied over without the full access path.
- **Result** (old and new code side by side, best of 2-4 runs, 15 M steps from a checkpoint; the PC was busy with other work):

| Workload | Before | After |
| --- | --- | --- |
| Desktop with a DOS box (`sv1`) | 1.57 s | 1.29 s |
| Desktop with a dialog open (`gp3`) | 0.96 s | 0.87 s |
| Kernel starting (`md5`) | 4.00 s | 3.74 s |
| MS-DOS mode (`md2`) | 2.83 s | 2.81 s |
| Cold boot, first 340 M steps | 70.8 s | 67.8 s |

- **Checked:** `tools/lockstep.lua` is identical over 15 M steps on each of four checkpoints. It cannot see an error in the paging code, which both engines share, so old and new code also ran a cold boot next to each other: registers and segments every 100,000 steps and all RAM every 1.6 M are identical over 400 M steps. The Sound Blaster programs record the same bytes. Six new tests in `tests/FastTests.lua`; every program there now also runs in one uninterrupted run, which hides less than short ones: a review found that a code fetch could start to track a page table without the cache noticing, and only a run longer than four steps shows it.
- **Studio Play, Cirrus disk:** boots to the desktop at about 2.8 M steps/s (2.4 before), and the Start key opens the menu.
- **Checkpoints from before this** load: their page-table entries have no epoch and stay tracked until the next walk.
- **What is left:** a far return in the last 15 bytes of a segment, HLT, CR0 writes and hardware interrupts still go through the interpreter, by estimate 4% of the time on that desktop. The rest is mostly plain instructions.

## Update (2026-12-22, the rest of the 8254)
- **BCD counting** was accepted and ignored. Counts are now written and read in BCD when the control word asks for it, and 0 stands for 10000.
- **A new count without a control word restarted the running period.** The chip finishes the period first, or half of it in mode 3, so a DOS program that sweeps the PC speaker's pitch no longer cuts half waves short, and one that reprograms the system timer loses no time.
- **The low byte of a count was in use before the high byte arrived**: a period that ended between the two `OUT`s ran with half of each count.
- **A control word did not stop its channel**: the old count ran on and could raise IRQ0. Now the channel waits for a count, and in mode 0 the first of two bytes stops it.
- **Read-back's null count flag** (status bit 6) is set until a written count is in use. Reads and writes keep their own byte order, and a second latch before the first is read changes nothing.
- **Short speaker pulses:** the count at which a one-shot pulse ends was credited with sound for the whole batch before it, so pulse-width sound depended on how many steps the machine ran at a time.
- **Windows relies on this:** when a DOS program asks for a 1 kHz timer, Windows rewrites channel 0's count in mode 2 without a control word. The first short period now starts when the old one ends, which moves the phase of timer-paced sound by a few milliseconds; the rate is the same. Of the seven Sound Blaster programs, the four that play by DMA (ADPCM included) sound byte for byte the same.
- **Checked in Windows 98:** a test program on channel 2 finds only decimal digits in 20,000 BCD reads, and sees the null count flag (`F4`, then `B4` once the old period is over) both in MS-DOS mode and in an MS-DOS Prompt. A cold boot reaches the desktop, `tools/lockstep.lua` is identical on both checkpoints tried, and the speed is the same.
- **Mode X in a window** (untried until now): Windows shows a still picture and its own message, "You cannot run this graphics application in a window", and suspends the program. Alt+Enter brings it back full-screen with the same picture; that switch, like the one of a mode 4 program, takes some tens of millions of steps, so a screenshot right after the key still shows the window.

## Update (2026-12-22, floppy formats)
- **Every disk had 18 sectors per track.** Now the size of the image tells the format: 720 KB (9 sectors, 250 kbps), 1.44 MB (18) and Microsoft's DMF (21), both at 500 kbps. A 360 KB image reads as the first half of a 720 KB disk. The controller only finds sectors at the data rate they were recorded at, which is how the BIOS and Windows tell the formats apart.
- **A read past the end of a track** moves the sectors that are there and then reports the missing one. Windows' driver depends on it: it asks any new disk for 18 sectors, and without those first 9 it called a 720 KB disk a general failure.
- **FORMAT TRACK** on the first track, at another rate, changes the format of the disk. `format a: /f:720` used to look fine in Windows but left a 1.44 MB image with gaps; now `win98_run --floppy-out` writes a regular 737,280-byte one. A 720 KB image cannot be formatted to 1.44 MB.
- **An empty drive** never sees the index hole, so a command there ends only when the driver gives up and resets the controller. Windows then says "Not ready reading drive A" instead of "General failure". A search on a disk takes two turns before it fails.
- **A failed command** reported the side of the command before it.
- **Checked in Windows 98:** a 700,000-byte file from a 720 KB disk and a 1,700,000-byte file from a DMF disk copy without a difference in an MS-DOS Prompt, the first also in MS-DOS mode through SeaBIOS. `format a: /u`, then `/f:720`, then a copy of `EXPLORER.EXE` to the new disk compares equal. A protected disk gives "Write protect error". Cold boots with a disk in the drive and without one reach the desktop.
- **Disk Defragmenter and ScanDisk** (untried until now): the hard disk is defragmented in about 2.5 G steps, and ScanDisk finds no errors before and after.
- **Limits:** a disk's format is known by its image size alone, so a host that takes out a 1.44 MB disk the guest formatted to 720 KB must put back `Fdc:floppyImage()`, not the old buffer. In MS-DOS mode SeaBIOS reports an empty drive as a general failure.

## Update (2026-12-22, DOS boxes painted on the desktop)
- **Symptom:** after Alt+Enter to full screen and back, or after the monitor's power saving, whatever a DOS box in a window printed was also drawn across the top of the desktop, and the last character of each piece of text was missing in the window (`Directory of C:\WINDOW`).
- **Cause:** SeaBIOS's VGA BIOS does not look at the standard mode byte `40:49`. It keeps the mode in `40:BA` and the offset of its table entry in `40:BC`. Windows gives every DOS box its own copy of the standard video bytes, but these two are shared. When the desktop sets its mode again, they say "800x600 High Color" for the DOS box too, and the BIOS draws its characters into the frame buffer (through `INT 15h/87h`).
- **Fix:** `Machine.syncVgaMode` puts 75 bytes of code into the zeros at the end of the VGA BIOS image, in front of both `INT 10h` entries. When `40:49` holds a standard mode that differs from `40:BA`, it sets both of the BIOS's bytes from `40:49`. The files in `roms/` stay as they are, and an image that is laid out differently is used unchanged.
- **Checked in Windows 98 on the Cirrus card:** a cold boot, then an MS-DOS Prompt, Alt+Enter twice and `dir c:\windows`: complete text, clean desktop. The same steps with the old BIOS show the fault.
- **Also checked:** the Bochs card cold-boots to its desktop, and Studio Play boots the Cirrus disk to the desktop with this and the new floppy code, at about 2.4 M steps/s.
- **Checkpoints from before this** keep the old entry in their interrupt table until the next cold boot.

## Update (2026-12-22, a Pentium MMX)
- **Programs could not see CPUID.** EFLAGS bit 21 (ID) never changed, which is how software tells an old 486 from a newer CPU, so Windows and every program took the machine for a plain 486. The bit works now, and CPUID says family 5, model 4 (Pentium MMX) with FPU, TSC, MSR, CMPXCHG8B and MMX. VME, DE, PSE and MCE are not modelled and not offered.
- **MMX** is in `core/Mmx.lua`. MM0-MM7 are the significands of the x87 registers, so FNSAVE and FRSTOR switch them between tasks. `tools/mmx_vectors.py` runs each of the 44 operations on this PC's own CPU with 400 inputs, and `tests/MmxTests.lua` compares checksums; the x87 status and tag words after MMX code come from the real CPU too.
- **RDTSC returned 0 in EDX**, so the counter jumped back every 4.3 G instructions. It now carries into EDX, and WRMSR can move it without disturbing the devices, which are paced by the same count.
- **CMPXCHG8B, RDMSR and WRMSR** are in. So is RDPMC, though the counters count nothing. An MSR a Pentium MMX does not have is #GP.
- **WAIT raises #NM** when CR0.MP and TS are set. Before, a task could get the x87 error of the task that used the FPU before it.
- **x87 and MMX run from the instruction cache.** They went through the interpreter at 0.6 M instructions/s. Now the operand is decoded once and the same code in `Fpu.lua` and `Mmx.lua` runs on it: 2.0 M/s with memory operands, 3.9 M/s between registers, 2.3 M/s for MMX. In Windows, 8 M steps of the 3D Pipes screen saver take 2.31 s instead of 4.67 s; integer code runs at the same speed as before. FSTENV, FSAVE, FCMOV, FCOMI and their kind still go to the interpreter.
- **Checked in Windows 98:** System Properties shows "GenuineIntel, Pentium(r) Processor", and a test program in an MS-DOS Prompt reads the CPUID features and finds an MMX sum of 1 KB equal to the same sum byte by byte. Both video cards cold-boot, and Studio Play boots the Cirrus disk to the desktop. `tools/lockstep.lua` is identical over 4 to 6 M steps on four checkpoints, 3D Pipes among them, and 6,000 random x87 and MMX programs leave the same registers and memory in the cache and in the interpreter (300 of them run with the tests).
- **Two older bugs a review of this turned up**, both in the interpreter, which runs instructions that cross a page: an `ADC` to memory whose store faulted had already changed the carry it restarts with, and a store across two pages wrote its first bytes before the second page faulted, so the restarted instruction read its own result. Now the arithmetic flags go back with ESP, and both pages take their faults before a byte is written.

## Update (2026-12-22, random programs with paging)
- **The open question from the Pentium MMX review:** one random program in 6,400 left different memory in the cache and in the interpreter after an IRETD to V86 code. The difference was one Accessed bit. The cache remembers the descriptor of a segment before it leaves it, and read that descriptor through a page walk of its own when the GDT's page was not in the TLB. Now it only remembers what the CPU has already walked to. Windows was never affected: a page that is marked accessed once too often costs nothing.
- **The random programs in `tests/FastTests.lua` now run with paging** in ring 0, in 32-bit and 16-bit ring 3 (an LDT with short, absent and read-only segments, as Windows programs have) and in V86 mode. Pages are absent, read-only, supervisor-only or swapped, addresses sit next to page ends, the #PF handler maps the page and restarts the instruction, and every other fault goes on one byte further, so a program lasts about 200 instructions instead of 35. They compare CR2, all segment registers and the page tables too.
- **What they found in the cache,** each fixed, with a test that fails on the old code:
  - BTS, BTR, BTC, SHLD and SHRD whose store faulted had already changed the flags that the fault handler finds in its frame.
  - REP CMPS and REP SCAS interrupted by a page fault showed the flags of the last comparison. A real CPU shows those from before the instruction, and so does the interpreter.
  - LES and its kind, and far CALL and JMP through memory, read the first part of a pointer that crosses the segment limit before raising #GP.
  - A fault raised while a page fault was being delivered pushed its frame below the unfinished one.
  - After a triple fault the time-stamp counter started with the instructions from before the reset.
- **In the interpreter:** a far JMP through memory read the selector before the offset, so CR2 pointed at the other half of the pointer when both were on an absent page.
- **Checked:** 21,000 random programs without a difference, `tools/lockstep.lua` identical over 4 M steps on six checkpoints (MS-DOS mode, a starting kernel, the desktop and 3D Pipes among them), both video cards cold-boot to the desktop, and the speed is the same as before.

## Update (2026-12-22, video memory in one copy)
- **Found by profiling Internet Explorer's start,** which spends most of its time walking the registry in VMM. That loop already runs from the cache; what still took the slowest path, through `Cpu.write32` and its page walk, was elsewhere:
  - **Process switches:** VMM copies its page directory slot by slot, 64,000 to 173,000 stores in 20 M instructions on four checkpoints. A slot that keeps its value or was not present has nothing cached, so it is a plain store now. A slot that changes still drops what was cached through it.
  - **Video memory:** Windows' drawing code and OpenGL write to the linear framebuffer, and each dword went through as two words or four bytes. `core/Memory.lua` now passes dwords on whole, and `core/Fast.lua` asks the card where a run of bytes lies (`direct`) and copies it at once. The card says no while it has to see each access: Cirrus bit expansion, a waiting BitBLT, its registers at the end of the framebuffer, masked planes, planar modes and the Cirrus banks at A0000.
- **Speed:** a full 640x480x16 screen from RAM with `REP MOVSD` 1,900 times a second instead of 3.2, and mode 13h, which DOS games use, 47,000 times instead of 23. In Windows the slowest path is taken 3 to 7 times less often; the checkpoints themselves run at most 2% faster, since they draw little that way.
- **Tried and dropped:** decoding two instructions into one closure. The call costs the time, not the loop around it, so it gained nothing measurable.
- **Checked:** the random paged programs in `tests/FastTests.lua` now also hit the linear framebuffer and the mode 13h window, and compare video memory, the VGA latches and the rectangles to redraw: 12,800 programs without a difference. `tools/lockstep.lua` is identical over 4 M steps on eight checkpoints, and both video cards cold-boot to the desktop.

## Update (2026-12-22, planar modes, mode X and Cirrus banks)
- **Windows' 16-colour desktop on the default Bochs card and most DOS games** draw through the VGA's planes, which had been left on the slow path: every byte went from the cache through `Cpu.lua` and `Memory.lua` to `Vga.lua`. Three things were slow:
  - **VGA registers.** A word written to 3CE/3CF took 1.65 us, because `core/Machine.lua` asked every other device first, twice. The VGA's ports come first now, and `core/Fast.lua` no longer hands the whole CPU over for them, since they cannot raise an interrupt. Changing the read or write mode (GC5) works out the picture's shape again only if the shift mode changed. In a loop, OUT takes 0.27 us instead of 2.0.
  - **Single bytes.** The last page of video memory read and written this way is kept next to the data TLB, so the card is asked directly: about a third of the time.
  - **String instructions.** `cardFill`, `cardWrite`, `cardRead` and `cardMove` in `core/Vga.lua` do a whole run: `buffer.fill` and `buffer.copy` per plane where the write pipeline allows it (also the latch copies of write mode 1), one byte after the other inside the card where it does not.
- **Cirrus banks at A0000** (DOS SVGA programs) count as plain video memory now, unless the card expands bits or waits for BitBLT data.
- **Reading 3DA** no longer forces a pass over all devices: the retrace bits depend on no timer.
- **Speed** (test programs): filling a mode 12h screen 36,000 times a second instead of 13, scrolling it through the latches 30,000 instead of 12, a mode X screen from RAM 80,000 instead of 55, single pixels 5 times as fast.
- **In Windows itself** the gain is small: 120 M steps with a dialog open on the 16-colour desktop took 21 s instead of 22, with the same picture. Drawing is a small part of what Windows runs.
- **Checked:** `tests/VgaMode12Tests.lua` compares 600 random runs with the same bytes one at a time (planes, latches, dirty rectangles), and `tests/FastTests.lua` has seven new programs and three new random sets for planar modes, mode X, odd/even and Cirrus banks; 5,000 longer random programs showed no difference. `tools/lockstep.lua` is identical over 3 M steps on six checkpoints, both cards cold-boot to the desktop, and so does Studio Play on the Cirrus disk.

## Update (2026-12-22, DirectX)
- **DirectX had never been tried.** `dxdiag` (DirectX 6.1a) on the Cirrus checkpoint, every test answered as a user would:
  - **DirectDraw:** hardware acceleration is on. Rectangles on the desktop, blits from a back buffer, and the bouncing box in 640x480 full-screen with page flips are all drawn: "All tests were successful".
  - **Direct3D:** the software renderer turns a lit cube in 640x480. The card has no 3D, as on the real one. "All tests were successful".
  - **DirectSound:** every format it offers and 3D buffers through "SoundBlaster 16 Direct Sound Driver": "All tests were successful", and the recording holds each sound.
  - **DirectInput** lists the "Two axis, four button" joystick as present.
  - **DirectMusic** was silent for minutes. Nothing is wrong with the synthesizer: its reverb alone takes about 250 instructions for each sample at 22 kHz, 5.5 M per second of guest time, and the guest's clock advances a second for far fewer. It never catches up, so the music never starts. With the clock slowed (`--timer-div 14`) it plays and the test succeeds.
  - DxDiag takes about 250 M steps to collect its data behind an hourglass. That is not a hang.
- **MMX was the slowest code left in the cache.** Direct3D's renderer and DirectSound's mixer are written in it, and each instruction went through `Mmx.execute` with a table for its operands and two checked 32-bit accesses. `core/Fast.lua` now makes a closure per kind: loads and stores of 8 bytes at once, the operations on both halves called directly, shifts, packs and register moves. The arithmetic itself is still the code in `core/Mmx.lua` that was checked against a real CPU. Direct3D's cube runs at 4.4 M steps/s instead of 2.9, its pixel loop alone at 5.5 instead of 3.1, MMX loads and stores twice as fast.
- **`win98_run` options:** `--shot-every M` writes a screenshot every M million steps, `--hist-top N` prints more lines of `--hist`.
- **Checked:** 4,000 long random x87 and MMX programs with paging (rings 0 and 3, 16-bit, V86) without a difference; `tools/lockstep.lua` identical over 3 to 4 M steps on four checkpoints, Direct3D, DirectDraw and DirectMusic among them; six planted bugs in the new code are all caught by `tests/FastTests.lua`, which has two new programs for a segment limit in the middle of a page; both video cards cold-boot to the desktop.

## Update (2026-12-22, guest time follows real time)
- **The guest's clock ran at the speed of the host.** One PIT count was a fixed number of instructions (1 in the Roblox shell, 2 in `win98_run`), so a host at 2.5 M instructions/s gave Windows a clock twice too fast, and headless at 6 M/s it was 2.7 times. Everything Windows times was short: double-clicks, menu delays, time-outs, the tray clock. Programs also got fewer instructions per second of their own time than the host really ran.
- **`core/Pacer.lua`** measures the instructions the host runs (halted steps, which cost nothing, do not count) and sets `Machine.timerDivisor` four times a second, from 1 to 16 in quarters. The shell stops a frame early once the guest has caught up, so an idle guest no longer runs ahead either. A host too slow for 1.2 M/s gives a slow clock, not a starved one.
- **`Machine.run` takes fractional divisors**, rounding a halted CPU's leap to whole steps. `Machine.clock` (guest time in PIT counts) replaces "instructions over divisor" for the gameport, whose axis timers would have jumped when the divisor changed.
- **Measured:** a simulated Studio boot (half this PC's headless speed) holds 92-98% of real time instead of 141-252%, and reaches the taskbar within 10 s of the old time (110 s), although the CD's boot menu now waits its real seconds. In Studio Play the desktop with all icons is up in under 2 min, the clock stays at 90-107% of real time from second 45 on, and the Start menu opens.
- **DirectMusic is still silent at real-time speed.** Its test page, started with `--timer-div auto`, gets about 5 M instructions a second and that is not enough. Once it plays (started with 14), its tune goes on at real-time speed to the end.
- **Checked:** the machine without the pacer is step for step the old one over 60 M steps from four checkpoints (a reset, Direct3D, the desktop, MIDI); lockstep is identical on ten; planted bugs in the pacer and in the clock are caught by `tests/PacerTests.lua`.

## Update (2026-12-22, Windows' own programs)
- **Two dozen programs and dialogs that had never been tried** were started from Start > Run, each from the same checkpoint. None crashed or hung. Add/Remove Programs then installed all Accessories and System Tools from the CD, restarted Windows, and the new programs run: the games, DriveSpace 3 (compressing a floppy from start to end), System Monitor, and Backup up to its question about backup devices. The steps are long, not stuck: searching the installed components takes 1 G steps (16-bit code reading INF files), unpacking the files about 7 G.
- **Add New Hardware** searches to the end and finds an "Ad Lib Compatible (OPL2)" and an "MPU-401 Compatible": Windows finds the MIDI port at 330h by itself.
- **8-bit `DIV` and `IDIV` left the flags alone.** Intel calls them undefined, but only a Cyrix keeps them, and programs use that to tell the two apart: `KERNEL32.DLL` and NetMeeting's `NAC.DLL` hold the code (`SAHF`, 5 / 2, `LAHF`, compare with 2). They now set OF, SF, ZF, AF and PF and clear CF.
- **System Information said "GenuineIntel Cx486SLC/DLC(tm)"** on the installed disk. That is a registry value from before the emulator had CPUID, not today's CPU: opening the General page of System Properties once writes "Pentium(r) Processor", with the old core as well.
- **Sound Blaster 16 tone controls.** Mixer registers 44h-47h were stored and ignored. `Sb16.mixdown` now applies them as shelving filters, -14 to +14 dB below 350 Hz and above 3.5 kHz (Creative does not document the corners). The Bass and Treble sliders in Volume Control's Advanced dialog change a recording of TADA.WAV by +1.8 dB and -1.7 dB at one notch each, and leave the middle within 0.1 dB.
- **`win98_run --keys`:** `{WAIT:N}` waits N key gaps without a key. Windows 98 leaves a program in the background if a key was pressed while it started, so `{SHIFT}` as a pause made programs miss their keys. F1-F12, HOME, END, PGUP, PGDN and INS work, and an unknown name is an error instead of nothing.
- **Tried and dropped:** skipping a segment load when the register already holds that descriptor: 2% at most on CAB unpacking, nothing elsewhere.
- **Checked:** new tests for the flags (they fail with the old `DIV`) and the tone controls; `tools/lockstep.lua` identical over 2.5 M steps on ten checkpoints; a cold boot reaches the desktop.

## Update (2026-12-22, a second hard disk, FAT32 and MS-DOS mode with the FPU)
- **Disk tools that had never run to the end:** ScanDisk's Thorough test reads all 65,482 clusters without an error. Backup writes three files to `C:\MyBackup.qic`, compressed, and its own comparison agrees. Files copied to an empty DMF floppy and to a DriveSpace floppy (`drvspace /mount a:` first) compare equal.
- **System File Checker** goes through all system files and flags two, `USER.EXE` and `SETUPX.DLL`. Both are false alarms: Setup writes the owner's name into the first, and the second is byte for byte the one on the CD. Compared on the host, 2,609 installed files are identical to the CD's and 13 of the same size are not: `USER.EXE`, `SETVER.EXE` (its version table), six `DESKTOP.INI`, and five old 16-bit DLLs in nothing but the two bytes of the Windows version they expect.
- **The FAT32 converter wants more than 512 MB**, so it needed a second disk (`win98_run --hdd2 PATH`, `--hdd2-out PATH` saves it). That found three bugs:
  - **The converter hung in MS-DOS mode.** Its first x87 instruction (`FNINIT`) raised #NM for ever, because CR0.TS was set and the BIOS answers INT 7 with a bare IRET. Windows' own exit code clears TS, but a kernel thread that wakes up later in the exit (which takes about half a million instructions) sets it again. It is a matter of timing, not of the second disk: 4 of 10 exits with other timer speeds ended with TS set, one of them with a single disk. Any DOS program with x87 code could hang like this. `Cpu.interrupt` now clears TS and repeats the instruction if real mode raises #NM for TS and the handler is nothing but an IRET, the one case that can only hang.
  - **The BIOS could not reach the end of a disk over 504 MB.** SeaBIOS asks CMOS 39h how to translate a disk's geometry, and RVPC left it at "not at all". `core/Machine.lua` now sets it to LBA for disks with more than 1024 cylinders, as QEMU does, unless their partition was made with 16 heads: today's 512 MB disks keep their layout.
  - **Windows read the wrong sector of the second disk** and then waited 32 s for each BIOS request to it, with its logo on the screen. Its driver announces 32 heads by writing BFh to 176h, whose bit 4 selects the absent slave, then writes the next read's sector and count, and selects the master last. Both drives of a cable take register writes, but `Ide.out8` dropped them while an absent drive was selected.
- **Result:** `D:` (600 MB) shows up without a warning, the CD moves to `E:`, the converter runs through all ten steps, and Windows comes back, defragments the new FAT32 drive and reports "The conversion was successful" (`docs/images/win98-fat32.png`). All 545 files on it are unchanged, both right after the conversion and after the defragmentation.
- **Not worth doing:** a table by port instead of the if-chain in `core/Machine.lua`. Windows does 420 to 830 port accesses per million instructions, 0.3% of the time at most.
- **Checked:** each fix has a test that fails without it; `tools/lockstep.lua` is identical over 2.5 M steps on ten checkpoints; Setup partitions, formats and scans a blank 512 MB disk with the new translation and goes on to its wizard; an installed disk moved to 32 heads cold-boots to the desktop.

## Update (2026-12-22, a second CD-ROM drive)
- **New in `win98_run`:** `--iso2 PATH` adds a CD-ROM drive as the slave on the secondary channel, `--insert-cd2 PATH` changes its disc.
- **Verified in Windows 98:** with an audio CD in the first drive and the Windows CD in the second, they are `D:` and `E:`, and the file system stays 32-bit; with a second hard disk as well, `C:` to `F:` are all in use. Five CAB files (7.2 MB) copied from `F:` to `D:`, two drives on one cable, equal the CD's byte for byte. An audio CD put into the second drive starts CD Player on `E:` and plays to its end.
- **A missing master looked like a drive.** With a CD-ROM alone on the secondary cable, the master's status read 00h, the answer a master gives for a missing slave. Windows' driver sent it an IDENTIFY and read the status 25,000 times before giving up. Nothing answers for a missing master, but the host's pull-down on DD7 keeps BSY clear, so it now reads 7Fh and the driver goes straight to the CD-ROM (117 reads of the alternate status in the whole boot instead of 25,118). FFh is no good: SeaBIOS waits for BSY to clear and starts some 200 M steps later.
- The first start with a new drive shows the logo for about 50 M steps longer, with the old core too, because Windows installs it. The next start is as fast as with one CD.
- **Checkpoints with a swapped floppy.** If a machine keeps several disk images of the same size and the guest has another one in the drive than at the start, `Snapshot.capture` stored the difference between the two, and `apply` wrote it into the first image. A buffer that the fresh machine shares between two fields is now stored whole where the running one no longer shares it.
- **Not worth doing:** a faster BitBLT engine. Scrolling WordPad, Notepad and Explorer and opening Paint spends 12 to 51 ms in `core/CirrusBlt.lua` out of 23 to 38 s, 0.2% at most, CPU-to-screen data included.
- **Checked:** both fixes have a test that fails without them; Windows cold-boots with one CD drive on the second cable and with a hard disk next to it, and restarts to the desktop.

## Update (2026-12-22, the Cirrus video window)
- **Why:** the Windows CD's Indeo 4 and 5 clips stay black in Windows Media Player. The search for the reason showed that DirectDraw overlays never worked: the GD5446 has a hardware video window that Windows' driver offers to DirectDraw programs as an overlay, but RVPC had none of its registers: CR3E read FFh, "overlay in use", and the video aperture 12 MiB into the frame buffer dropped every write.
- **New, `core/CirrusVideo.lua`:** CR31-CR3F and CR58-CR5E place, zoom and enable the window; YUV 4:2:2, AccuPak, 8-bit palette, RGB 5:5:5 and 5:6:5; blending in five levels or repeated lines; all three colour keys and the chroma key; brightness; the second buffer. `core/Cirrus.lua` maps the two byte-swapping apertures and the video aperture with its planar YUV and RGB decimation modes. Written from the CL-GD5446 Technical Reference Manual (1996). Not modelled: the V-Port and AccuPak's error diffusion.
- **The manual disagrees with itself** about YUV 4:2:2: section 9.5.6 says YUYV, figure 9-11 U Y0 V Y1. Windows' driver only offers UYVY, and the MPEG clip has the right colours that way.
- **Verified in Windows 98 (800x600, 16 bpp):** the MPEG clip shows YUV and the Barney AVI RGB, both flipping between three buffers. Opening the File menu over the video turns on the 16-bit colour key, and the menu covers the picture. Moving the player moves the window. Alt+Enter zooms 320x240 to 800x600.
- **Cost:** 9 ms to draw 320x240, 45 ms for a blended full screen, only when the video changes. With the window off, one comparison per write to video memory.
- **Indeo 4 and 5 stay black in Windows Media Player, and the card does not seem to be the reason.** Their decoder asks for a `CLPL` surface, a format whose first dwords are the addresses of the Y, U and V planes. The driver accepts it and returns a plain pointer into the video aperture. No DLL, driver or VxD on the disk but Indeo itself and that driver mentions `CLPL`, and the driver's lock routine does not write the addresses, so the decoder reads zeros and gives up on the first frame. The decoder itself is fine: `mplayer /play mcmi5.avi` plays the Indeo 5 clip without DirectDraw. That player has no decoder for Indeo 4.
- **Checked:** 7 new test cases in `tests/CirrusTests.lua`; checkpoints from before the change still load; Windows cold-boots to the desktop as before.

## Update (2026-12-22, a faster video window, and video in Studio)
- **Drawing the video window is 3 to 5 times faster:** 320x240 YUV 8.3 -> 1.8 ms, with a colour key 10.6 -> 3.2 ms, 800x600 blended 40 -> 12 ms, with repeated lines 26 -> 5.4 ms (headless). Half of it is `--!native`, which `core/CirrusVideo.lua` lacked. The rest: red and blue of a YUV pixel come from tables, a source line that moves from "below" to "above" is not decoded again, a screen line that shows the same mix as the one before is not scaled again, and the source columns are worked out once per drawing.
- **Graphics that the video hides are not drawn** (`Cirrus.videoCovers`): with no key on, a new video frame no longer converts the desktop under it first.
- **The picture is the same:** old and new code agree on every pixel of 9,000 random windows (all formats, keys, zooms, 8, 16 and 24 bpp, partial redraws).
- **Studio Play:** the Barney AVI plays in its window, the View menu covers it, and Full Screen zooms it to 800x600. The shell spends 0.4 ms per frame on the screen at most, in samples taken while it plays in the window, so what limits the frame rate is decoding, at some 2 M instructions a second.
- **"Cannot play back the audio stream: no audio hardware is available"** came up in Studio and looked like a bug of the sound card there. It is not: the clip was opened while the Welcome program was starting, which plays 30 s of music, and Windows' SB16 driver lets one program at a time use the card. Headless does the same when the clip is opened that early, and Studio plays it once Welcome is done.
- **Studio and Lune run the same machine:** a cold boot with a fixed timer divisor, keys included, has the same registers, clock and RAM after every 20 M of 700 M steps in both.
- **Checked:** two new tests, one for blended and repeated lines and partial redraws, one for hidden graphics; Windows cold-boots to the desktop and plays the clip at four different clock speeds.

## Update (2026-12-22, Doom, EMM386, and what limits the speed in Studio)
- **First real DOS game:** the Doom 1.9 shareware unpacks from a CD (`win98_run --insert-cd`) and runs in an MS-DOS Prompt and in MS-DOS mode. It found two bugs.
  - **Its sound effects looped as noise in the MS-DOS Prompt.** 1 of about 86 blocks of its DMA buffer was new. The card's interrupt line stays up until the driver reads 22Eh, so on a real card a block that ends before that makes no new edge at the 8259. `core/Sb16.lua` requested an interrupt for each block. When Doom was late, the extra one arrived after its acknowledge: Windows' Sound Blaster VxD read "nothing pending" from mixer register 82h, declined it, and VPICD, which masks an IRQ until somebody ends it, left IRQ5 masked. The 8-bit, 16-bit and MIDI interrupts share the line, and it only rises when none of them waits. 86% of the blocks are new now, the rest is silence.
  - **EMM386 stopped the boot with "error #c3".** It leaves the gate of INT 12h all zeros and waits for the #GP. `Cpu.pmInterrupt` looked at the present bit first and raised #NP; the order is type, privilege, present. `core/Fast.lua` passes such gates to it.
- **With EMM386** `mem` shows 31 MB of expanded memory, Doom runs (DOS/4GW switches through VCPI), and Windows starts to its desktop.
- **Doom's speed:** 38 frames in 48 M instructions at the default view size. It patches the loop that draws its columns for each column; decoding that again takes 1.7% of the time.
- **Studio's speed, measured again:** the frame loop is not the limit, it gives the machine 30 of every 33 ms. The same 60 M steps of the Direct3D checkpoint run at 2.4 M/s in Studio, on its server and on its client, and at about 3 M/s under Lune on the same busy PC. Roblox compiles `--!native` scripts for servers and Android clients only, but that is not the difference: `core/Fast.lua` runs equally fast under Lune with and without it. Steps per `run()` call (500 in the shell, 5000 in the test place) matter by 5-15%.
- **Freezes of 0.4 to 2 s in Studio Play** came from the test PC, which was nearly out of memory: they go on while the emulator is paused.
- **Checked:** a new test for each bug, both fail without the fix; the seven Sound Blaster test programs record the same WAV files as before; `tools/lockstep.lua` identical over 2.5 M steps on eleven checkpoints.

## Update (2026-12-22, four more DOS games)
- **Tried:** the shareware versions of Wolfenstein 3D 1.4, Commander Keen 4, Duke Nukem 3D 1.3D and Quake 1.06, from a CD in an MS-DOS Prompt and, except for Duke, in MS-DOS mode. Three bugs came out.
  - **Wolfenstein 3D and Keen 4 hung on a black screen.** Both read input status 1 (3DAh) until they see "blank, no retrace" 5 and up to 11 times in a row, the lines between the picture and the retrace. `core/Vga.lua` answered from a fixed cycle of five reads in which a blank read never followed another. A retrace is now preceded by 17 such reads, and it comes 70 times a second of guest time, or 60 in the 480-line modes, instead of every fifth read: programs that count retraces run at the right speed. A program that comes late gets its retrace at once instead of waiting for the next one, so slow ones lose nothing. A cold boot takes as long as before (107 and 108 s for 460 M steps).
  - **CWSDPMI, Quake's DOS extender, died with a #GP in MS-DOS mode.** It starts its client with a far JMP to a TSS whose segments are in the LDT that the TSS names. `Cpu.taskSwitch` did not load LDTR. It also left CR0.TS clear, took a TSS with the VM bit for a protected-mode task, saved NT set on IRET, dropped the error code of an exception that goes through a task gate and saved the EIP after the faulting instruction for it, and loaded CR3 with paging off. All of that is as on an Intel CPU now. In an MS-DOS Prompt Windows is the DPMI host, so Quake ran there before.
  - **Quake at 800x600 showed the wrong part of video memory.** It flips between three pages with INT 10h/4F07h. `clext_set_displaystart` in SeaBIOS takes bits 16-19 of the start address from bits 8-11, so any page past 256 KB comes out wrong. `Machine.fixCirrusPageStart` corrects the code in the image when it is loaded, like `syncVgaMode` before it. Windows' own driver does not use the BIOS for this.
- **Duke Nukem 3D stops drawing at its menu, and that is the speed.** It runs all missed game tics before it draws a frame. At 2.4 M instructions per second of guest time it never catches up; with `--timer-div 16` (19 M) the demo, the menus and a new game work.
- **Test keys:** games that poll the keyboard miss a key that `win98_run --keys` presses and releases at once. `{HOLD+ENTER}{WAIT:1}{UP+ENTER}` works.
- **Checked:** new tests for the retrace, the task switch and the page start, which fail without the fixes; `tools/lockstep.lua` identical over 2.5 M steps on fifteen checkpoints, among them Wolfenstein, Keen and Quake; Windows cold-boots to the desktop on the Cirrus and the Bochs card.

## Update (2026-12-22, instructions across two pages, ports in a DOS box)
- **An instruction that starts on one page and ends on the next always went to the interpreter.** That is rare, unless a program's inner loop has one: in Duke Nukem 3D the `MOV EAX, 200` at 82BA3FFDh was 2.8% of all instructions and took about a fifth of the time while it loads a level. `core/Fast.lua` now decodes it from a copy of both parts, because the second page can be anywhere in RAM. Each time it runs, the second page is translated again and up to eight bytes there are compared, so moving the page or writing to it needs no other bookkeeping; with more than eight bytes there it is decoded each time. If the CPU has no translation for the second page, the interpreter fetches from it, page fault included.
- **IN and OUT in V86 mode, and in ring 3 above IOPL,** went there too, although Windows opens many ports to a DOS box. The cache now asks the TSS's I/O permission bitmap itself and leaves only the refused ones, which raise #GP, to the interpreter.
- **Speed** (12 M steps, best of 3 to 5, old and new interleaved): Duke loading a level 2.13 -> 1.75 s, Duke at its start 2.80 -> 2.71 s, Keen 4 3.44 -> 3.30 s, Wolfenstein 3D 2.80 -> 2.75 s; Quake, Internet Explorer and the idle desktop as before. The interpreter's share in Duke fell from 2.83% to 0.02% of the instructions.
- **Checked:** four new tests, which fail without the change; 600 long random paged programs; `tools/lockstep.lua` identical over 2.5 M steps on sixteen checkpoints; a cold boot to the desktop on the Cirrus ends after 460 M steps at the same instruction, with the same sound and the same picture as before.

## Update (2026-12-22, upper memory, DOS CD-ROM and five more DOS programs)
- **Upper memory works.** Earlier notes said `mem` shows 0K of it: the test's `CONFIG.SYS` had no `DOS=UMB`. With `DOS=HIGH,UMB`, `EMM386 RAM` gives 51 KB next to the EMS page frame and `EMM386 NOEMS` 114 KB; `DEVICEHIGH` and `LH` load `ANSI.SYS` and `DOSKEY` there. Windows starts to its desktop with `NOEMS`.
- **A CD-ROM drive in MS-DOS mode:** `OAKCDROM.SYS` from the boot floppy in the Windows CD, with `MSCDEX`, reads the disc in `D:`. A 366 KB file copied from it compares equal (`fc /b`).
- **Tried:** Epic Pinball 2.1, Jazz Jackrabbit 1.3, One Must Fall 2097 and Tyrian 2.1 (shareware versions) in an MS-DOS Prompt, and Future Crew's Second Reality in MS-DOS mode under EMM386, which it needs for its music. All of them run, with no bug in the emulated hardware. Pinball's and Jazz's sound was checked in MS-DOS mode.
- **Second Reality** plays all its parts to the credits. At 2.4 M instructions per second of guest time the names over the landscape at its start are garbled: the demo draws them for the place where the picture will have scrolled to by then, and is late. With `--timer-div 16` they are right.
- **Instructions in the last 15 bytes of a segment always went to the interpreter,** because one that sticks out of its segment has to fault, and decoded instructions are shared by all segments that map their page. 16-bit programs have code there: a loop in Jazz ends on the last byte of its segment. `miss()` in `core/Fast.lua` now compares the instruction's length with the segment's end each time and leaves only those that stick out.
- **Speed** (12 M steps, best of 3, old and new interleaved): Jazz in a DOS box 4.36 -> 4.24 s; Jazz in MS-DOS mode, One Must Fall, Tyrian and Duke Nukem 3D within 2% either way. A cold boot takes as long as before (107 s for 460 M steps).
- **Checked:** two new tests, which fail without the change; `tools/lockstep.lua` identical over 2.5 M steps on 24 checkpoints, eight of them from the new programs; a cold boot to the desktop on the Cirrus ends at the same instruction, with the same 29 screenshots as before.

## Update (2026-12-24, both disks in Studio Play)
- **Cirrus disk:** the desktop is up 110 s after Play (0.25G steps), and the Start key opens the menu.
- **Bochs disk, guest time measured for the first time:** 75-112% of real time in the first 35 seconds, then 100% on average up to the desktop; of 66 samples, one every 5 s, two were outside 90-110% (82% and 114%). The desktop with the Welcome window is there after 6 minutes (0.99G steps), including the time the two clock dialogs waited for Enter.
- **A black screen with a cursor after about a quarter of an hour is not a hang.** Windows turns the monitor off when it is left alone, and that shows as an empty text screen. The same happens headless (`--timer-div 1`, about 14 minutes of guest time), and a key brings the desktop back. The address in the status line, `00E8:6A2A`, is the BIOS's "CPU idle" call, where an idle Windows halts.

## Update (2026-12-26, task gates)
- **A far CALL or JMP may name a task gate**, not only a TSS. `Cpu.farCall` follows the gate to its TSS and switches; before, it raised #GP.
- **The checks before the switch are the CPU's:** the DPL of the gate (or of the TSS when it is named directly) against CPL and RPL gives #GP, as do a busy TSS, a selector in the LDT and one that is no TSS; a TSS that is not present gives #NP. The error code names the selector at fault, and the old task is still current, with EIP at the CALL or JMP.
- **Checked:** `task_gate_far_transfer` and `task_switch_far_faults` in `tests/SystemTests.lua`; `tools/lockstep.lua` identical over 2.5 M steps on four checkpoints.

## Update (2026-12-26, micro-ops)
- **The common instructions no longer cost a function call.** `core/Fast.lua` ran every decoded instruction as a closure of its own. Measured in Luau's native code, on a synthetic program: 51-62 ns per instruction that way, 36-53 ns with the closures grouped in blocks, 26-35 ns when each returns its successor, and 11 ns when one loop runs packed instructions with the CPU's state in locals. So `encode` now also packs an instruction into 16 bytes, and `run` executes those itself: MOV, MOVZX/MOVSX, LEA, the ALU group, TEST, INC/DEC, shifts by a constant, PUSH, POP, LEAVE, Jcc, and near JMP, CALL and RET.
- **The closures stay, and define what an instruction does.** The loop checks everything first (data TLB, segment limits, the CS limit, flags it can tell) and leaves an instruction it cannot finish to its closure before anything has changed.
- **Segment register loads** write the CPU's fields by constant names; a computed name takes a slower path in Luau, six times per load.
- **Result** (6 M steps, best of 2, old and new interleaved on a busy PC):

| Workload | Before | After | |
| --- | --- | --- | --- |
| Internet Explorer starting | 1.12 s | 0.64 s | 1.75x |
| CAB unpacking (16-bit protected mode) | 1.25 s | 0.78 s | 1.6x |
| Desktop after a cold boot | 0.89 s | 0.57 s | 1.56x |
| MS-DOS mode, `exit` to Windows | 0.95 s | 0.66 s | 1.44x |
| Windows' kernel starting | 1.66 s | 1.18 s | 1.41x |
| 3D Pipes | 1.68 s | 1.19 s | 1.41x |
| MS-DOS Prompt | 0.60 s | 0.47 s | 1.28x |
| Direct3D cube (mostly MMX) | 1.44 s | 1.31 s | 1.1x |
| Cold boot, 460 M steps (Cirrus disk) | 94.7 s | 64.4 s | 1.47x |

- **Checked:** `tools/lockstep.lua` identical over 2.5 M steps on eleven checkpoints; 12,000 random programs in ring 0, ring 3, 16-bit protected and V86 mode; the cold boot ends at the same instruction with the same log as before.
- **A trap for benchmarks:** the old checkpoint `pr9` starts with 3.6 billion timer counts the Sound Blaster has yet to process, which take 2.4 s. Run a checkpoint for a few million steps and save it again before timing it.
