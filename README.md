# MTPLX Client — Install Guide

This repo contains the client installer scripts that point your local OpenCode
at the shared MTPLX model router on the host MacBook. There are two installers:

| File | Platform |
|---|---|
| `mtplx-client-install.sh` | macOS only (the script exits on other systems) |
| `mtplx-client-install.ps1` | Windows |

The optional home base (memory, chats and schedules on one always-on computer of yours) has
its own installers: `mtplx-homebase-install.sh` (macOS) and `mtplx-homebase-install.ps1`
(Windows). See [MEMORY_AND_SCHEDULES.md](MEMORY_AND_SCHEDULES.md).

## What you get

Six local MTPLX models run on the host via a FIFO RAM queue/router
(port 8100), exposed over Tailscale. You run your own OpenCode locally, so
only prompts and token streams cross the wire (~1.2 MB/s upload).

### Models

| Provider ID | Model | Access |
|---|---|---|
| `mtplx-qwen4ou` | Qwen4 35B-A3B OpenUncensored (the default) | restricted |
| `mtplx-qwen4` | Qwen4 35B-A3B | every key |
| `mtplx-qwen4ou8` | Qwen4 35B-A3B OpenUncensored 8-bit | restricted |
| `mtplx-inkling` | Inkling 2 Mini | every key |

The installer only writes the models your key may use (the host's `/v1/models`
answers with exactly those). A *restricted* model needs your key to be granted
that class; anyone else gets `403 model_not_allowed`. Older models (9B, 27B,
35B, Flash-Next, Sushi, Qwen4 Uncensored, 9B Uncensored) have been removed from
the host; `--update` deletes them from an old config.

### Media generation (runs on the host)

The installer also sets up **image and video generation with MiniMax
H3-Image / H3-Video** via an OpenCode plugin that registers
`generate_image`, `cancel_image`, `upscale_image`, `review_image`,
`generate_video` and `generate_3d` tools — but the
models run **on the
host MacBook**, not on your machine. The plugin submits a job to the host's
image/video service over Tailscale, shows your queue position while you
wait, and saves the finished PNG to `~/.mtplx/h3-image-mlx/out/` (or the
MP4 to `~/.mtplx/h3-video-mlx/out/`; `%USERPROFILE%\.mtplx\...` on
Windows) — or anywhere else you ask for ("save it to my Desktop" works:
the tool accepts an output path). A 1024×1024 image takes roughly 20–30 s
on the host plus any queue wait; **a 5-second video clip takes roughly
2.2–2.5 hours**, so only ask for one when you really want it (and keep the
session open, or re-check later with the job id shown in the tool output).
Every image job gets a seed — yours, or a random one the host reports back —
so you can ask the agent to reproduce or tweak a finished image; ask it to
"refine" a result and it will edit the saved PNG directly with a follow-up
call instead of rolling a fresh image. `cancel_image` stops a queued or
running image job when the id shows up in a timeout message and you no
longer want to wait.
Jobs are serialised on a single host-side lock, so heavy traffic just means
a longer queue, and you need no local model, disk, or Apple Silicon. This
works the same on Windows. `generate_image` can take one or more local
reference images and the host will edit them; `generate_video` can animate
a local keyframe image (as the first or last frame of the clip). Completed
video clips also come down with a first-frame PNG you (or an agent with
vision) can look at without the MP4. **A video is a two-step decision**:
`generate_video` takes `preview: true` for a ~15–30 min draft render on a
half-size canvas (draft-grade sharpness by design — it's for approving
motion, composition and identity-in-motion), and `review_image` lets any
agent — even a text-only one — ask the host's vision model whether an
image has artifacts or how closely a generated face matches a reference
(0–10), in seconds instead of hours. The intended gate order for a clip:
keyframe → `review_image` → your OK on the still → preview → your OK on
the motion → full render. Or say **"just run it"**: the agent then gates
itself on `review_image`'s verdict, fires the render, and reports back —
you are never anchored to the desk, the render runs on the host and
survives your session closing (check on it later with the job id). `upscale_image` runs Real-ESRGAN on
the host (2x or 4x, saved to a new file). Ask for a **style** and the agent
can apply a curated LoRA (anime, voxel, clay, outrun, outpaint, object
removal, …) — the host publishes the current list with its use-when notes.
`enhance_prompt: true` lets a host chat model rewrite a short prompt into a
richer one before rendering; if the enhancer is cold or busy your original
prompt is used, untouched. The
weights are gated behind the MiniMax Community License (not usable in
US/EU/UK/South Korea, and not for improving other AI models). Use
`--skip-image` / `-SkipImage` if you don't want either tool at all.

### Image-to-3D (runs on the host)

The same plugin also registers `generate_3d`: give it a photo of an object and
the host builds a textured GLB with **Microsoft TRELLIS.2-4B**
(`~/.mtplx/trellis-silicon/out/` by default, or any `output_path`). Roughly
3 minutes at the default `512` pipeline and 8+ minutes at `1024` /
`1024_cascade`, plus any queue wait. Nothing to install locally; re-run the
installer with `--update` (`-Update` on Windows) to pick the tool up. Weights
are MIT-licensed code plus the DINOv3 license; the host admin has accepted it.

### Resumable chat (opt-in, inside OpenCode)

A reply normally lives and dies with your connection: if your laptop sleeps or
the network blips, OpenCode retries the request and the host starts the reply
over. Turn on **resumable chat** and the host keeps writing the reply while you
are gone, and OpenCode picks it up when it reconnects. It is off by default and
is switched from inside OpenCode, not in the OpenCode config:

| In OpenCode | What it does |
|---|---|
| `/resumable on` / `off` / `status` | turn it on or off (off = exactly as before) |
| Esc | stops the reply on the host at once (OpenCode reports a user interrupt and the plugin sends an explicit cancel) |
| `/background` | "I am stepping away": the reply being written finishes on the host even if you are gone more than 2 minutes |

Without Esc or `/background`, a drop gets a 2-minute window to reconnect; if you
do not come back the host cancels the reply and frees the model for others.
Every reply is locked to your key the moment it finishes and deleted 15 minutes
after OpenCode has received it (2 hours if it never did); see the website's
*Privacy & security* tab. The commands confirm by printing a `[mtplx]` message in
the conversation; OpenCode shows it in an error-styled box, nothing is wrong.
The switch is the file `~/.mtplx/client-state.json`. Needs OpenCode 2.x with the
current plugin API (the installer's `--update` installs it).

### Memory, schedules and a home base (opt-in, on your own machines)

OpenCode can remember things about you: type `/memory on`. It saves what you ask it to,
and lasting facts it learns on its own, and tells you in one line each time it saves. The
client installer adds only this plugin, and it does nothing until you turn it on.

An always-on Mac or Windows PC of yours can also be a **home base** that keeps your memory,
chats and schedules for all your devices, and can notify your phone when a schedule finishes.
It has a separate installer, `mtplx-homebase-install.sh` (Mac) or `mtplx-homebase-install.ps1`
(Windows), that you run on that one computer only. None of this is stored on the shared host.
A home base on a Mac can also give the agent a web browser for bookings, which asks you before
anything that books or pays; you can watch it or take over from the chat page, even on a phone.
How to:
[MEMORY_AND_SCHEDULES.md](MEMORY_AND_SCHEDULES.md).

## Prerequisites

1. **Tailscale access** — your machine must be in the host's tailnet. The
   installer installs Tailscale and logs you in, but you need tailnet
   credentials from the network owner.
2. **An API key** — request one on the chat page (https://luckysourdough.com/chat.html →
   *Request one*). Your browser makes the key (`mtr_...`) and shows it once; the host admin
   approves the request without ever seeing the key. (The admin can still make one with
   `./mtplx-router.sh key add <Your Name>`, but then they have seen it.)

---

## Install on macOS

Copy `mtplx-client-install.sh` to your machine (clone this repo, scp, AirDrop,
etc.), then:

```bash
cd /tmp   # or wherever you put it
chmod +x mtplx-client-install.sh
./mtplx-client-install.sh \
  --base https://<host-tailnet-name>.ts.net \
  --key mtr_XXXXXXX
```

**What it does** (in order):

1. Installs Tailscale (via Homebrew cask) and logs in if needed
2. Installs OpenCode (latest release)
3. Installs the `mtplx-session-headers` plugin (byte-identical to host
   version) and the `mtplx-image-generation` plugin (an HTTP client for the
   host's image and video job services — see Media generation above; also
   shipped in this repo under `plugins/`). Use `--skip-image` to skip the
   media plugin
4. Writes `~/.config/opencode/opencode.jsonc` with all 6 providers and both
   plugins
5. Logs you in to Tailscale if needed, then verifies connectivity to the
   router and the host's image and video services

**Options:**
- `--fresh` — write a clean MTPLX-only config (preserves existing config as
  backup)
- Without `--fresh` — merges MTPLX providers into any existing config,
  preserving other providers

Re-run anytime to re-verify or repair.

## Install on Windows

Copy `mtplx-client-install.ps1` to your machine (clone this repo, scp, USB,
etc.), then open PowerShell 5.1+ (or PowerShell 7) as a regular user:

```powershell
Copy-Item mtplx-client-install.ps1 C:\Users\<user>\Downloads\
cd C:\Users\<user>\Downloads
.\mtplx-client-install.ps1 -Base "https://<host-tailnet-name>.ts.net" -Key "mtr_XXXXXXX"
```

**What it does** (in order):

1. Installs Tailscale (via winget) and logs in if needed
2. Downloads and extracts OpenCode for Windows
3. Installs the `mtplx-session-headers` plugin (byte-identical to host
   version) and the `mtplx-image-generation` plugin — image and video
   generation run on the host, so Windows gets them too (`-SkipImage`
   skips the media tools)
4. Writes `%USERPROFILE%\.config\opencode\opencode.jsonc` with all 6
   providers and both plugins
5. Logs you in to Tailscale if needed, then verifies connectivity to the
   router and the host's image and video services

**Options:**
- `-Fresh` — write a clean MTPLX-only config (preserves existing config as
  backup)
- Without `-Fresh` — merges MTPLX providers into any existing config,
  preserving other providers

Re-run anytime to re-verify or repair.

### Updating after the host changes models

The installer **discovers model IDs from the host at install time** instead
of shipping hardcoded values. If the host adds, removes, or renames models,
just re-run the same command — the script overwrites the MTPLX providers with
the discovered IDs and leaves any non-MTPLX providers untouched.

If the model IDs haven't changed (most of the time), re-running is a no-op and
harmless. You **don't need to do anything** if you already ran the installer —
your config is already correct.

---

## Using OpenCode

After installation, open a new terminal and run:

```bash
opencode
```

- Starts on **Qwen4 35B-A3B OpenUncensored** when your key may use it, else
  **Qwen4 35B-A3B**
- Switch models with `/models`
- Subagents use the same model as the main agent (it is already loaded)
- Ask for an image (e.g. "draw me a…") or a short clip (e.g. "animate
  this") — the agent uses the `generate_image` / `generate_video` tools,
  which run on the host; they are not router models. Video jobs take hours,
  so confirm with the agent before firing one.
- The first request to a model that is not loaded waits ~11 s while it
  loads. Later requests are fast.

Your API key and the host URL live in `~/.config/opencode/opencode.jsonc`
(`%USERPROFILE%\.config\opencode\opencode.jsonc` on Windows).

## Configuration Reference

All providers share these settings:

- **context**: per model, set by the installer to match the host (Qwen4 family 458752, Inkling 196608)
- **KV cache**: q8
- **output**: 16384
- **compaction**: `{ "auto": true, "buffer": "25%" }`

## Troubleshooting

### Windows: "is not digitally signed" / script will not run

Windows blocks scripts downloaded from the internet. Unblock this one file,
then run it as usual:

```powershell
Unblock-File .\mtplx-client-install.ps1
.\mtplx-client-install.ps1 -Update
```

Or bypass the policy for a single run, without changing any setting:
`powershell -ExecutionPolicy Bypass -File .\mtplx-client-install.ps1 -Update`.

### "Could not connect" / "NeedsLogin"

Open the Tailscale app and log in. The installer handles this automatically on
first run.

### 503 on model requests

The router may be processing a queued request or loading a model. Wait a
moment and retry.

### Key rejected (401)

If you replaced your key in the chat page (Settings → Key), run the installer again with the
new one. Otherwise the host admin may have revoked it: request a new key on the chat page.

Then re-run the client installer with the new key.

### Need help with the host side?

Router management, key creation, usage tracking, and Tailscale serve setup are
documented in the `mtplx-host` repo (`README.md`) — that's for the machine
running the models, not for you.
