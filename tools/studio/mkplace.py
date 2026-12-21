"""Build a local Roblox Studio test place from Rvpc.rbxmx (run tools/build_rbxmx.lua
first). Firmware and media come from roms/ and media/ on this machine; the place is
written to tools/out/ (git-ignored) and must never be published.

  python tools/studio/mkplace.py freedos   -> tools/out/rvpc-test.rbxlx
      RvpcBoot embeds SeaBIOS, the VGA BIOS and media/freedos-boot.iso.
  python tools/studio/mkplace.py win98     -> tools/out/rvpc-win98.rbxlx
      RvpcBoot is tools/studio/Win98Boot.luau (disk streamed on demand), plus the
      Win98DiskBridge server script, HttpEnabled and an RvpcShellConfig. Start
      tools/studio/disk_serve.py with your own Windows 98 disk image first.
  python tools/studio/mkplace.py win98 --cirrus
      Same, with the Cirrus CL-GD5446 card and roms/vgabios-cirrus.bin (the disk
      needs the Windows 98 Cirrus driver installed, see docs/WIN98.md).
"""
import base64, os, re, sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
STUDIO = os.path.join(ROOT, "tools", "studio")
variant = sys.argv[1] if len(sys.argv) > 1 else "freedos"
assert variant in ("freedos", "win98"), "variant is freedos or win98"
cirrus = "--cirrus" in sys.argv[2:]

model = open(os.path.join(ROOT, "Rvpc.rbxmx"), encoding="utf-8").read()
body = model[model.index("<Item"): model.rindex("</roblox>")]
items, depth, start = [], 0, None
for m in re.finditer(r'<Item class="[^"]+"[^>]*>|</Item>', body):
    if m.group(0).startswith("</"):
        depth -= 1
        if depth == 0:
            items.append(body[start:m.end()])
    else:
        if depth == 0:
            start = m.start()
        depth += 1
byname = {re.search(r'<string name="Name">([^<]*)', it).group(1): it for it in items}

ref = [900000]


def nref():
    ref[0] += 1
    return "RBXS%d" % ref[0]


def cdata(src):
    return "<![CDATA[" + src.replace("]]>", "]]]]><![CDATA[>") + "]]>"


def script(cls, name, src, children=""):
    return (
        '<Item class="%s" referent="%s"><Properties><string name="Name">%s</string>'
        '<ProtectedString name="Source">%s</ProtectedString></Properties>%s</Item>'
        % (cls, nref(), name, cdata(src), children)
    )


def blobs(prefix, path):
    data = base64.b64encode(open(path, "rb").read()).decode()
    size = 150000
    parts = [data[i:i + size] for i in range(0, len(data), size)]
    return [script("ModuleScript", "%s%02d" % (prefix, i + 1), 'return "%s"' % p) for i, p in enumerate(parts)]


roms = blobs("Bios", os.path.join(ROOT, "roms", "bios-256k.bin"))
roms += blobs("VgaBios", os.path.join(ROOT, "roms", "vgabios-cirrus.bin" if cirrus else "vgabios-stdvga.bin"))
extra_rs, services = "", ""
if variant == "freedos":
    roms += blobs("Cd", os.path.join(ROOT, "media", "freedos-boot.iso"))
    boot_src = open(os.path.join(STUDIO, "FreeDosBoot.luau"), encoding="utf-8").read()
    out = os.path.join(ROOT, "tools", "out", "rvpc-test.rbxlx")
else:
    boot_src = open(os.path.join(STUDIO, "Win98Boot.luau"), encoding="utf-8").read()
    if cirrus:
        boot_src = boot_src.replace("\t\tVga = Rvpc.Vga,\n", "\t\tVga = Rvpc.Vga,\n\t\tCirrus = Rvpc.Cirrus,\n", 1)
        boot_src = boot_src.replace('\t\tvgaRom = rom("VgaBios"),', '\t\tvideo = "cirrus",\n\t\tvgaRom = rom("VgaBios"),', 1)
        assert "Rvpc.Cirrus" in boot_src and 'video = "cirrus"' in boot_src, "Win98Boot.luau layout changed"
    extra_rs = script(
        "ModuleScript",
        "RvpcShellConfig",
        "return { timeBudget = 0.03, maxStepsPerFrame = 2000000, stepChunk = 5000 }",
    )
    bridge = open(os.path.join(STUDIO, "Win98DiskBridge.server.luau"), encoding="utf-8").read()
    services = (
        '<Item class="ServerScriptService" referent="%s"><Properties><string name="Name">ServerScriptService</string>'
        "</Properties>%s</Item>\n"
        '<Item class="HttpService" referent="%s"><Properties><bool name="HttpEnabled">true</bool></Properties></Item>\n'
        % (nref(), script("Script", "Win98DiskBridge", bridge), nref())
    )
    out = os.path.join(ROOT, "tools", "out", "rvpc-win98.rbxlx")

roms_folder = '<Item class="Folder" referent="%s"><Properties><string name="Name">Roms</string></Properties>%s</Item>' % (
    nref(),
    "".join(roms),
)
boot = script("ModuleScript", "RvpcBoot", boot_src, roms_folder)
place = (
    '<?xml version="1.0" encoding="utf-8"?>\n<roblox xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" version="4">\n'
    '<Item class="ReplicatedStorage" referent="%s"><Properties><string name="Name">ReplicatedStorage</string></Properties>%s%s%s%s</Item>\n'
    '<Item class="StarterPlayer" referent="%s"><Properties><string name="Name">StarterPlayer</string></Properties>'
    '<Item class="StarterPlayerScripts" referent="%s"><Properties><string name="Name">StarterPlayerScripts</string></Properties>%s</Item></Item>\n'
    "%s</roblox>\n"
) % (nref(), byname["Rvpc"], byname["RvpcUi"], boot, extra_rs, nref(), nref(), byname["RvpcClient"], services)
open(out, "w", encoding="utf-8").write(place)
print("wrote", out, len(place))
