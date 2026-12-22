# RVPC architecture

## Machine

A 486/Pentium-class PC, not a Windows-specific host.

```
CPU (Pentium MMX)
  | 32-bit address bus
Memory (32–64 MB) + ROM (SeaBIOS)
  | ISA/PCI bus
Chipset: 8259 PIC x2, 8254 PIT, 8237 DMA, CMOS/RTC, A20, PCI config
Devices: VGA, IDE, ATAPI CD, PS/2, UART, LPT, gameport, SB16, NE2000
```

Physical memory is a flat byte buffer up to the configured size. The first
1 MiB follows the PC map; A0000–AFFFF routes to the VGA aperture; B8000–BFFFF
is colour text RAM; C0000–DFFFF is option-ROM shadow RAM; E0000–EFFFF is BIOS
extension RAM; F0000–FFFFF is a writable shadow of the BIOS image's last 64 KiB.
The i440FX PAM registers (config 59h–5Fh) are modelled per 16 KiB segment:
once SeaBIOS marks a segment read-only (the F-segment and the option ROMs it
loaded, such as the VGA BIOS at C0000) guest writes and DMA there are dropped.
The full 256 KiB SeaBIOS image is also mapped read-only at `0xFFFC0000`
(`0x100000000 - 256 KiB`), which is where 32-bit firmware and the reset vector
can fetch it. A20M only forces bit 20 low; addresses above the configured RAM
are open bus (reads `0xFF`, writes dropped).

## CPU

- Pentium MMX integer core (CPUID, CMPXCHG8B, RDTSC, MSRs): real mode, protected mode, V86, paging, TSS, GDT/LDT.
- 16/32-bit operands and addressing.
- Exceptions: #DE, #UD, #GP, #PF, #DF, #TS, #NP, #SS, #BP, #OF.
- x87 with 80-bit precision (`core/Fpu.lua`), and MMX on the same registers
  (`core/Mmx.lua`).

The inherited `Cpu.lua` already has 286 protected mode, descriptor caches, call
gates, IDT and 386 instruction subsets. RVPC keeps that as a reference but
rewrites address translation and adds paging/V86.

## Firmware

SeaBIOS. A real 256 KiB QEMU/SeaBIOS image is mapped read-only at `0xFFFC0000`
and shadowed at `F0000-FFFFF`; the low reset vector is at `F000:FFF0`. The
`SeaVGABIOS` stdvga ROM is supplied through fw_cfg as
`vgaroms/vgabios-stdvga.bin` and installs the real INT 10h console. With
`video = "cirrus"` the Cirrus VGA BIOS goes in as `pci1013,00b8.rom` instead,
so SeaBIOS runs it bound to the card and it can read its LFB from BAR0. Do not write
an HLE BIOS for the Win98 target; the installer depends on real INT 13h/INT 15h/
PCI/ACPI behavior.

## Storage

- IDE primary: ports 0x1F0–0x1F7, IRQ14.
- Master: virtual HDD (persistent image).
- Slave: ATAPI CD-ROM. `config.cdrom` is an ISO image or an `Ide.Disc` with a
  track list; `CueSheet.parse` builds one from a CUE sheet with BINARY or WAVE
  files. `Ide.insertCd` changes the disc, which the guest sees as a UNIT
  ATTENTION.
- PIO and bus-master DMA.
- MBR/partition table, FAT16/FAT32 handled by the guest OS, not the emulator.
- Floppy: optional, 1.44 MB image for diagnostics.

## Video

- `core/Vga.lua` derives the mode from the registers: text of any size (font
  height and columns from the CRTC), CGA modes 4 to 6, planar 16-colour, mode
  13h, unchained mode X, and VBE. Pel panning and line compare apply to the
  planar and 256-colour modes.
- B0000-BFFFF is plain RAM. Text and CGA pictures are drawn from it, and changes
  are found by comparing it with what was last shown.
- `core/Fast.lua` reads and writes linear video memory as plain memory (`direct`)
  and hands whole string instructions on the planes to the card (`cardFill`,
  `cardWrite`, `cardRead`, `cardMove`).
- Host: `EditableImage` via `VgaSink` with dirty rectangles.
- Native 640x480/800x600 window, integer scaling where possible.

## Input

- 8042 keyboard controller, set-1 scan codes, IRQ1.
- PS/2 mouse, IRQ12.
- Absolute host pointer mapping; single visible guest cursor.

## Network

- NE2000 at 0x300, IRQ3 (Windows 98's own pick; IRQ10/11 carry the PCI PIRQs), 16 KiB packet ring.
- Guest runs a real NDIS/packet driver; Windows 98 has NE2000 support.
- Host side implements ARP/IP/ICMP/UDP/TCP/DHCP/DNS in Luau.
- A relay outside Roblox can provide real TCP/UDP; Roblox `HttpService` cannot
  open raw sockets.
- The virtual ISP can host HTTP, IRC, BBS, mail and a retro web without leaving
  Roblox.

## Sound

- `Sb16`: DSP 4.05, mixer, 8-bit DMA 1 and 16-bit DMA 5, IRQ5, ADPCM, direct DAC and ADC. DMA moves in
  guest time, so the DMA count is the play position and a block's interrupt
  comes when it has played. Recording mixes the CD, the FM chip and the
  microphone (`config.microphone(frames, rate)`, optional) as the mixer's input
  switches and volumes say; CD and FM are recorded 20 ms after they play.
- `Opl3`: YMF262 FM synthesizer at 220h-223h, 228h and 388h-38Bh, rendered at
  49716 Hz only while a note sounds and the host listens.
- `Ide`: CD audio (play, pause, stop, position, per-channel volume) in guest
  time, one 1/75 s sector at a time.
- `Speaker`: the PC speaker, driven by PIT channel 2 and port 61h bits 0 (the
  counter's gate) and 1. Square waves, bit-banged and pulse-width sound, sampled
  every 24 PIT counts (49716 Hz). It does not go through the SB16 mixer.
- `config.audioSink(samples, format)` gets all four as WAV samples; `format`
  gives the source ("dsp", "fm", "cd" or "speaker"), rate, channels and bits
  (`Sb16.Format`), with what the mixer's volume and tone controls do to it.
  `Sb16.mixdown` applies that, once per block and in order, since the tone
  filters carry over.

## Joystick

- `Gameport`: 200h-207h. A write starts one timer per axis, which runs for
  24.2 us + 11 us per kOhm of guest time; unconnected axes never finish, so an
  empty port reads FFh. The host calls `Machine:setJoystick({ x, y, x2, y2 },
  buttons)` with positions from -1 to 1, or `setJoystick(nil)` to unplug it.
  `roblox/ui/Input.lua` feeds it from the first gamepad.

## Guest time

- The machine's clock counts instructions: `timerDivisor` of them are one PIT
  count (1.193182 MHz), and everything timed (PIT, RTC, sound, floppy, CD audio,
  gameport) runs on those counts. `clock` is the sum, `idleSteps` the steps a
  halted CPU skipped. With a fixed divisor a run is repeatable, but the guest's
  clock goes as fast as the host happens to be.
- `Pacer` keeps guest time at real time. The host calls `advance(dt)` each frame,
  runs the machine until `caughtUp()` or the frame's budget is used, and reports
  the times with `measure`. Four times a second the divisor is set to what the
  host can run (1 to 16, in quarters). Time lost beyond 0.1 s is not made up.
- The Roblox shell uses it unless `RvpcShellConfig` has `realTime = false`, and
  shows it as the attributes `RvpcGuestTime` (percent of real time) and
  `RvpcTimerDivisor`. `win98_run` has it as `--timer-div auto`.

## Host interface

`Machine.new(deps, config)` receives:

- `Memory`, `Cpu`, `Vga`, `Pic`, `Pit`, `Cmos`, `FwCfg`, `Ide`, `Ne2000`,
  `Uart`, `Lpt`, `Gameport`
- `config.serial`, `config.printer`, `config.disk`, `config.network`,
  `config.audioSink`, `config.logger`, `config.rom`, `config.vgaRom`

Core never requires Roblox or Lune. The same machine runs under the Lune
harness and the Roblox client.

## Testing

- `tools/check.lua`: format, lint, strict types, tests.
- `tools/harness.lua`: SeaBIOS + IDE/ATAPI + VGA text, headless.
- CPU tests: real/PM/V86, paging, exceptions, 32-bit addressing.
- OS tests: FreeDOS boot, Linux boot, Win98 setup, Win98 desktop.
