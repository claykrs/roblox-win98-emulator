# RVPC — a Windows 98 PC emulator written in Luau

[![CI](https://github.com/claykrs/roblox-win98-emulator/actions/workflows/ci.yml/badge.svg)](https://github.com/claykrs/roblox-win98-emulator/actions/workflows/ci.yml)
![License](https://img.shields.io/badge/license-MIT-blue)
![Language](https://img.shields.io/badge/language-Luau-orange)
![Tests](https://img.shields.io/badge/assertions-10000%2B-brightgreen)
![Code style](https://img.shields.io/badge/style-StyLua-purple)

**A full Pentium-class PC — CPU, chipset, disks, VGA, FPU — emulated in Luau, the
scripting language of Roblox. It boots real SeaBIOS firmware and installs
Windows 98 SE from the original CD.**

![The Windows 98 SE desktop and Start menu running inside RVPC](docs/images/start-menu.png)

![Windows 98 SE with its Start menu open in a Roblox Studio Play session](docs/images/roblox-studio-play-desktop.jpg)
*The same machine in a Roblox Studio Play session: Windows 98 cold-boots to the desktop in under 7 minutes on the client, its disk streamed block by block through a server script; the Start menu here was opened with the emulated mouse.*

No host hypervisor, no native code, no DOS shortcuts: every instruction Windows
runs is decoded and executed by a Luau interpreter. The same machine runs
headless under [Lune](https://lune-org.github.io/docs) for testing and
interactively inside Roblox Studio.

## What it can do today

- Boots **SeaBIOS** (the firmware QEMU uses) and its boot menu, from CD,
  floppy or hard disk.
- Installs **FreeDOS 1.3** from CD onto a persistent virtual hard disk.
- Runs **Windows 98 SE Setup** from the retail CD:
  the setup wizard, product key, ~40B instructions of CAB file copying, the
  reboot into the real Windows 98 kernel, hardware detection, Plug and Play
  device setup and the final "setting up the following items" stage.
- Windows 98 boots its protected-mode VxD kernel (VMM32), the 32-bit IDE
  driver (ESDI_506), the boot logo in unchained "mode X" VGA, and the
  640×480 16-colour GUI.
- Windows 98 reaches its **desktop**: Explorer, the taskbar and a working
  **Start menu**, Quick Launch, the tray clock and the "Welcome to Windows 98"
  screen, driven with the emulated **PS/2 mouse**.

See [status](#status) for what is left.

> **Project status: done.** Windows 98 SE installs, cold-boots to a working
> desktop with mouse and keyboard headless under Lune (under 5 minutes) and in a
> Roblox Studio Play session (under 7 minutes, under 2 with the Cirrus card). With the optional Cirrus Logic
> CL-GD5446 card (`--video cirrus`) Windows 98's own Cirrus driver runs at
> up to 1280×1024 in High Color with hardware BitBLT and cursor; the default Bochs VGA
> stays at 640×480 in 16 colours. See [docs/ANALYSIS.md](docs/ANALYSIS.md) for the audit and the
> speed work.

| | |
| --- | --- |
| ![CD-ROM startup menu](docs/images/boot-menu.png) | ![Start Wizard](docs/images/start-wizard.png) |
| *SeaBIOS boots the Win98 SE CD (El Torito)* | *First-boot Setup Wizard in the real Win98 GUI* |
| ![Hardware detection](docs/images/hardware-detection.png) | ![Final settings](docs/images/final-settings.png) |
| *Non-Plug-and-Play hardware detection* | *Setup's last stage: "Updating System Settings"* |

## The machine

| Component | Emulation |
| --- | --- |
| CPU | Pentium MMX (family 5, model 4) core with CPUID, MMX, `CMPXCHG8B`, `RDTSC` and MSRs: real / protected / virtual-8086 modes, paging + TLB, task switches, call gates, privilege checks, precise fault restart |
| FPU | 80-bit x87 (190/190 precision-control vectors), CR0.ET/TS lazy switching |
| Firmware | Real SeaBIOS + VGA BIOS images (QEMU builds), PCI BIOS, CMOS disk types |
| Chipset | Dual 8259 PIC, 8254 PIT (all six modes, binary and BCD, read-back), MC146818 RTC (alarm + periodic IRQ8, configurable date), 8237 DMA, i440FX/PIIX3 PCI |
| Storage | Two IDE/ATAPI channels with PIO, bus-master DMA and packet commands, hard disks over 504 MB through the BIOS's LBA translation; CDs from ISO images or CUE sheets, with audio tracks; floppy controller with 720 KB, 1.44 MB and DMF disks, formatting, write protection and disk changes |
| Video | VGA text (40 and 80 columns, 25 to 50 lines, mono), CGA 4-colour and 2-colour, planar 16-colour, mode 13h, unchained mode X, smooth scrolling and split screens, VBE/Bochs SVGA; optional Cirrus CL-GD5446 (PCI 1013:00B8, banked + linear VRAM, 8/15/16/24/32 bpp, BitBLT engine, hardware cursor, zoomed video window with colour key) |
| Input / I/O | PS/2 keyboard and mouse (8042), 16550A COM1 (IRQ4, receive queue resets on FIFO mode changes, internal loopback isolated from host I/O), LPT1 with ACK handshake, gameport (201h) with a joystick of up to 4 axes and 4 buttons |
| Network / audio | NE2000 Ethernet with a host-side virtual ISP (DHCP/DNS/TCP/HTTP), Sound Blaster 16 (DMA, ADPCM and direct playback, recording) with OPL3 FM synthesis, mixer volumes and tone controls and an MPU-401 MIDI port, PC speaker |
| Snapshots | Delta checkpoints of the whole machine — resume a multi-hour install in seconds |

## Bugs Windows 98 found

Booting a real OS is the best emulator test there is. A few of the CPU and
hardware bugs Windows 98 Setup turned up, each now covered by a regression
test (full write-ups in the [engineering log](docs/ENGINEERING-LOG.md)):

- **The 8042 could not reboot the PC.** Its `0xFE` command pulses the CPU
  reset line, which is how Windows restarts the machine; RVPC only reset the
  keyboard controller, so Setup's restart never happened.
- **Faulting pushes moved ESP.** Win9x grows thread stacks through guard-page
  faults; a `PUSH` whose store faulted had already decremented ESP, so the
  restarted instruction pushed twice and DLL entry points returned into their
  own PE header.
- **CR0.ET read as 0.** Windows concluded there was no coprocessor and sent
  every FPU instruction to its software emulator, which then failed.
- **Call-gate frames** were built in the wrong order, and gate transfers kept
  the target selector's RPL instead of the new CPL — the Plug and Play
  detection thunks read shifted arguments and hung.
- **Near branches past the CS limit** faulted on the target instead of the
  branch, breaking the VMM's ring-0 callback trick.
- **No disk in CMOS 0x12.** Windows' protected-mode IDE driver only claims a
  legacy-controller disk that CMOS lists, so it refused the disk and blocked
  the BIOS path to it.
- **DOS boxes painted on the desktop.** SeaBIOS's VGA BIOS keeps the video mode
  in bytes that Windows shares between all DOS boxes, so after Alt+Enter it drew
  their text into the desktop's frame buffer. RVPC resyncs it from the standard
  mode byte before every `INT 10h`.
- **A second hard disk read the wrong sector.** Both drives of an IDE cable take
  every register write, whichever is selected. RVPC dropped those made while an
  absent slave was selected, which is how Windows' driver sets up its first read
  after telling a disk that it has 32 heads.
- **Doom's sound effects looped as noise.** The Sound Blaster holds its interrupt
  line up until the driver acknowledges it. RVPC made a new interrupt for every
  finished block, so a late one reached Windows after the acknowledge, nobody
  claimed it, and Windows left IRQ5 masked.
- **Wolfenstein 3D and Commander Keen hung on a black screen.** They wait for the
  blank lines that come before a vertical retrace, which the VGA status port never
  showed. It now has them, and retraces come 70 or 60 times a second.
- **Quake would not start in MS-DOS mode.** Its DOS extender enters the program
  with a hardware task switch, and RVPC did not load the new task's LDT.
- **Quake at 800x600 was garbled.** The mistake is in SeaBIOS's Cirrus code for
  page flips; RVPC corrects it when it loads the BIOS image.
- **MOV SS / POP SS interrupt shadow**, **CMPSW/SCASW flag width**, and a
  dozen more in the [engineering log](docs/ENGINEERING-LOG.md).

## Status

| Area | State |
| --- | --- |
| SeaBIOS boot, FreeDOS 1.3 install | ✅ working |
| Win98 SE Setup: wizard, file copy, first reboot, hardware detection | ✅ working |
| Win98 kernel boot (VMM32, VxDs, ESDI_506, GUI) | ✅ working |
| Win98 Setup final stage | ✅ completes; the IE4 shell registration (RunOnceEx) failed on builds before the XLAT fix and was replayed from SYSTEM.1ST (see the engineering log) |
| Reboot through the keyboard controller | ✅ working |
| Windows' own shutdown | ✅ the stall was REBOOT's fallback after the old KBC reset bug; the restart now reboots |
| First boot after Setup | ✅ RunOnce steps, hardware wizards, Active Setup |
| Windows 98 desktop | ✅ Explorer, taskbar, Start menu, Quick Launch, Welcome screen |
| Windows 98 mouse | ✅ PS/2 mouse detected and installed; pointer and clicks work |
| Windows 98 PCI devices | ✅ PCI bus enumerated; Standard PCI Graphics Adapter (VGA) (640×480, 16 colours: the most Windows 98 offers the Bochs card) and Intel 82371SB bus-master IDE installed |
| Windows 98 processor | ✅ System Properties shows "GenuineIntel, Pentium(r) Processor" (`docs/images/win98-pentium.png`), and an MS-DOS Prompt program finds MMX through CPUID and gets correct sums from it. Every MMX operation gives the results of a real CPU |
| Windows 98 high colour | ✅ with `video = "cirrus"` Plug and Play installs "Cirrus Logic 5446 PCI" from the CD, and Display Properties switches to 800×600, 1024×768 and 1280×1024 High Color, and True Color (24 bit), without a restart (`docs/images/win98-cirrus-800x600.png`, `win98-cirrus-1024x768.png`); text, icons and windows are drawn by the emulated BitBLT engine. Studio Play boots the same disk to the 800×600 desktop in ~1G steps (`docs/images/roblox-studio-cirrus.jpg`, `mkplace.py win98 --cirrus`, with the driver already installed on the disk) |
| DOS graphics in Windows 98 | ✅ DOS programs draw in CGA modes 4 and 6, EGA 320×200 with smooth scrolling and a fixed status bar, mode X, and 80×50 or 40×25 text, full-screen or in a window; Alt+Enter switches between the two and back. Mode X is full-screen only: in a window Windows suspends the program with "You cannot run this graphics application in a window", and Alt+Enter resumes it (`docs/images/win98-dos-graphics.png`) |
| DOS games in Windows 98 | ✅ the Doom shareware (32-bit code on the DOS/4GW extender) installs and plays in an MS-DOS Prompt, in MS-DOS mode and in MS-DOS mode under EMM386, with FM music and Sound Blaster effects (`docs/images/win98-doom.png`). A frame takes about 1.3 M instructions at the default size, so expect some 4 frames a second headless and 2 in Studio. EMM386 provides 31 MB of expanded memory, and Windows starts with it loaded too. The shareware versions of Wolfenstein 3D, Commander Keen 4 (EGA with smooth scrolling), Quake and Duke Nukem 3D run in an MS-DOS Prompt with their sound, the first three also in MS-DOS mode, where Quake was checked up to 800x600 (`docs/images/win98-dos-games.png`). Duke Nukem 3D needs a faster PC than this one: it works through missed game time before it draws, so at real-time speed its picture stops at the menu. It plays with the guest's clock slowed down (`win98_run --timer-div 16`). Epic Pinball, Jazz Jackrabbit, One Must Fall 2097 and Tyrian 2.1 play in an MS-DOS Prompt, and Future Crew's Second Reality runs from its titles to its credits in MS-DOS mode under EMM386, with its music (`docs/images/win98-dos-programs.png`) |
| OpenGL in Windows 98 | ✅ the 3D Pipes, 3D Maze and 3D Flying Objects screen savers draw lit and textured scenes through Microsoft's software OpenGL and the emulated FPU (`docs/images/win98-opengl.png`) |
| DirectX in Windows 98 | ✅ on the Cirrus card every test of Windows' own DirectX Diagnostic Tool works (`docs/images/win98-directx.png`): DirectDraw accelerated by the card, in a window and full-screen with page flipping; Direct3D's software renderer (MMX code) with a lit, spinning cube; DirectSound through the Sound Blaster 16; the joystick in DirectInput. DirectMusic's software synthesizer plays correctly too, but needs more instructions per second than this emulator runs (5-6M on the test PC): it stays silent unless the guest's clock runs slower than real time (`win98_run --timer-div 14`) |
| Video playback in Windows 98 | ✅ Windows Media Player plays the CD's MPEG and AVI clips through the Cirrus card's hardware video window, in YUV and RGB, flipping between three buffers: menus cover the picture, it moves with its window, and Alt+Enter zooms it to the full screen (`docs/images/win98-video.png`). In Studio Play the AVI clip plays in its window and full screen too; how smoothly depends on the instructions per second left for decoding it, not on drawing. Indeo 5 clips play in the older Media Player (`mplayer /play FILE`). In Windows Media Player, Indeo 4 and 5 stay black: they ask Windows' Cirrus driver for its planar `CLPL` surface and expect addresses in it that the driver never writes |
| MS-DOS mode | ✅ "Restart in MS-DOS mode" in the Shut Down dialog leads to a real-mode `C:\WINDOWS>` with 604 KB free, where DOS programs have the PC to themselves: Sound Blaster playback by 8- and 16-bit DMA, ADPCM and an 8 kHz timer interrupt all come out at the right pitch and length (`docs/images/win98-msdos-mode.png`). `exit` restarts Windows to the desktop. As on a real PC, `D:` needs a DOS CD-ROM driver in `CONFIG.SYS`: `OAKCDROM.SYS` from the CD's boot floppy works, with `MSCDEX`. `DOS=HIGH,UMB` with EMM386 gives up to 114 KB of upper memory for `DEVICEHIGH` and `LH`, and Windows starts from there too |
| Windows 98 sound | ✅ the Windows 98 Sound Blaster 16 driver plays WAV files: `sndrec32 /play` of TADA.WAV streams 22 kHz 16-bit stereo through DMA 5 and IRQ5 (88 K samples reach the host sink), and Media Player plays MIDI files through the emulated OPL3 FM synthesizer (`docs/images/win98-midi.png`), or send them out of the card's MIDI port at 330h to a synthesizer on the host side (`docs/images/win98-midi-port.png`; `win98_run --midi out.mid` records it) (`win98_run --wav PATH` records both, CD audio and the PC speaker). Volume Control drives the SB16's mixer: volume, balance and mute of the master, wave, MIDI and CD lines set how loud each stream is (`docs/images/win98-volume.png`), and its Bass and Treble sliders how it sounds (`docs/images/win98-tone.png`). Recording works: Sound Recorder records a playing audio CD (`docs/images/win98-record.png`) or the microphone (`win98_run --mic tone.wav`) and plays it back at the right pitch without gaps. DOS programs in an MS-DOS Prompt play and record through the card themselves: 8- and 16-bit DMA, Creative's 4-bit ADPCM and direct mode, each checked with a test program. The PC speaker sounds too: a DOS program in an MS-DOS Prompt that sets PIT channel 2 to 1 kHz and opens port 61h is recorded as a 1000 Hz tone until it closes the port (`docs/images/win98-speaker.png`). The Studio shell is still silent: Roblox has documented `AudioStreamWriter` for generated samples, but Studio answers "AudioStreamWriter is not enabled" |
| Windows 98 network | ✅ the built-in NE2000 driver gets a DHCP lease (10.0.2.15) from the virtual ISP, `ping rvpc.local` answers, and Internet Explorer loads `http://rvpc.local/` (`docs/images/win98-ie-network.png`) |
| Windows 98 CD-ROM | ✅ Explorer lists the disc in `D:`, a CAB copied from it compares equal (`fc /b`), and a disc change is noticed: an audio CD (`win98_run --insert-cd disc.cue`) opens in CD Player by itself, plays all its tracks through the audio sink, and shows up as `Track01`–`Track03` in Explorer (`docs/images/win98-cd-audio.png`). Eject in Explorer opens the tray: `D:` is "not ready" until the next disc goes in (`docs/images/win98-eject.png`) |
| Windows 98 floppy | ✅ Explorer opens `3½ Floppy (A:)`, and `copy` in an MS-DOS Prompt writes a file to A: and back without a difference (`fc /b`), through Windows' own protected-mode floppy driver. `format a: /u` formats a blank disk to 1.44 MB, or to 720 KB with `/f:720` (`docs/images/win98-floppy-formats.png`). Explorer's Format and Copy Disk dialogs work too, and DriveSpace compresses a 1.44 MB disk to 2.56 MB; files copied to such a compressed disk compare equal; 720 KB and DMF (1.68 MB) images are read and written, a write-protected disk and an empty drive give Windows' own messages. `win98_run --insert-floppy PATH` changes the disk, `--protect-floppy 1` protects it, `--eject-floppy 1` empties the drive and `--floppy-out PATH` saves the disk |
| Windows 98 programs | ✅ Add/Remove Programs installs the games and all System Tools from the CD (10 G steps, about 45 minutes; when it asks for `mini.cab`, answer `D:\WIN98`) and restarts Windows. Solitaire, FreeCell, Minesweeper, Hearts, DriveSpace 3 and System Monitor start (`docs/images/win98-accessories.png`). Backup saves files to `C:\MyBackup.qic`, compressed, its own comparison finds no difference, and files it restores to another folder equal the originals (`fc /b`). So do Paint, WordPad, Calculator, Media Player, Telnet (it fetches a page from `rvpc.local`), Phone Dialer, Registry Editor, System Information, Disk Cleanup and the FAT32 converter |
| Windows 98 with four drives | ✅ Two hard disks and two CD-ROM drives at once (`win98_run --hdd2 PATH --iso2 PATH`) are `C:` to `F:`. Files copied from one CD drive to the disk on the same cable equal the CD's, a disc put into either drive plays, and a CD-ROM drive may have the second cable to itself |
| Windows 98 disk tools | ✅ Disk Defragmenter runs to the end on the 512 MB hard disk, and ScanDisk finds no errors before or after it, nor in its Thorough test of the whole surface. A second hard disk (`win98_run --hdd2 PATH`) appears as `D:`, and the Drive Converter turns it from FAT16 into FAT32 with its files intact (`docs/images/win98-fat32.png`). System File Checker finds the installed system files as they are on the CD; 15 minutes without input turn the monitor off, and a key brings the desktop back |
| Windows 98 COM1 / LPT1 | ✅ `echo hello>com1` and `copy file lpt1` from an MS-DOS Prompt reach the host byte for byte, the Modems wizard sends its `AT` probes through the Windows serial driver and IRQ4, a stand-in modem on the host side (`win98_run --com1-modem 1`) answers them and Windows finds a "Standard Modem" (`docs/images/win98-modem.png`), and Device Manager lists both ports without a warning (`docs/images/win98-ports.png`). With the CD's Generic / Text Only driver installed through Add Printer, the Windows test page and `notepad /p` print through the spooler and arrive on LPT1 as readable text |
| Windows 98 joystick | ✅ Control Panel > Game Controllers, Add, "2-axis, 4-button joystick": the Test page follows the stick and the buttons without calibration (`docs/images/win98-joystick.png`), and a DOS program in an MS-DOS Prompt reads the same position every time. In Roblox the first gamepad is the joystick; headless, `win98_run --joystick X,Y,BUTTONS` holds it |
| Windows 98 cold boot | ✅ power-on to desktop with no prompts or wizards |
| Roblox Studio | ✅ Windows 98 cold-boots to the desktop inside Studio, its disk streamed on demand from a localhost-only server (`tools/studio/`); the shell playtest also boots SeaBIOS → CD → FreeDOS with keyboard input |
| Roblox Studio Play mode | ✅ the client boots Windows 98 to the desktop in under 7 min on the Bochs VGA disk and in under 2 min on the Cirrus disk (0.25G steps to the taskbar and all icons), at ~2.4-2.8M steps/s inside a 30 ms frame budget (both re-measured 2026-12-24), with its disk streamed through a server script (`Win98DiskBridge`); keyboard and mouse reach the guest, checked by clicking dialogs and the Start menu (click the screen to capture the mouse, F8 releases it) |
| Guest time | ✅ the guest's clock follows real time in Roblox: the shell measures how many instructions a second it can run and sets the length of a timer tick to match (`core/Pacer.lua`). In a Studio Play boot on the Cirrus disk guest time runs at 90-107% of real time after the first 45 seconds (68% in the slowest five seconds before that), and on the Bochs disk it averages 100% from second 40 to the desktop (82-114% in single samples); it used to run up to 2.5 times too fast. `win98_run --timer-div auto` does the same headless |
| Speed | ~3M guest instructions/s headless over a whole Windows 98 boot, 5M+/s on busy kernel code, 4-5M/s in 16-bit protected-mode code such as CAB unpacking, in MS-DOS mode and while Windows loads its drivers (decoded-instruction cache `core/Fast.lua`, checked step for step against the interpreter by `tools/lockstep.lua`): power-on to desktop in ~15 min, was ~1 hour. Re-measured 2026-12-21 (`--reset-after-load 1` on a shut-down disk): the desktop is up ~0.9G steps and under 5 min after reset on the Bochs VGA disk, ~0.3G steps and ~2 min on the Cirrus disk |

## Quick start

**Headless (Lune)**

```sh
lune run tools/check.lua                     # the CI gate: format, lint, types, 10,000+ assertions
lune run tools/harness.lua                   # boot SeaBIOS headless and watch the screen
lune run tools/win98_run.lua --steps 4000 --save tools/out/w98.snap --save-every 200
lune run tools/win98_run.lua --load tools/out/w98.snap.<N>m   # resume from a checkpoint
```

`tools/win98_run.lua` is also the debugging workbench: instruction/jump
rings, fault and port logs, memory watches, API call tracing, screenshot
export and disk-image export (see the option comments in the file).

**In Roblox Studio**

```sh
lune run tools/build_rbxmx.lua               # writes the importable Rvpc.rbxmx
```

Import `Rvpc.rbxmx` into a place and press Play. The shell presents the VGA
frame through an `EditableImage` at the monitor's 4:3 aspect and bridges
keyboard and mouse input. Click the screen (or press F8) to capture the mouse
for the guest; F8 releases it.

To play your own Windows 98 disk in Studio, build a local test place. The disk
stays on your PC, served on 127.0.0.1 only. Never publish this place.

```sh
python tools/studio/disk_serve.py <your win98 disk image> 34990
python tools/studio/mkplace.py win98         # writes tools/out/rvpc-win98.rbxlx
```

Open `tools/out/rvpc-win98.rbxlx` in Studio and press Play. The client asks the
server script `Win98DiskBridge` for 256 KB disk blocks as Windows reads them.

## Firmware and media (not included)

The emulator needs real firmware and OS media, which stay out of git.

```powershell
New-Item -ItemType Directory -Force roms
Invoke-WebRequest https://raw.githubusercontent.com/qemu/qemu/master/pc-bios/bios-256k.bin -OutFile roms/bios-256k.bin
Invoke-WebRequest https://raw.githubusercontent.com/qemu/qemu/master/pc-bios/vgabios-stdvga.bin -OutFile roms/vgabios-stdvga.bin
```

Put guest media under `media/` (`win98se.iso` for Windows 98 SE — you need
your own licensed copy and product key; `freedos-boot.iso` and the FreeDOS
floppy set for FreeDOS). The hard-disk image is created on first run.

## Layout

```
core/     Machine, Cpu (Pentium MMX), Fpu, Mmx, Memory, Vga, Ide, CueSheet, Pic, Pit, Cmos, Kbc,
          Dma, Fdc, Sb16, Opl3, Speaker, Ne2000, Isp, Uart, Lpt, Gameport, Xms, Pacer, Snapshot
roblox/   Studio shell: EditableImage presenter, input bridge, UI
tests/    32 suites, 10,000+ assertions, run by CI on every push
tools/    build, CI gate, Win98 run/debug workbench
docs/     architecture, Windows 98 notes, engineering log, milestone reports
```

The core is environment-pure (`--!strict`, no Roblox or filesystem APIs);
host services — video, input, disks, network, audio — are injected through
`Machine.new`. About 54k lines of Luau: 28k core, 19k tests, 4k tools, 2k Studio shell.

## License

MIT for the emulator source — see [LICENSE](LICENSE). SeaBIOS/VGA BIOS
firmware and guest operating systems are not included.
