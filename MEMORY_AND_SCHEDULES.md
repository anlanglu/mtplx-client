# Memory, schedules and your home base

The models can remember things about you, run tasks on a schedule, and keep your chats
the same on every device. All of it lives on **your** machines. The shared host only runs
the models: it never stores your memory, your chats or your schedules.

Everything here is off until you turn it on. If you never touch it, nothing changes.

## Pick a level

| Level | You need | Memory | Schedules | Chats |
|---|---|---|---|---|
| **None** (default) | nothing | none | none | each device keeps its own |
| **Laptop only** | the client installer (memory); `mtplx-homebase-install.sh --laptop` for schedules | files on your computer; the chat page keeps its own in the browser | run while your Mac is awake | each device keeps its own |
| **Home base** | one always-on Mac of yours, on your own Tailscale, set up with `mtplx-homebase-install.sh` | on that Mac | run at any hour | the same on every device |

Two separate installers:

- **The client installer** (`mtplx-client-install.sh` / `.ps1`) goes on every computer you
  use the host from. All it adds for memory is the OpenCode memory plugin, which does
  nothing until you type `/memory on`. It installs no server and no background jobs.
- **The home base installer** (`mtplx-homebase-install.sh`, Mac only) goes on the one Mac
  you want as your home base, and nowhere else.

Moving up keeps everything: the chat page moves its browser memory to a home base the
first time it connects, and the files are the same format at every level.

## Memory in OpenCode

1. In OpenCode, type `/memory on`, then restart OpenCode.
2. Tell it what to remember: "remember that I prefer short answers", or "remember for my
   garden project that tomatoes are in bed 2".

With memory on, the agent loads your short profile once at the start of each conversation
and looks up a project note only when the task is about that project. A conversation keeps
the memory it started with, so the host can keep reusing its prompt cache. Things saved
during a conversation apply from the next one.

Your memory is plain text you can edit:

| File | What it is |
|---|---|
| `~/.mtplx/memory/profile.md` | who you are, how you like answers (1,600 characters at most) |
| `~/.mtplx/memory/notes/<name>.md` | one note per project: `# Title`, a blank line, then short facts |

`/memory status` shows where it lives and how full it is. `/memory off` (then restart)
starts conversations without it; nothing is deleted. Memory never keeps passwords or keys.

With a home base, type `/memory home https://<your-mac>.<your-tailnet>.ts.net` (then
restart) and OpenCode uses the memory there instead; `/memory home off` goes back to the
files on this computer. This works on Windows too.

## Memory on the chat page

Settings → **Memory**: tick "Use memory in new chats", write a few lines about yourself,
and add project notes. The **Memory** button next to the message box turns it on and off.
Under the first reply of a chat, "Used 2 memories" shows what it started with; you can
remove a wrong note right there.

## Schedules (on a Mac)

With a home base, add schedules in the chat page (Settings → Schedules), or with
`mtplx-assist` on the home base Mac. Without one, run `mtplx-homebase-install.sh --laptop`
on your Mac first: it installs `mtplx-assist` but starts no home base.

```sh
~/.mtplx/bin/mtplx-assist schedule add "weekdays 08:00" "Summarise this week's news about home batteries"
~/.mtplx/bin/mtplx-assist schedule list
~/.mtplx/bin/mtplx-assist schedule run <id>       # run it now
~/.mtplx/bin/mtplx-assist schedule results
~/.mtplx/bin/mtplx-assist schedule remove <id>
```

| When | Means |
|---|---|
| `daily 08:00`, `weekdays 7:30am`, `weekends 10:00` | that time on those days |
| `mon,thu 18:00` | those days only |
| `hourly`, `hourly :15` | every hour, on the hour or at :15 |
| `every 30m`, `every 2h` | every so often (15 minutes at least) |

Add `--tools` to let the task search the web and work with files (and use the MCP servers
you connected in the chat page's Settings for that model). Without it, the task is one
plain chat reply.

Scheduled tasks run in the host's background queue, so they never make a live chat wait.
Without a home base, launchd runs them while your Mac is awake (one missed while it slept
runs when it wakes), and macOS shows a notification when the result is ready.

## Home base (an always-on Mac)

You need one Mac that stays on, logged in to Tailscale on your own tailnet. Your other
devices must be on that tailnet too. OpenCode doesn't have to be installed on it.

1. Download `mtplx-homebase-install.sh` (from the same release as the client installer)
   and run it on that Mac:
   ```sh
   chmod +x mtplx-homebase-install.sh
   ./mtplx-homebase-install.sh
   ```
   It:
   - asks for your key once, unless the client installer already ran on this Mac;
   - installs `~/.mtplx/bin/mtplx-assist` and starts the home base, which listens on
     127.0.0.1 only;
   - offers to run `tailscale serve`, which makes the home base reachable from your own
     tailnet only. It never changes a serve setup that is already there;
   - checks the power settings below, and prints your home base's address,
     `https://<this-mac>.<your-tailnet>.ts.net`.
2. If the installer flagged them, change these settings in System Settings → Energy:
   turn on "Prevent automatic sleeping when the display is off" and "Start up automatically
   after a power failure". The home base runs in your user account, so after a restart it
   starts only once you log in. With FileVault on, the Mac waits at the password screen
   until then.
3. Use it from your devices:
   - the chat page: Settings → **Home base** → paste the address → Connect;
   - OpenCode on your other computers: `/memory home <address>`, then `/memory on`, and
     restart OpenCode;
   - OpenCode on the home base Mac itself: just `/memory on`. It reads the same files.

Re-run the installer any time to update `mtplx-assist`; your data stays.

With a home base, your memory, chat history and schedules live on it. Schedules run there
at any hour, and each result shows up in the chat page as a chat. You can add schedules
from the chat page too (Settings → Schedules).

Live chats never pass through the home base: they go straight to the shared host and
stream word by word, as before. A reply being written on your laptop can be followed live
on your phone. If the home base is off, chats still work; memory and syncing pause until
it is back.

To remove it: `./mtplx-homebase-install.sh --uninstall`. This:
- stops the home base and its schedule jobs;
- removes `mtplx-assist` and the copy of your key;
- turns off the `tailscale serve` setting it added.

Your memory, chats and schedules stay in `~/.mtplx`.

## Who can see what

| | The shared host | Your home base |
|---|---|---|
| Your memory | only inside a chat request, like anything you type; never stored | stored |
| Your chats | never stored (a reply being written is kept, locked to your key, until it reaches you) | stored |
| Your schedules | each run is one background request under your key | stored, and it runs them |
| Your key | checks it on every request | needs it to run schedules; your devices open the home base with a hash of the key, never the key itself |
| Who can reach it | everyone with a key | only your own Tailscale devices, and only with your key |

A home base is only as safe as its Mac: turn on FileVault and keep the Mac account to yourself.

## Windows

The client installer adds the memory plugin on Windows too: `/memory on` in OpenCode, and
`/memory home <address>` to use a home base. The home base itself, and schedules, need a
Mac for now.

## For maintainers

- `plugins/mtplx-memory/index.js` is the OpenCode plugin. The client installers (`.sh`
  and `.ps1`) carry a copy of it.
- `mtplx-assist.py` is the schedules runner and the home base server (stdlib only,
  system Python 3.9). Only `mtplx-homebase-install.sh` carries a copy of it, so people
  who just use the host never get it.
- After editing either one, run `python3 embed.py`.
- `python3 mtplx-assist.py selftest` runs 74 offline checks: a fake host, a temporary
  `~/.mtplx`, and the real home base server on a spare port.
- Test the home base installer without touching launchd or Tailscale:
  `HOME=<scratch> MTPLX_NO_LAUNCHD=1 ./mtplx-homebase-install.sh --no-serve`.
- The memory tools are plain tool calls (`options: {codemode: false}`). OpenCode 2.4.5
  otherwise hides plugin tools behind Code Mode's `search`, and the agent would rarely
  load the profile.
- Note format, size limits and the matching rule (words of 3+ letters and CJK character
  pairs; a title word counts three times) are the same in the plugin, `mtplx-assist.py`
  and the chat page (`timeshare-website/chat.js`). Change all three together.
