# Memory, schedules and your home base

The models can remember things about you, run tasks on a schedule, and keep your chats
the same on every device. All of it lives on **your** machines. The shared host only runs
the models: it never stores your memory, your chats or your schedules.

Everything here is off until you turn it on. If you never touch it, nothing changes.

## Pick a level

| Level | You need | Memory | Schedules | Chats |
|---|---|---|---|---|
| **None** (default) | nothing | none | none | each device keeps its own |
| **Laptop only** | the client installer (memory); `mtplx-homebase-install.sh --laptop` for schedules (Mac only) | files on your computer; the chat page keeps its own in the browser | run while your Mac is awake | each device keeps its own |
| **Home base** | one always-on Mac or Windows PC of yours, on your own Tailscale, set up with `mtplx-homebase-install.sh` (Mac) or `mtplx-homebase-install.ps1` (Windows) | on that computer | run at any hour | the same on every device |

Two separate installers:

- **The client installer** (`mtplx-client-install.sh` / `.ps1`) goes on every computer you
  use the host from. All it adds for memory is the OpenCode memory plugin, which does
  nothing until you type `/memory on`. It installs no server and no background jobs.
- **The home base installer** (`mtplx-homebase-install.sh` for a Mac, `mtplx-homebase-install.ps1`
  for Windows) goes on the one computer you want as your home base, and nowhere else.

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

With a home base, type `/memory home https://<your-home-base>.<your-tailnet>.ts.net` (then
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

## Schedules

With a home base, add schedules in the chat page: ask in a chat with **Tools** on ("every weekday
at 7, give me…"), or use Settings → Home base → Add a schedule. You can also use `mtplx-assist` on the home
base itself (on Windows, in PowerShell: `python ~\.mtplx\bin\mtplx-assist schedule list`).
Without one, on a Mac, run `mtplx-homebase-install.sh --laptop` first: it installs
`mtplx-assist` but starts no home base. On Windows, schedules need a home base.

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

## Home base (an always-on Mac or Windows PC)

You need one computer that stays on, logged in to Tailscale on your own tailnet. Your other
devices must be on that tailnet too, unless you make the home base public (below). OpenCode
doesn't have to be installed on it.

1. Download `mtplx-homebase-install.sh` (from the same release as the client installer)
   and run it on that Mac (Windows: see "A Windows PC as your home base" below):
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

### A Windows PC as your home base

The same home base runs on Windows 10 or 11. Download `mtplx-homebase-install.ps1` from the
same release, open PowerShell (no need for "Run as administrator") and run:

```powershell
powershell -ExecutionPolicy Bypass -File .\mtplx-homebase-install.ps1
```

It asks the same questions as the Mac version, and takes `-Public`, `-Private`, `-NoServe`,
`-Yes`, `-Port N` and `-Uninstall`. What is different on Windows:

- **Python.** Windows has no Python of its own, so the installer installs Python 3.12 for
  your account (with winget, or from python.org) if it finds no Python 3.9 or later.
- **Starting it.** A Task Scheduler task in your account, "MTPLX home base", starts it when
  you log in and keeps it running, with no window. If a work or school policy forbids
  new tasks, it uses your Startup folder instead.
- **After a restart** it starts once you log in, as on a Mac. Windows Update restarts PCs on
  its own: Settings → Accounts → Sign-in options → "Use my sign-in info to automatically
  finish setting up after an update" logs you in after those.
- **Power.** The installer checks that the PC never sleeps while plugged in; if it does,
  set Settings → System → Power → Screen and sleep → "When plugged in, put my device to
  sleep after" to Never, or run `powercfg /change standby-timeout-ac 0`. To start again
  after a power cut, look for "Restore on AC power loss" in the PC's BIOS/UEFI settings.
- **Privacy.** `%USERPROFILE%\.mtplx` is limited to your account. Turn on Device encryption
  or BitLocker, the Windows version of FileVault; the installer says whether it is on.
- **Its log** is `%USERPROFILE%\.mtplx\logs\homebase.log`.
- **Schedules only in the home base.** There is no `--laptop` level on Windows.

### Without Tailscale on your phone (public home base)

`./mtplx-homebase-install.sh --public` (Windows: `-Public`) also puts the home base on the internet (Tailscale
Funnel), at the same address, so your phone and other devices reach it without Tailscale.
`--private` makes it tailnet-only again. What protects it then:

- It opens only with a code made from your key. That code is not the hash of your key the
  shared host stores, so even someone who could read the host's key list can't open it.
- 10 wrong keys from one device in 10 minutes lock that device out for 15 minutes.
- The connection is encrypted all the way to your home base; Tailscale can't read it.

The risk: anyone who gets your key (for example from a browser where you ticked "Remember
me") can read your memory and chats. On your tailnet only, they would also need one of your
devices. If your key leaks, ask the host admin for a new one and run the installer again.

With a home base, your memory, chat history and schedules live on it. Schedules run there
at any hour, and each result shows up in the chat page. You can add schedules
from the chat page too: ask for one in a chat with Tools on, or use Settings → Home base.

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

Turn on **Tools** (the button under the message box), then ask in your own words: "every weekday
half an hour after the market opens, give me option ideas", "check in on my breakfast, lunch and
dinner", "stop the daily option ideas", "move it to 6:45". The model suggests each schedule under
its reply, with the task each run will do:

    ⏰ Schedule "Lunch check-in": daily 13:23, with tools · results come to this chat
       Ask what I had for lunch and add it to my health log.
       [Add]  [Skip]

Nothing is set up until you press **Add**; the line then says when it runs next, with Undo. A
reply can suggest up to five. If there is no such line, nothing was scheduled, whatever the reply
says. It asks first because the agent reads web pages, and a page could try to talk it into adding
a schedule. Times are in the home base's time zone, and the model converts the times you give.
A schedule with the same name as one you have replaces it. There are no one-time runs ("tomorrow
at 3pm"): schedules repeat. Results come to the chat you asked in; say so if you want each one in
a new chat. Each run sees your saved profile and the notes its task is about, but not the chat's
earlier messages.

With Tools off the model can't schedule: it tells you to turn Tools on. Without a home base it
tells you it can't schedule anything, instead of pretending.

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

To remove it: `./mtplx-homebase-install.sh --uninstall` (Windows: `-Uninstall`). This:
- stops the home base and its schedule jobs (on Windows, its Task Scheduler task);
- removes `mtplx-assist`, `~/.mtplx/pylib` and the copy of your key;
- turns off the `tailscale serve` setting it added (and Funnel, if it was on).

Your memory, chats and schedules stay in `~/.mtplx`.

## A browser for the agent (bookings)

A home base on a Mac can also run a web browser that the agent (Tools on, in the chat page) uses
for you: to find a restaurant table and book it, look up hotel rooms, and the like. It is Google
Chrome on the home base, with a profile of its own, separate from your own Chrome. The home base
installer sets it up when Node.js and Google Chrome are installed there (`brew install node`; skip
it with `--no-browser`). It stays off until you turn it on.

1. Chat page → Settings → **Home base** → **Browser** → tick "Let the agent use the browser on my
   home base". This also adds it to Tools, as "Home browser".
2. Sign in to the sites you use, once: pick one under "Sign in to a site" and press **Open on home
   base**, then **Take over** (below) and sign in from the chat page, even on your phone. You can
   also sign in on the home base's own screen. The browser stays signed in.
3. In a chat with Tools on, ask: "Find a table for 2 this Friday around 7 near Hayes Valley on
   OpenTable, and book the best one."

### Watch it, or take over

The **Browser** button next to Tools (or **See the page** on the approval bar, or **Watch or take
over** in Settings) shows the browser's page in the chat page, about once a second. Watching
changes nothing: the agent keeps working.

Press **Take over** to use the page yourself: tap the picture to click there, type in the box under
it (tap the field on the page first; **Hide what I type** masks it for passwords, **Press Enter
after** sends a form), and use ‹, the address box, ▲ ▼ and the Tab ⌫ ⏎ keys. **Zoom** makes a
desktop page easier to read on a phone. A link that opens a new tab switches to it, and the tabs
show above the address. While you have control, the agent is told to wait, so you don't have to
press Stop. **Hand back to the agent** (or closing the panel) gives it back and leaves "carry on"
ready in the message box; send it and the agent looks at the page as you left it. The takeover
also ends by itself about 90 seconds after the panel stops asking (your phone locked). If you leave
the page on a site that isn't on the list, the agent's next step is pulled back from it.

What you type goes from the chat page straight to your home base and into the page, never through
the shared host, and the home base keeps no copy of it. The picture is a still image updated about
once a second, so it suits forms, sign-ins and picking a time, not video or dragging.

What it will and won't do:

- **It asks before booking.** Before any click that books, pays or cancels ("Complete
  reservation", "Pay", "Book now", "Cancel reservation"…, or OK on the page's own "Cancel your
  reservation?" box), the home base stops it. The agent tells
  you what it would book (place, date and time, party size, price, deposit, cancellation terms), a
  bar above the message box asks **Approve and continue** or **Decline**, and your devices with
  notifications on get one. An approval allows that one click, within 10 minutes.
- **Only the sites you allow.** The list starts with well-known booking sites (OpenTable, Resy,
  Tock, SevenRooms, Yelp, Airbnb, Booking.com, Hotels.com, Expedia, Marriott, Hilton, Hyatt, IHG,
  the major US airlines, Amtrak, Ticketmaster, Eventbrite, Recreation.gov, ClassPass, Mindbody,
  Calendly). Edit it under Settings → Home base → Browser. Other sites don't open, and a click
  that leads somewhere else is undone.
- **No secrets.** It is told never to type passwords or card numbers: sign in yourself (step 2),
  and keep cards saved in your accounts on those sites.
- **Fewer tools than a person.** It can open pages, read them, click, type and pick from lists,
  but cannot run scripts in a page, upload files or read the browser's network traffic.
- **The limit.** The home base knows a booking button by its name. A site whose last button just
  says "Continue" would not be stopped; the agent is still told to ask you first. Text on a web
  page can try to trick an agent, which is why it stays on your list of sites.

The agent itself runs on the shared host, so what it reads on those pages passes through the
host's model, like anything you type; the host keeps none of it. The browser is opened with a
browser key (`mtb_…`) that opens nothing else on your home base; **Reconnect to Tools** makes a
new one. Unticking the box closes Chrome. Uninstalling the home base deletes the browser, including
its sign-ins. Windows: not yet.

## Your key, and a new one

Keys are made in your own browser: on the chat page, **Request one** makes a key, shows it once
for you to save, and sends the host only a fingerprint of it; Lucky or Sourdough approve the
request without ever seeing the key. If your key was made for you before that (so someone else
has seen it), replace it: chat page → Settings → **Key** → **Replace my key**, from a device
connected to your home base. What happens:

- The browser makes a new key and shows it once; save it.
- Your home base learns the new key first (it accepts both while the swap happens), then
  switches to it once the host has, and **updates OpenCode on that computer too**: the key in
  the OpenCode config and in the MTPLX plugins. It switches only when the host confirms the new
  key replaced the key saved on that computer. If the page goes away halfway, or the home base
  is asleep or offline, it finishes by itself once it can reach the host; a swap the host never
  made is dropped after an hour.
- If the answer from the host is lost (the phone slept, the connection dropped), the page checks
  whether the new key works and keeps whichever key does; reload the page if it says it could not
  tell yet. Nothing is lost.
- Your other devices are told the key was replaced (your home base tells them too, without
  counting it as a wrong key); sign in there with the new one and that device keeps its own
  chats and settings.
- A home base that does not have your key saved (rare) cannot follow by itself: the page says so
  and lets you go ahead; then run the home base installer on it again with the new key.
- OpenCode on your other computers: run the installer again and paste the new key.
- If you approve key requests, your home base sends you a phone notification for each new one
  (when notifications are on), and the chat page shows a dot and the requests under Settings →
  Key.

## Who can see what

| | The shared host | Your home base |
|---|---|---|
| Your memory | only inside a chat request, like anything you type; never stored | stored |
| Your chats | never stored (a reply being written is kept, locked to your key, until it reaches you) | stored |
| Your schedules | each run is one background request under your key | stored, and it runs them |
| Notifications | not involved | sends them through your browser's push service, encrypted for your device; they hold a schedule's name and whether it worked |
| Your key | checks it on every request | needs it to run schedules; your devices open the home base with a code made from the key, never the key itself |
| Who can reach it | everyone with a key | your own Tailscale devices, with your key; with `--public`, anyone on the internet who has your key |

A home base is only as safe as its computer: turn on FileVault (Mac) or Device encryption /
BitLocker (Windows), and keep that account to yourself.

## Windows

The client installer adds the memory plugin on Windows too: `/memory on` in OpenCode, and
`/memory home <address>` to use a home base. A Windows PC can be the home base itself:
see "A Windows PC as your home base" above.

## For maintainers

- `plugins/mtplx-memory/index.js` is the OpenCode plugin. The client installers (`.sh`
  and `.ps1`) carry a copy of it.
- `mtplx-assist.py` is the schedules runner and the home base server (Python 3.9 or later,
  standard library, except for notifications: `cryptography` from `~/.mtplx/pylib`, or
  `MTPLX_PYLIB`). Only the home base installers (`mtplx-homebase-install.sh` and `.ps1`)
  carry a copy of it, so people who just use the host never get it. The `.ps1` keeps its
  UTF-8 BOM (Windows PowerShell 5.1 reads a file without one in the old code page).
- After editing either one, run `python3 embed.py`.
- `python3 mtplx-assist.py selftest` runs 205 offline checks: a fake host, a fake push
  service, a temporary `~/.mtplx`, the real home base server on a spare port, a stand-in
  for Playwright MCP behind the real browser guard, and the Windows-only rules that are plain
  functions. Without the `cryptography` package (set `MTPLX_PYLIB` to a folder that has it),
  it skips the notification checks and runs 187.
- The browser (search "the browser (home base)" in `mtplx-assist.py`): Playwright MCP
  (`PLAYWRIGHT_MCP`, pinned) runs as a child over stdio with `--no-webmcp` (pages cannot add
  tools), a profile in `~/.mtplx/browser/profile` and its outlines in `browser/out`. The home
  base serves `/browser/mcp` (streamable HTTP, JSON replies) opened with the browser key (its
  SHA-256 is in `homebase.json` `browser.key`). `Browser.call` is the guard: only
  `BROWSER_TOOLS` (no evaluate, run code, uploads, network or console tools, no file names);
  navigation and new tabs only to `browser.sites` (subdomains count), and a page that ends up
  elsewhere is left (back, else `about:blank`); targets must be refs (`e123`), so a click can be
  looked up in the page's outline; a click on a button matching `BOOK_RE` (or Enter / type with
  submit on a page showing a `BOOK_FORM_RE` button, or accepting a page's own confirm box whose
  message matches `DIALOG_RE`) needs `/api/browser/decide` from the owner
  first, one click per OK, within 10 minutes. Replies lose Playwright's code echo and links to
  files the agent cannot open. A clean stop (SIGTERM from launchd) closes Chrome; a stale child
  from an earlier run is stopped by `browser/child.pid`.
- A new key (`Home.rekey_*`; `/api/rekey`, `/api/rekey/confirm`, `/api/rekey/cancel`): the
  new key waits in `homebase.next-key` and its code in `homebase.json` `next_owner`, accepted
  alongside the owner's, until `rekey_confirm` sees the host accept it and confirm it replaced
  the owner's key as saved here (`GET /v1/key?prev=<sha256 of the old key>`; `owner_key()` finds
  the saved key whose home code is the owner's, and `rekey_start` refuses without one). Then
  every copy of the old key in the OpenCode config and `plugins/mtplx-*/*.js` is replaced (text
  replacement: comments and modes kept), `homebase.key` is written if it existed (or nothing
  else held the key), and the old code goes into `prev_owners` (last 3): it is answered "replaced"
  (401, `replaced: true`) and not counted as a wrong try. The scheduler retries every minute;
  after `REKEY_WAIT` (1 h) it drops the swap only if the host still takes the old key (and keeps
  waiting while the host cannot be reached or says the old key was replaced). `homebase.json`
  changes take `Locked(HB_CONF)`, as the browser settings do. `approver_tick` (every 5 min) asks the host for new key
  requests when this key is an approver and notifications are on; announced ids go in
  `key-requests-seen.json`.
- Take over (owner only, `/api/browser/view|take|release|act`): `Browser.view` / `act` run fixed
  snippets (`VIEW_JS`, `ACT_JS`) with Playwright's `browser_run_code_unsafe`, which the agent can
  never call (it is not in `BROWSER_TOOLS`). Typed text, keys (`TAKE_KEYS` only), places and
  addresses go in as JSON values. A picture is a JPEG at the page's CSS size, sent only when its
  hash changed. While `owner_until` is ahead (`TAKE_HOLD_S`, 90 s, renewed by each view or act),
  `Browser.call` answers the agent "the person has taken over". A tap that opens a tab selects it
  (`browser_tabs`), since Playwright keeps the old tab current. A fresh Chrome's first blank page
  cannot always be pictured, so `take` opens `about:blank` first and `view` answers `nopic`
  rather than failing. Nothing typed is logged.
- The host lets a key's connection reach a tailnet address only if it is that key's own home
  base: `home_base_proof` in `mtplx-host/mtplx_connect.py` asks `/api/info` with the key's home
  base code, and only names that passed are allowed (tailnet addresses only, never loopback or
  the LAN).
- Tested on 2026-12-10 with the real qwen4 through the guard: an OpenTable search (Friday, 7 PM,
  2 people, San Francisco: three real restaurants with their times, 1m 4s, 16 tool calls), and the
  OK on a stand-in booking page (stopped, approved, clicked once). Not tried on purpose: a real
  booking. Not yet tried: signing in to a site, the other sites, Windows.
- Windows code in `mtplx-assist.py` (search `WINDOWS`): file locks with `msvcrt.locking`
  instead of `flock`; data files read with `FILE_SHARE_DELETE` (`read_text`) and saved with
  a POSIX-semantics rename (`win_rename_over`), so a save never waits for readers, with
  `os.replace` retried as the fallback (without this, busy readers starved saves); the Task
  Scheduler task (`win_task_xml`: logon trigger and principal both name the person's own
  SID, which Windows allows without admin rights) or a Startup-folder `.cmd` if that is
  refused; `homebase.pid` so an update can stop a copy that Task Scheduler did not start;
  the log in `logs/homebase.log` (`pythonw.exe` has no console); the port held with
  `SO_EXCLUSIVEADDRUSE` and retried while busy; the IANA time zone from Windows' ICU;
  note names and agent file paths that Windows would read as devices, drives or streams
  refused. `home tailscale <tailscale.exe> <port>` gives the `.ps1` Tailscale's serve
  state as JSON, with the Mac installer's rules.
- Tested on 2026-12-10 on GitHub's Windows Server 2025 machines (`windows-latest`), with
  Windows PowerShell 5.1 and Python 3.9, 3.12 and 3.13: the selftest; locks and saves under
  contention; time zones; a full install, an update with schedules and an uninstall; and a
  standard (non-admin) account registering its own logon task. The test workflow lived on a
  temporary branch (`wintest-homebase`), not on `main`. Not tested there: Tailscale serve and
  Funnel (the `home tailscale` rules are the Mac installer's, checked on a Mac), a reboot and
  logon, and Windows 10.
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
