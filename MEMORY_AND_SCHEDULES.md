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

Moving up keeps everything: when a browser connects to a home base, the chat page adds that
browser's memory to it (skipping lines it already has), and the files are the same format at
every level.

## Memory in OpenCode

1. In OpenCode, type `/memory on`, then restart OpenCode.
2. Tell it what to remember: "remember that I prefer short answers", or "remember for my
   garden project that tomatoes are in bed 2".

It also saves on its own when it learns something lasting: who you are, how you like
answers, or an ongoing project and its decisions, including things it finds with its tools.
Each time, it tells you in one line what it saved, so you can say "forget that". It doesn't
save one-off requests, and it never saves passwords or keys. A fact that is
already saved is never saved twice.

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

Settings → **Memory**: tick "Use memory in new chats", or use the **Memory** button next to
the message box. There is nothing to fill in: memory is handled in the chat, the same way as
in OpenCode. The model saves what you ask it to remember and lasting facts it learns; each
save shows under its reply ("Saved to your profile: …") with **Undo**, and "forget that I'm
vegetarian" removes it, also with Undo. Settings shows how much is saved. Under the first
reply of a chat, "Used 2 memories" shows what it started with.

Without a home base, the chat page keeps memory only in that browser. Your other devices
don't see it, and it's lost if the browser's data for the site is cleared (Safari also clears
it after about 7 days without a visit). Settings says so. With a home base, every device
shares it.

## Schedules (on a Mac)

With a home base, add schedules in the chat page: just ask in a chat ("every weekday at 7, give
me…"), or use Settings → Home base → Add a schedule. You can also use `mtplx-assist` on the home
base Mac. Without one, run `mtplx-homebase-install.sh --laptop`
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
| `monthly 5 19:00`, `monthly` | day 5 of every month at 19:00; `monthly` alone is day 1 at midnight |
| `hourly`, `hourly :15` | every hour, on the hour or at :15 |
| `every 30m`, `every 2h` | every so often (15 minutes at least) |

Add `--tools` to let the task search the web and work with files (and use the MCP servers
you connected in the chat page's Settings for that model). Without it, the task is one
plain chat reply.

Scheduled tasks run in the host's background queue, so they never make a live chat wait.
Without a home base, launchd runs them while your Mac is awake (one missed while it slept
runs when it wakes), and macOS shows a notification when the result is ready. A home base
can notify your phone and other devices instead (see "Notifications when a schedule
finishes" below).

## Home base (an always-on Mac)

You need one Mac that stays on, logged in to Tailscale on your own tailnet. Your other
devices must be on that tailnet too, unless you make the home base public (below). OpenCode
doesn't have to be installed on it.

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
   - asks whether to put it on the internet too (default no; see below);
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

### Without Tailscale on your phone (public home base)

`./mtplx-homebase-install.sh --public` also puts the home base on the internet (Tailscale
Funnel), at the same address, so your phone and other devices reach it without Tailscale.
`--private` makes it tailnet-only again. What protects it then:

- It opens only with a code made from your key. That code is not the hash of your key the
  shared host stores, so even someone who could read the host's key list can't open it.
- 10 wrong keys from one device in 10 minutes lock that device out for 15 minutes.
- The connection is encrypted all the way to your Mac; Tailscale can't read it.

The risk: anyone who gets your key (for example from a browser where you ticked "Remember
me") can read your memory and chats. On your tailnet only, they would also need one of your
devices. If your key leaks, ask the host admin for a new one and run the installer again.

With a home base, your memory, chat history and schedules live on it. Schedules run there
at any hour, and each result shows up in the chat page. You can add schedules
from the chat page too: ask for one in a chat, or use Settings → Home base.

### Where results go

Each schedule sends its results either to **a new chat each time** (named after the schedule)
or to **one chat you pick**, such as your "Day trading" chat for daily option ideas. There, each
run adds a folded "⏰ Daily option ideas · scheduled run" message with the task, followed by
the result, so you can ask about it right there. The model sees those messages too, and knows
the schedule ran them rather than you.

- To change it: Settings → **Home base**, then **Results go to** under the schedule. The list
  shows your pinned chats first, then recent ones.
- A schedule you ask for in a chat sends its results to that chat, unless you ask for each
  result in a chat of its own.
- If you delete that chat, the next result makes a new chat, and the schedule goes back to
  "a new chat each time".
- If you are typing in that chat when a result arrives, nothing is lost: the result appears
  after your messages.
- A home base installed with version 2026-12-10-1010 or older needs the installer run
  again for this. Until then, every result is a new chat and Settings shows no picker.

### Asking for a schedule in a chat

In the chat page, with a home base connected, ask in your own words: "every weekday half an
hour after the market opens, give me option ideas", "stop the daily option ideas", "move it to
6:45". The model sets it up and a line under its reply shows what happened, with Undo:

    ⏰ Scheduled "Daily option ideas": weekdays 07:00, with tools · results come to this chat · next Fri 7:00 AM   Undo

If you don't see that line, nothing was scheduled. Times are in the home base's time zone, and
the model converts the times you give. Asking again with the same name replaces that schedule.
There are no one-time runs ("tomorrow at 3pm"): schedules repeat. Results come to the chat you
asked in; say so if you want each one in a new chat. Each run sees your saved profile and the
notes its task is about, but not the chat's earlier messages.

Without a home base, the model is told it can't schedule anything, so it says so instead of
pretending. The host's agent (Tools on) has no way to schedule anything either: only that line
under the reply means a schedule exists.

### Notifications when a schedule finishes

A home base can notify your phone or computer when a schedule finishes, even with the chat
page closed. Tap the notification and the chat page opens that result.

1. **iPhone or iPad only:** open the chat page in Safari, tap Share → **Add to Home Screen**,
   then open the chat from that new icon. Apple allows notifications only there. That copy
   has its own storage, so sign in and connect your home base again in it.
2. In the chat page: Settings → **Home base** → tick **Notify this device when a schedule
   finishes**, and allow notifications when the browser asks.
3. **Send a test notification** checks it.

Do this on each device you want notified. Settings lists the other devices that get them, with
a button to remove each one. Signing out turns them off on that device.

What a notification shows: the schedule's name and whether it worked ("⏰ Card statements ·
Done. Tap to read the result."), never the result itself. It goes through your browser's push
service (Apple, Google or Mozilla). The home base encrypts it for your device, so that service
can't read it.

The home base installer adds what this needs: Python's `cryptography` package, from PyPI,
in `~/.mtplx/pylib`. A home base set up before 2026-12-10 needs the installer run again. If
the download fails, notifications stay off; everything else works.

Live chats never pass through the home base: they go straight to the shared host and
stream word by word, as before. A reply being written on your laptop can be followed live
on your phone. If the home base is off, chats still work; memory and syncing pause until
it is back.

To remove it: `./mtplx-homebase-install.sh --uninstall`. This:
- stops the home base and its schedule jobs;
- removes `mtplx-assist`, `~/.mtplx/pylib` and the copy of your key;
- turns off the `tailscale serve` setting it added (and Funnel, if it was on).

Your memory, chats and schedules stay in `~/.mtplx`.

## Who can see what

| | The shared host | Your home base |
|---|---|---|
| Your memory | only inside a chat request, like anything you type; never stored | stored |
| Your chats | never stored (a reply being written is kept, locked to your key, until it reaches you) | stored |
| Your schedules | each run is one background request under your key | stored, and it runs them |
| Notifications | not involved | sends them through your browser's push service, encrypted for your device; they hold a schedule's name and whether it worked |
| Your key | checks it on every request | needs it to run schedules; your devices open the home base with a code made from the key, never the key itself |
| Who can reach it | everyone with a key | your own Tailscale devices, with your key; with `--public`, anyone on the internet who has your key |

A home base is only as safe as its Mac: turn on FileVault and keep the Mac account to yourself.

## Windows

The client installer adds the memory plugin on Windows too: `/memory on` in OpenCode, and
`/memory home <address>` to use a home base. The home base itself, and schedules, need a
Mac for now.

## For maintainers

- `plugins/mtplx-memory/index.js` is the OpenCode plugin. The client installers (`.sh`
  and `.ps1`) carry a copy of it.
- `mtplx-assist.py` is the schedules runner and the home base server (system Python 3.9,
  standard library, except for notifications: `cryptography` from `~/.mtplx/pylib`, or
  `MTPLX_PYLIB`). Only `mtplx-homebase-install.sh` carries a copy of it, so people who just
  use the host never get it.
- After editing either one, run `python3 embed.py`.
- `python3 mtplx-assist.py selftest` runs 122 offline checks: a fake host, a fake push
  service, a temporary `~/.mtplx`, and the real home base server on a spare port. Without
  the `cryptography` package (set `MTPLX_PYLIB` to a folder that has it), it skips the
  notification checks and runs 104.
- A schedule's `chat` names the chat its results go to ("" means a new chat each run;
  `PUT /api/schedules/<id>` changes it). The home base adds the task (marked `sched`) and
  the result to the end of that chat and lists their ids in the chat's `schedIds`. Chats
  are otherwise last-writer-wins by `updated`. A device saving a newer copy that has never
  had those ids (it was busy in the chat) gets them merged back in, not dropped; the reply
  says `"merged": true` and the page fetches the merged copy. A copy that had them and
  removed them keeps them removed.
- Notifications are Web Push: RFC 8291 encryption (checked against the RFC's own example)
  and VAPID (RFC 8292). The signing key is `~/.mtplx/vapid.json` (600) and devices are in
  `~/.mtplx/push.json`; the home base sends only to Apple's, Google's, Mozilla's and
  Microsoft's push services. A device its browser dropped (404/410) is forgotten. The chat
  page side is `timeshare-website/chat.js` (search "notifications") and `chat-sw.js`.
- Test the home base installer without touching launchd or Tailscale:
  `HOME=<scratch> MTPLX_NO_LAUNCHD=1 ./mtplx-homebase-install.sh --no-serve`.
- Devices open the home base with `SHA-256("mtplx-home:" + key)` (`home_token` in
  `mtplx-assist.py`, `homeToken` in the plugin, `S.homeToken` in `chat.js`), never the plain
  SHA-256 of the key: the host stores that in `router-keys.json`. A home base set up before
  2026-12-09's update switches itself over when it starts; an out-of-date page or plugin
  gets "update needed" and is not counted as a wrong try.
- The memory tools are plain tool calls (`options: {codemode: false}`). OpenCode 2.4.5
  otherwise hides plugin tools behind Code Mode's `search`, and the agent would rarely
  load the profile.
- Note format, size limits, the matching rule (words of 3+ letters and CJK character
  pairs; a title word counts three times) and the save rule (a fact already saved as a
  `- fact` line is skipped) are the same in the plugin, `mtplx-assist.py` and the chat page
  (`timeshare-website/chat.js`). Change all three together.
- The chat page has no tool calls in plain chat, so its model saves by ending a reply with
  `<remember>fact</remember>` (or `note="…"`) or `<forget>words</forget>`. The page hides
  the tags, applies them once when the reply finishes on the device that sent it, and shows
  each with Undo. Scheduled tasks get the memory but no saving instructions.
