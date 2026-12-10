#!/usr/bin/env python3
"""Copy the memory plugin and mtplx-assist.py into the installers that carry them.

  plugins/mtplx-memory/  ->  mtplx-client-install.sh and .ps1     (everyone; off until /memory on)
  mtplx-assist.py        ->  mtplx-homebase-install.sh and .ps1   (only the home base setup)

The installers carry these files as text between ">>> ..." and "<<< ..." markers, and the
copies must stay byte-identical. After editing a source file, run:

    python3 embed.py

It replaces the old copies, so running it twice changes nothing."""
import re
from pathlib import Path
R = Path(__file__).resolve().parent
idx = (R / "plugins/mtplx-memory/index.js").read_text("utf-8")
pkg = (R / "plugins/mtplx-memory/package.json").read_text("utf-8")
assist = (R / "mtplx-assist.py").read_text("utf-8")
for name, text in (("index.js", idx), ("package.json", pkg), ("mtplx-assist.py", assist)):
    assert text.endswith("\n"), name
    for bad in ("MTPLX_MEM_INDEX", "MTPLX_MEM_PKG", "MTPLX_ASSIST"):
        assert not re.search(r"^%s$" % bad, text, re.M), (name, bad)
    assert not re.search(r"^'@", text, re.M), name


def replace_block(src, start, end, block, anchor):
    if start in src:
        i, j = src.index(start), src.index(end) + len(end)
        return src[:i] + block.lstrip("\n") + src[j:]
    assert src.count(anchor) == 1, anchor
    k = src.index(anchor) + len(anchor)
    return src[:k] + block + src[k:]


def once(src, old, new):
    if new in src:
        return src
    assert src.count(old) == 1, old
    return src.replace(old, new)


PLUG = ('# The memory plugin is listed once installed; it stays idle until /memory on.\n'
        'if memory_plugin_path and os.path.isdir(memory_plugin_path) and memory_plugin_path not in plugins:\n'
        '    plugins.append(memory_plugin_path)\n'
        'cfg["plugins"] = plugins\n')

# ---------------------------------------------------------------- client, macOS (.sh)
sh_path = R / "mtplx-client-install.sh"
sh = sh_path.read_text("utf-8")
S0, S1 = "# >>> memory plugin", "# <<< memory plugin\n"
sh_block = (
    "\n" + S0 + " (a copy of plugins/mtplx-memory/: run embed.py after editing it)\n"
    "# Memory is opt-in: the plugin registers no tools until the person runs /memory on in\n"
    "# OpenCode. The home base is a separate setup (mtplx-homebase-install.sh).\n"
    "MEMORY_PLUGIN_DIR=\"$HOME/.config/opencode/plugins/mtplx-memory\"\n"
    "mkdir -p \"$MEMORY_PLUGIN_DIR\"\n"
    "cat > \"$MEMORY_PLUGIN_DIR/index.js\" <<'MTPLX_MEM_INDEX'\n" + idx + "MTPLX_MEM_INDEX\n"
    "cat > \"$MEMORY_PLUGIN_DIR/package.json\" <<'MTPLX_MEM_PKG'\n" + pkg + "MTPLX_MEM_PKG\n"
    "sed -i '' \"s|__MTPLX_KEY__|${KEY}|g\" \"$MEMORY_PLUGIN_DIR/index.js\"\n"
    "if grep -q '\"__MTPLX_KEY__\"' \"$MEMORY_PLUGIN_DIR/index.js\"; then\n"
    "  err \"placeholder substitution failed in the memory plugin.\"\n"
    "  exit 1\n"
    "fi\n"
    "# the plugin files that hold the key: readable by this account only\n"
    "chmod 600 \"$MEMORY_PLUGIN_DIR/index.js\" \"$PLUGIN_DIR/resumable.js\" 2>/dev/null || true\n"
    "if [ -f \"$IMAGE_PLUGIN_DIR/index.js\" ]; then chmod 600 \"$IMAGE_PLUGIN_DIR/index.js\"; fi\n"
    "ok \"memory plugin written (off until /memory on)\"\n"
    + S1)
sh = replace_block(sh, S0, S1, sh_block,
                   'else\n  info "--skip-image: image-generation plugin not installed."\nfi\n')
sh = once(sh, 'python3 - "$BASE" "$KEY" "$PLUGIN_DIR" "$CONFIG" "$FRESH" "$IMAGE_PLUGIN_DIR" "$SKIP_IMG" <<\'MTPLX_CFG\'',
              'python3 - "$BASE" "$KEY" "$PLUGIN_DIR" "$CONFIG" "$FRESH" "$IMAGE_PLUGIN_DIR" "$SKIP_IMG" "$MEMORY_PLUGIN_DIR" <<\'MTPLX_CFG\'')
sh = once(sh, 'base, key, plugin_path, cfg_path, fresh_s, image_plugin_path, skip_img = sys.argv[1:8]\n',
              'base, key, plugin_path, cfg_path, fresh_s, image_plugin_path, skip_img = sys.argv[1:8]\n'
              'memory_plugin_path = sys.argv[8] if len(sys.argv) > 8 else ""\n')
sh = once(sh, 'cfg["plugins"] = plugins\n', PLUG)
sh = once(sh, "#   6. Verifies the connection to the host\n",
          "#   6. Verifies the connection to the host\n"
          "#\n"
          "# It also installs the mtplx-memory plugin, off until you run /memory on in OpenCode:\n"
          "# it remembers what you ask it to, in ~/.mtplx/memory on this Mac. A home base (memory,\n"
          "# chats and schedules shared by all your devices) is a separate setup on one always-on\n"
          "# Mac: mtplx-homebase-install.sh. See MEMORY_AND_SCHEDULES.md in the client repo.\n")
sh_path.write_text(sh, "utf-8")

# ---------------------------------------------------------------- client, Windows (.ps1)
ps_path = R / "mtplx-client-install.ps1"
ps = ps_path.read_text("utf-8")          # the BOM stays as the first character
assert ps.startswith("﻿")
P0, P1 = "# >>> memory plugin", "# <<< memory plugin\n"
ps_block = (
    "\n" + P0 + " (a copy of plugins/mtplx-memory/: run embed.py after editing it)\n"
    "# Memory is opt-in: the plugin registers no tools until the person runs /memory on in\n"
    "# OpenCode. /memory home <address> uses a home base (set up separately, on a Mac or a PC).\n"
    "if (-not (Test-Path $MEMORY_PLUGIN_DIR)) {\n"
    "    New-Item -ItemType Directory -Path $MEMORY_PLUGIN_DIR -Force | Out-Null\n"
    "}\n"
    "$memIndex = @'\n" + idx + "'@\n"
    "$memIndex = $memIndex.Replace(\"__MTPLX_KEY__\", $Key)\n"
    "if ($memIndex -match '\"__MTPLX_KEY__\"') {\n"
    "    Err \"placeholder substitution failed in the memory plugin.\"\n"
    "    exit 1\n"
    "}\n"
    "$memPkg = @'\n" + pkg + "'@\n"
    "Set-Content -Path $MEMORY_PLUGIN_INDEX -Value $memIndex -Encoding UTF8\n"
    "Set-Content -Path $MEMORY_PLUGIN_PKG -Value $memPkg -Encoding UTF8\n"
    "Ok \"memory plugin written to $MEMORY_PLUGIN_DIR (off until /memory on)\"\n"
    + P1)
ps = replace_block(ps, P0, P1, ps_block,
                   '    Ok "plugin written to $IMAGE_PLUGIN_DIR (host: $Base/image + $Base/video)"\n}\n')
ps = once(ps, '$IMAGE_PLUGIN_PKG = Join-Path $IMAGE_PLUGIN_DIR "package.json"\n',
          '$IMAGE_PLUGIN_PKG = Join-Path $IMAGE_PLUGIN_DIR "package.json"\n'
          '$MEMORY_PLUGIN_DIR = Join-Path (Join-Path $OC_CONFIG_DIR "plugins") "mtplx-memory"\n'
          '$MEMORY_PLUGIN_INDEX = Join-Path $MEMORY_PLUGIN_DIR "index.js"\n'
          '$MEMORY_PLUGIN_PKG = Join-Path $MEMORY_PLUGIN_DIR "package.json"\n')
ps = once(ps, '$env:MTPLX_SKIP_IMG = if ($SkipImage) { "1" } else { "0" }\n',
          '$env:MTPLX_SKIP_IMG = if ($SkipImage) { "1" } else { "0" }\n'
          '$env:MTPLX_MEMORY_PLUGIN_DIR = $MEMORY_PLUGIN_DIR\n')
ps = once(ps, 'skip_img = os.environ.get("MTPLX_SKIP_IMG", "1")\n',
          'skip_img = os.environ.get("MTPLX_SKIP_IMG", "1")\n'
          'memory_plugin_path = os.environ.get("MTPLX_MEMORY_PLUGIN_DIR", "")\n')
ps = once(ps, 'cfg["plugins"] = plugins\n', PLUG)
ps = once(ps, "      5. Logs Tailscale in (prints a URL you click exactly once)\n",
          "      5. Logs Tailscale in (prints a URL you click exactly once)\n\n"
          "    It also installs the mtplx-memory plugin, off until you run /memory on in\n"
          "    OpenCode: it remembers what you ask it to, in ~/.mtplx/memory on this PC.\n"
          "    /memory home <address> uses your home base instead (set up separately, on a\n"
          "    Mac or a Windows PC: mtplx-homebase-install.ps1).\n")
ps_path.write_text(ps, "utf-8")

# ---------------------------------------------------------------- home base (.sh)
hb_path = R / "mtplx-homebase-install.sh"
hb = hb_path.read_text("utf-8")
H0, H1 = "# >>> mtplx-assist", "# <<< mtplx-assist\n"
assert hb.count(H0) == 1 and hb.count(H1) == 1, "home base installer markers"
hb_block = (
    H0 + " (a copy of mtplx-assist.py: run embed.py after editing that file)\n"
    "write_assist() {\n"
    "cat > \"$1\" <<'MTPLX_ASSIST'\n" + assist + "MTPLX_ASSIST\n"
    "}\n"
    + H1)
i, j = hb.index(H0), hb.index(H1) + len(H1)
hb = hb[:i] + hb_block + hb[j:]
hb_path.write_text(hb, "utf-8")

# ---------------------------------------------------------------- home base, Windows (.ps1)
# A single-quoted here-string: nothing in it is special, and it ends at the first line that
# starts with '@ (checked above). Its value leaves out the last newline; the installer adds it.
hp_path = R / "mtplx-homebase-install.ps1"
hp = hp_path.read_text("utf-8").lstrip("\ufeff")
assert hp.count(H0) == 1 and hp.count(H1) == 1, "Windows home base installer markers"
hp_block = (
    H0 + " (a copy of mtplx-assist.py: run embed.py after editing that file)\n"
    "$AssistText = @'\n" + assist + "'@\n"
    + H1)
i, j = hp.index(H0), hp.index(H1) + len(H1)
hp = hp[:i] + hp_block + hp[j:]
hp_path.write_text("\ufeff" + hp, "utf-8")     # the BOM: Windows PowerShell 5.1 reads the file as UTF-8

print("embedded: client sh", len(sh), "ps1", len(ps), "homebase sh", len(hb), "ps1", len(hp))
