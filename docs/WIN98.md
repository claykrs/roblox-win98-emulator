# Windows 98 SE target

## Why 98 SE

- Last widely used DOS-based Windows; huge software library.
- Real TCP/IP, IE, Outlook Express, DOS boxes, USB/ACPI-era drivers.
- Still small enough for a 486/Pentium-class machine.

## What Win98 needs from the PC

- 386 enhanced mode: paging, V86, 32-bit protected mode.
- VxD / 32-bit driver model (VMM, IOS, VDD, sound, disk).
- IDE/ATAPI CD-ROM and HDD, MBR/partition support.
- VGA/SVGA modes, PS/2 mouse.
- PIT/PIC/DMA/RTC, A20.
- 32-64 MB RAM; x87 FPU.
- ACPI not required for the first boot; PnP/PCI later.

## Current status

Done: Windows 98 SE installs, cold-boots to the desktop (under 5 min headless, under 7
min in Studio Play) and runs Explorer, the PS/2 mouse, the PCI VGA and PIIX IDE
drivers, Sound Blaster 16 WAV and MIDI (OPL3) playback with working volume controls, Sound Blaster sound from DOS programs, MS-DOS mode and back, the PC speaker, data and audio CDs with eject, and the NE2000 network (DHCP lease,
`ping`, Internet Explorer over HTTP from the virtual ISP), COM1 and LPT1
from an MS-DOS Prompt, modem detection on COM1, printing from Windows
applications, DirectX 6 (DirectDraw, Direct3D in software, DirectSound, DirectInput) and MPEG and AVI video in a hardware overlay on the Cirrus card, a joystick on the gameport, floppies of every 3.5-inch
format, a Pentium MMX processor, a second hard disk and CD-ROM drive, FAT32, ScanDisk and Disk Defragmenter. See the README
status table; the sections below are the bring-up history.

## Bring-up history

SeaBIOS boots the Win98 SE CD (El Torito, 1.44M floppy emulation) to the
"Microsoft Windows 98 CD-ROM Startup Menu". With `2` (Boot from CD-ROM)
answered, the CD's DOS startup image loads and the OTI-91X ATAPI CD driver
reports `Number of drives : 1`.

The **stock** image now also works: the RTC periodic IRQ8 model (`41c1608`)
lets SeaBIOS's `INT 15h/AH=86h` waits expire, so the AIC ASPI drivers finish
and MSCDEX/OEMSETUP start. Both the stock ISO and the IDE-only
`media/win98se-ide.iso` reach **Windows 98 Setup**, complete formatting, and
run the CAB copy deep into protected mode.

Resolved this pass (2026-11-13):

- **CMPS/SCAS flag width** (`63caa8b`): `stringOp` passed its raw byte-count
  width (2/4) to `doALU`, which silently fell through to 8-bit flags — every
  CMPSW/CMPSD/SCASW judged a 16/32-bit compare by the low byte only. SETUP's
  `repz cmpsw` walk of the BIOS device-header chain therefore matched
  `"COMM    "` against `"COM1    "` (differs at word 1, low byte equal), the
  kernel initialized the file's SFT entry as the COM1 character device, and
  the 9280-byte write took the cooked device path — byte-at-a-time device
  requests stopped at a stray Ctrl-Z and "succeeded" with AX=1820. Setup read
  the short write as disk-full. This was the whole "temporary directory"
  error; the FAT allocation path at FF39:CC8A was never at fault.
- **Undefined opcodes deliver #UD in protected mode** (`7185937`): SETUP
  deliberately executes `0F FF` after registering a #UD handler via
  INT 31h AX=0203 BL=06 to test exception delivery; the core now raises
  fault 6 through the IDT when PE=1 (real mode keeps the loud error).

Resolved 2026-11-16 (SETUP now reaches its graphical "Welcome to Windows 98
Setup" screen):

- **Far transfer to a not-present descriptor delivers #NP** (`2cd07d8`): SETUP's
  DOS extender marks LDT code selector 046F not-present on purpose and loads
  it from its #NP handler; the core aborted instead of raising vector 11.
- **Repeated 66/67 prefixes are idempotent** (`d879107`): a doubled address-size
  prefix toggled back to 16-bit, so the blitter's `67 67 2E FF A0 disp32` jump
  table jumped to garbage and a glyph loop ran 1536 characters past its segment.
- **8254 read-back command** (`dacd2ba`): channel select is bits 1-3 and a clear
  bit 4 latches a status byte returned before the count. SETUP's CPU benchmark
  (segment 0597:0150, five IDIVs timed on PIT channel 2 with `0xC8`) read
  garbage.
- **Guest CPU speed vs the PIT**: with one PIT tick per instruction the
  benchmark measures ~43 MHz (about 6 ticks per five-IDIV pass) and SETUP stops
  with "requires a computer with a 66MHz or faster processor". Hosts running
  SETUP set `machine.timerDivisor = 2` (instructions per PIT/RTC tick; default 1);
  `tools/probe_win98_cab.lua` and `tools/stage_win98.lua` callers should do
  the same. Do not raise it far: SeaBIOS busy-waits on the PIT and a large
  divisor stalls them (64 hung the boot).

State: the CAB copy completes, SETUP leaves the ScanDisk/"Setup initializes"
text phase around 287M steps, switches to VGA 640x480 and shows the Welcome
dialog by ~600M steps with `timerDivisor = 2`. IDE/PIO, INT 13, ATAPI, FAT16
and HIMEM/UMB are otherwise healthy.

Everything below it is green:

- IDE primary master HDD + primary slave CD is the installer path.
- ATA PIO writes, dirty-sector tracking and HDD image write-back are in place.
- ATAPI READ(10/12/16), TOC, capacity, sense, DEVICE RESET, task-file
  signature and packet-phase interrupt reason/byte count are implemented.
- The 82077 FDC boots `media/freedos-boot.img` from A: through DMA2/IRQ6.
- VGA text 3, planar 12h (write modes 0-3, latches, palette banking), linear
  13h and VBE/DISPI SVGA modes work.
- IDE is validated on a 512 MiB image at high LBAs with PIO and multi-PRDT
  BMIDE, including clean out-of-range aborts.
- A paging TLB now backs protected-mode translation (see "Performance").
- NE2000 plus the virtual ISP cover DHCP, DNS, TCP and a small HTTP server.
- x87 context save/restore, TS/EM lazy switching and deferred #MF delivery.

## Staging a Win98 SE install run

Windows media is **not** committed. Supply it locally:

1. **ISO.** Download a bootable Windows 98 SE ISO into `media/win98se.iso`.
   The image used for bring-up was
   `https://archive.org/download/windows-98-second-edition_202407/Windows%2098%20Second%20Edition.iso`
   (655,591,424 bytes, the OEM "fully bootable" disc - retail SE ISOs are not
   El Torito bootable and will not reach the startup menu).
2. **Verify + stage.**
   ```
   lune run tools/stage_win98.lua
   ```
   checks: 655 MB size, ISO9660 PVD in sector 16, El Torito boot record in
   sector 17 ("EL TORITO SPECIFICATION"), the boot catalog (this image uses a
   legacy validation-entry header `0x01` with the standard AA55 key - accepted
   like SeaBIOS accepts it), a 1.44M floppy-emulation boot entry, the `WIN98`
   folder and `SETUP.EXE` in the ISO root, and writes a zeroed 512 MiB
   `media/win98-hdd.img` when missing (`--hdd-mib` to change the size).
3. **Run.**
   ```
   lune run tools/harness.lua 200
   ```
   The harness prefers `media/win98se.iso` as the CD and
   `media/win98-hdd.img` as the HDD, boots SeaBIOS, answers the SeaBIOS boot
   menu with `1` and the Microsoft CD-ROM startup menu with `2` (its countdown
   path mis-executes into a data blob at `0000:7C00` otherwise), and persists
   HDD writes back to `media/win98-hdd.img` after the run.

## Triage guide

- **SeaBIOS output appears but no Microsoft menu:** the El Torito image did
  not boot - re-run `tools/stage_win98.lua` and check the boot entry line.
- **Menu shows and counts down, then a `bad FF /7` fault:** the harness did
  not answer the menu; the countdown path executes into the AIC ASPI data blob
  loaded at `0000:7C00`. Fixed by the harness `Boot from CD-ROM` injection.
- **"No drives found, aborting installation":** two emulator bugs, both
  fixed. (1, `ed95334`) The driver's ATA/ATAPI discrimination (resident
  subcommand `AH=23h`, seg0:7D29) issues IDENTIFY DEVICE and requires
  `ABRT` with the ATAPI signature `EB/14` left in `1F5/1F4`; the aborted
  command now preserves it. (2) The registration loop (init segment
  `0B5B/0B5F:0780`, 8 drive slots, drive count at `cs:03F0`) runs every
  empty channel through the same detect: its `AH=0` handler (seg0:6ECF)
  polls status for `50` or the `EB/14` signature, and the slot also has to
  pass a write-55/read-55 scratch test on `1F4`. With no drive attached the
  task file must float `0xFF` - the old model answered `0x00` before the
  first command and `DRDY|ERR/ABRT` after, and the empty secondary slave
  (kind cdrom, signature still armed) answered the `EB/14` signature like a
  live CD, so the driver probed phantom ATAPI devices on the empty channels
  and could miss the count. Empty positions now float the bus on every read
  and swallow every task-file write, so only the real CD is detected and
  the probe finishes several million steps sooner.
- **"PCI bus scan complete." then a halt at `F000:B757`:** fixed in
  `41c1608`. SeaBIOS's `INT 15h/AH=86h` uses the MC146818 periodic interrupt;
  the CMOS now exposes status A/B/C, sets PF and raises IRQ8 while PIE is
  enabled. The stock ISO proceeds to MSCDEX/Setup.
- **Formatting/CAB copy:** fixed in `63caa8b` (CMPS/SCAS flag width, see
  above). The CAB copy had left `GDI.EXE` empty and reported a short write.
- **Cold boot after partition restart:** fixed in `c5be06b`. `Ide.softReset`/
  SRST clears the stale OAKCDROM probe ERR and reloads signatures; Machine
  resets both IDE channels on an INT 19 attempt or a return to `F000:FFF0`.
  A fresh blank HDD now reports `BDA 0x475=1` and reaches Setup Welcome.
- **IDE-only image reaches Setup:** MSCDEX prints `Drive D: = Driver OEMCD001
  unit 0`, FINDCD/OEMSETUP run, and Setup reaches Welcome/disk configuration.
  No protected-mode fault has been observed yet.
- **Warm reset loop:** the startup menu reboots the machine after the CD
  driver fails; each cycle looks like the menu appearing again. This is
  guest-side control flow, not an emulator crash.

## Performance

- Paging TLB (commit `3957100`): full page-table walk on first touch of a
  linear page, then cached per entry with U/S + R/W rechecked per access so
  `#PF` error codes stay byte-identical. CR3 reload and CR0.PG transitions
  flush via a 7-bit epoch (O(1)); INVLPG drops one entry; CPU stores into
  tracked page-directory/table frames invalidate the slots that map through
  them; the walker's own accessed/dirty writeback deliberately bypasses that
  watcher.
- Benchmarks (same machine, same workload): FreeDOS 24M-step boot 36.1 s
  before vs 36.8 s after (paging off there - no regression). The Win98 CD
  boot before the TLB ran 16M steps in 26.8 s with paging never enabled, so
  the TLB's win will only show once VMM paging starts; measure it with the
  per-run wall time of the first SETUP phases.

## Install flow

1. SeaBIOS boots the 98 SE CD; the Microsoft menu is answered with 2.
2. The IDE-only boot image loads HIMEM + OAKCDROM, MSCDEX assigns D:, and
   OEMSETUP starts. (The stock image's AIC/BT ASPI drivers are skipped.)
3. Partition and format the virtual HDD (FAT16/32).
4. Copy CAB files, reboot into the GUI setup.
5. First boot to the desktop; Windows installs the VGA, mouse, sound and network drivers.

## Known limits

- One program at a time can play sound: Windows' SB16 driver opens the card once. The
  Welcome window plays music for half a minute after it appears, and a video opened
  meanwhile fails with "no audio hardware is available". Close Welcome or wait.
- No ACPI: Windows 98 runs as Standard PC (SMBIOS 2.4 and APM 1.2 are present).
- The stock driver for the default Bochs PCI VGA offers 640×480 in 16 colours.
  For more, run with the Cirrus card (`tools/win98_run.lua --video cirrus`,
  needs `roms/vgabios-cirrus.bin` from QEMU's pc-bios): on the first boot
  Windows installs "Cirrus Logic 5446 PCI" from the CD, then Display
  Properties → Settings offers larger screen areas and High Color; 800×600
  High Color, 1024×768 and 1280×1024 High Color are verified (answer Windows' "keep this
  setting?" prompt within 15 seconds or it reverts). A checkpoint taken on one card does not resume on the
  other; cold-boot (`--reset-after-load 1`) when switching.
- IE's first run starts the MSN / Internet Connection Wizard; mark it done
  with `HKCU\Software\Microsoft\Internet Connection Wizard` `Completed` =
  `01 00 00 00` (a `regedit /s` file) and IE goes straight to the page.

## Non-goals for the first 98 boot

- USB, AGP, 3D, printing, networking before the desktop.
- Cycle accuracy.
