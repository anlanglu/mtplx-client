// MTPLX resumable chat (opt-in), part of the mtplx-session-headers plugin.
//
// Off by default. `/resumable on` makes the host run each chat reply as a
// "resumable job": if your connection drops (laptop asleep, network blip) the
// reply keeps being written on the host and OpenCode reattaches to it when it
// retries, instead of starting the reply over. Nothing about OpenCode's config
// changes: the switch is a small state file, ~/.mtplx/client-state.json.
//
//   /resumable on | off | status   turn it on or off (off = exactly as before)
//   /background                    "I am stepping away": the reply being
//                                  written finishes on the host even if you do
//                                  not come back within 2 minutes
//   Esc                            stops the reply on the host at once
//
// Intent is never guessed from a closed connection: Esc is seen as OpenCode's
// own `session.execution.interrupted` event (reason "user") and sent to the host
// as an explicit cancel. A drop with neither signal gets the host's 2-minute
// reconnect window, then the job is cancelled and its memory freed.
//
// While on, each primary model request carries `x-mtplx-resume: auto`; the host
// derives the retry key from the session id header and the request body, so a
// retry of the same request reattaches and the next step of the turn does not.
// A host that does not know the header ignores it.
//
// OpenCode 2.4 gives server plugins no quiet way to talk to the user, but the
// message of an error thrown by a command is shown in the conversation, so the
// commands confirm that way (it looks like an error banner; nothing is wrong).
//
// The MTPLX installer replaces __MTPLX_BASE__ and __MTPLX_KEY__ when it writes
// this file. Left in place, the commands say so and the header is not sent.
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";

const BASE = "__MTPLX_BASE__"; // e.g. https://host.tailnet.ts.net
const KEY = "__MTPLX_KEY__";   // your mtr_... API key
const STATE_FILE = path.join(os.homedir(), ".mtplx", "client-state.json");

const configured = () => !BASE.includes("__MTPLX_") && !KEY.includes("__MTPLX_");

function readState() {
  try {
    return JSON.parse(readFileSync(STATE_FILE, "utf8")) || {};
  } catch {
    return {};
  }
}

function writeResumable(on) {
  const state = readState();
  state.resumable = on;
  mkdirSync(path.dirname(STATE_FILE), { recursive: true });
  writeFileSync(STATE_FILE, JSON.stringify(state, null, 2) + "\n");
}

const isOn = () => readState().resumable === true;

// POST /v1/chat/jobs/<action> {session} -> the job ids it touched.
async function control(action, session) {
  const res = await fetch(`${BASE}/v1/chat/jobs/${action}`, {
    method: "POST",
    headers: { Authorization: `Bearer ${KEY}`, "Content-Type": "application/json" },
    body: JSON.stringify({ session }),
    signal: AbortSignal.timeout(15000),
  });
  if (!res.ok) throw new Error(`the host answered HTTP ${res.status}`);
  const body = await res.json();
  return Array.isArray(body.jobs) ? body.jobs : [];
}

const say = (text) => {
  throw new Error("[mtplx] " + text);
};

export async function setupResumable(ctx, providerIDs) {
  // 1. Ask the host for a resumable job on every primary chat request.
  const header = (event) => {
    if (event.kind === "primary" && configured() && isOn()) {
      event.headers["x-mtplx-resume"] = "auto";
    }
  };
  for (const providerID of providerIDs) {
    await ctx.session.hook("model.request", header, { providerID });
  }

  // 2. Esc: OpenCode reports the interrupt with reason "user"; tell the host
  //    explicitly so it does not have to guess from the closed connection.
  (async () => {
    try {
      for await (const event of ctx.event.subscribe()) {
        if (
          event.type === "session.execution.interrupted" &&
          event.data?.reason === "user" &&
          event.data?.sessionID &&
          configured() &&
          isOn()
        ) {
          control("cancel", event.data.sessionID).catch(() => {});
        }
      }
    } catch {
      // the event stream ended; the commands and the header still work
    }
  })();

  // 3. Commands (they run in the plugin; no model request is made).
  await ctx.command.transform((editor) => {
    editor.add({
      name: "resumable",
      description: "on | off | status: keep replies alive on the host if your connection drops",
      execute: async ({ prompt }) => {
        const arg = String(prompt?.text ?? "").trim().toLowerCase();
        if (!configured()) {
          say("resumable chat is not set up: run the MTPLX client installer again (it fills in this host's address and your key).");
        }
        if (arg === "on") {
          writeResumable(true);
          say(
            "resumable chat is ON. If your connection drops, the reply keeps being written on the host and OpenCode picks it up when it reconnects. " +
              "Esc stops it at once. /background keeps it going while you are away. The host keeps the (locked) reply for up to 2 hours. /resumable off turns this off.",
          );
        }
        if (arg === "off") {
          writeResumable(false);
          say("resumable chat is OFF: replies behave exactly as before.");
        }
        if (arg === "" || arg === "status") {
          say(`resumable chat is ${isOn() ? "ON" : "OFF"}. Use /resumable on or /resumable off.`);
        }
        say(`unknown option "${arg}". Use /resumable on, /resumable off or /resumable status.`);
      },
    });
    editor.add({
      name: "background",
      description: "let the reply being written finish on the host while you are away",
      execute: async ({ sessionID }) => {
        if (!configured()) say("not set up: run the MTPLX client installer again.");
        if (!isOn()) say("turn resumable chat on first with /resumable on.");
        let jobs;
        try {
          jobs = await control("background", sessionID);
        } catch (e) {
          say(`could not reach the host (${String(e.message || e).slice(0, 120)}).`);
        }
        if (jobs.length === 0) {
          say("nothing to keep: no reply is being written for this session right now.");
        }
        say(
          "OK. This reply will finish on the host even if you are away for more than 2 minutes. " +
            "OpenCode picks it up when it reconnects (the host keeps the locked reply for up to 2 hours).",
        );
      },
    });
  });
}
