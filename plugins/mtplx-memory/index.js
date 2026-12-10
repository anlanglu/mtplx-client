// MTPLX memory (opt-in): things you ask the agent to remember, kept on YOUR machine.
//
// Off by default. `/memory on` (then restart OpenCode) gives the agent four tools:
//
//   memory_recall   once, before its first reply in a conversation: your short profile
//                   and the names of your project notes
//   memory_search   the project notes that match a task, only when it is related
//   memory_save     add a fact: when you ask it to remember something, and on its own when
//                   you tell it something lasting about you or a project, never what it only
//                   looked up with tools (it tells you in one line each time: "forget that")
//   memory_forget   remove a fact or a whole note
//
// Where memory lives: plain files you can edit by hand, ~/.mtplx/memory/profile.md and
// ~/.mtplx/memory/notes/<name>.md on this computer, or on your home base after
// `/memory home https://<machine>.<tailnet>.ts.net` (saved in ~/.mtplx/client-state.json).
// A home base is set up separately, with mtplx-homebase-install.sh on an always-on Mac;
// this plugin only talks to it. The shared host never stores memory: a note reaches it
// only inside a chat, like anything you type, and it is gone when the request ends.
//
// Speed rule: memory_recall's answer becomes part of the conversation, so the profile a
// conversation started with stays the same until it ends and the host keeps reusing its
// prompt cache. memory_save changes therefore apply from the next conversation.
//
// The home base is asked with a code made from your key (SHA-256 of "mtplx-home:" + key),
// never the key itself, so your key still goes only to the shared host. It is not the plain
// hash of the key, because the host stores that, and a home base may be on the internet. The MTPLX installer fills in KEY below
// (it is only needed for a home base; memory on this computer works without it).
import { createHash } from "node:crypto";
import { mkdirSync, readdirSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";

import { Plugin } from "@opencode/plugin";

const KEY = "__MTPLX_KEY__"; // your mtr_... key (only its hash leaves this computer)
const STATE_FILE = path.join(os.homedir(), ".mtplx", "client-state.json");
const MEM_DIR = path.join(os.homedir(), ".mtplx", "memory");
const NOTES_DIR = path.join(MEM_DIR, "notes");
const PROFILE_FILE = path.join(MEM_DIR, "profile.md");
const PROFILE_MAX = 1600; // characters, about 400 tokens: under 1% of a typical request
const NOTE_MAX = 4000;
const SECRET = /mtr_[A-Za-z0-9_-]{8,}|sk-[A-Za-z0-9_-]{16,}|ghp_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY|\b(password|passwd|passcode|pin)\s*[:=]/i;

function readState() {
  try {
    return JSON.parse(readFileSync(STATE_FILE, "utf8")) || {};
  } catch {
    return {};
  }
}
function writeState(change) {
  const state = Object.assign(readState(), change);
  mkdirSync(path.dirname(STATE_FILE), { recursive: true });
  writeFileSync(STATE_FILE, JSON.stringify(state, null, 2) + "\n", { mode: 0o600 });
}
const memoryOn = () => readState().memory === true;
const homeBase = () => {
  const u = String(readState().homeBase || "").trim().replace(/\/+$/, "");
  return /^https?:\/\/[^\s/]+$/i.test(u) ? u : "";
};
const homeToken = () => createHash("sha256").update("mtplx-home:" + KEY).digest("hex");
const keySet = () => !KEY.includes("__MTPLX_");

// ------------------------------------------------------------------ note format
// A note file: "# Title" on the first line, a blank line, then short facts ("- ...").
// The same format is used by the home base (mtplx-assist.py) and the chat page.

function slugify(title) {
  const s = String(title || "")
    .normalize("NFKC")
    .toLowerCase()
    .replace(/[^\p{L}\p{N}]+/gu, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 60)
    .replace(/-+$/, "");
  return s || "note";
}
function parseNote(slug, text) {
  const lines = String(text || "").replace(/\r\n/g, "\n").split("\n");
  let title = slug;
  if (lines[0] && lines[0].startsWith("# ")) {
    title = lines.shift().slice(2).trim() || slug;
    while (lines.length && !lines[0].trim()) lines.shift();
  }
  return { slug, title, text: lines.join("\n").trim() };
}
const noteFile = (n) => `# ${n.title}\n\n${n.text.trim()}\n`;
// A save skips a fact that is already a line ("- fact", ignoring case and spacing).
const hasFact = (text, fact) =>
  String(text || "").split("\n").some((l) => l.replace(/\s+/g, " ").trim().toLowerCase() === `- ${fact}`.toLowerCase());

// Words for matching: Latin words of 3+ letters (a few common ones dropped) and
// pairs of neighbouring CJK characters. Title words count three times.
const STOP = new Set("the and for with that this from have what your about into when where which will would could should there their them they then than been were are was our you its not but can how why who all any some just also more most very much".split(" "));
function tokens(text) {
  const out = new Set();
  const s = String(text || "").normalize("NFKC").toLowerCase();
  for (const w of s.match(/[\p{L}\p{N}]+/gu) || []) {
    if (/\p{Script=Han}|\p{Script=Hiragana}|\p{Script=Katakana}|\p{Script=Hangul}/u.test(w)) {
      const chars = [...w];
      if (chars.length === 1) out.add(chars[0]);
      for (let i = 0; i + 1 < chars.length; i++) out.add(chars[i] + chars[i + 1]);
    } else if (w.length >= 3 && !STOP.has(w)) out.add(w);
  }
  return out;
}
function score(query, note) {
  const q = tokens(query);
  const t = tokens(note.title), b = tokens(note.text);
  let n = 0;
  for (const w of q) n += (t.has(w) ? 3 : 0) + (b.has(w) ? 1 : 0);
  return n;
}

// ------------------------------------------------------------------ local store

function readProfile() {
  try {
    return readFileSync(PROFILE_FILE, "utf8").trim();
  } catch {
    return "";
  }
}
function atomicWrite(file, text) {
  mkdirSync(path.dirname(file), { recursive: true });
  const tmp = `${file}.tmp-${process.pid}`;
  writeFileSync(tmp, text, { mode: 0o600 });
  renameSync(tmp, file);
}
function listNotes() {
  let names = [];
  try {
    names = readdirSync(NOTES_DIR).filter((f) => f.endsWith(".md") && !f.startsWith("."));
  } catch {
    return [];
  }
  return names
    .map((f) => {
      const slug = f.slice(0, -3);
      try {
        const file = path.join(NOTES_DIR, f);
        return { ...parseNote(slug, readFileSync(file, "utf8")), updated: statSync(file).mtimeMs };
      } catch {
        return null;
      }
    })
    .filter(Boolean)
    .sort((a, b) => a.title.localeCompare(b.title));
}
function findNote(notes, name) {
  const slug = slugify(name);
  const low = String(name || "").trim().toLowerCase();
  return notes.find((n) => n.slug === slug) || notes.find((n) => n.title.toLowerCase() === low) || null;
}

const local = {
  async all() {
    return { profile: readProfile(), notes: listNotes() };
  },
  async save(fact, note) {
    if (!note) {
      const cur = readProfile();
      if (hasFact(cur, fact)) return { ok: true, where: "your profile", already: true };
      const next = (cur ? cur + "\n" : "") + `- ${fact}`;
      if (next.length > PROFILE_MAX) return { ok: false, full: "profile" };
      atomicWrite(PROFILE_FILE, next + "\n");
      return { ok: true, where: "your profile" };
    }
    const n = findNote(listNotes(), note) || { slug: slugify(note), title: String(note).trim(), text: "" };
    if (hasFact(n.text, fact)) return { ok: true, where: `the note "${n.title}"`, already: true };
    const text = (n.text ? n.text + "\n" : "") + `- ${fact}`;
    if (text.length > NOTE_MAX) return { ok: false, full: n.title };
    atomicWrite(path.join(NOTES_DIR, `${n.slug}.md`), noteFile({ ...n, text }));
    return { ok: true, where: `the note "${n.title}"` };
  },
  async forget(match, note) {
    const m = String(match || "").trim().toLowerCase();
    if (note) {
      const n = findNote(listNotes(), note);
      if (!n) return { removed: 0, missing: note };
      const file = path.join(NOTES_DIR, `${n.slug}.md`);
      if (!m) {
        rmSync(file, { force: true });
        return { removed: 1, deleted: n.title };
      }
      const keep = n.text.split("\n").filter((l) => !l.toLowerCase().includes(m));
      const removed = n.text.split("\n").length - keep.length;
      if (removed) atomicWrite(file, noteFile({ ...n, text: keep.join("\n") }));
      return { removed };
    }
    if (!m) return { removed: 0 };
    const lines = readProfile().split("\n");
    const keep = lines.filter((l) => !l.toLowerCase().includes(m));
    if (keep.length !== lines.length) atomicWrite(PROFILE_FILE, keep.join("\n").trim() + "\n");
    return { removed: lines.length - keep.length };
  },
};

// ------------------------------------------------------------------ home base store

async function hb(method, route, body) {
  if (!keySet()) throw new Error("the MTPLX installer has not filled in your key: run it again");
  const res = await fetch(homeBase() + route, {
    method,
    headers: { Authorization: `Bearer ${homeToken()}`, "Content-Type": "application/json" },
    body: body ? JSON.stringify(body) : undefined,
    signal: AbortSignal.timeout(8000),
  });
  if (res.status === 429) throw new Error("the home base locked out this computer for 15 minutes after wrong keys");
  if (res.status === 401 || res.status === 403) {
    const why = await res.json().catch(() => ({}));
    throw new Error(why?.update ? "the MTPLX plugin is out of date: run the client installer with --update"
                                : "the home base did not accept this key");
  }
  if (!res.ok) throw new Error(`the home base answered HTTP ${res.status}`);
  return res.json();
}
const remote = {
  all: () => hb("GET", "/api/memory"),
  save: (fact, note) => hb("POST", "/api/memory/save", { fact, note: note || "" }),
  forget: (match, note) => hb("POST", "/api/memory/forget", { match: match || "", note: note || "" }),
};
const store = () => (homeBase() ? remote : local);
const where = () => (homeBase() ? `your home base (${homeBase()})` : "~/.mtplx/memory on this computer");

async function guarded(fn) {
  try {
    return await fn();
  } catch (e) {
    const why = String(e?.message || e).slice(0, 160);
    return {
      content: homeBase()
        ? `Memory is unavailable: ${why}. Carry on without it; do not retry in this conversation.`
        : `Memory is unavailable (${why}). Carry on without it.`,
    };
  }
}

const say = (text) => {
  // OpenCode 2.4 shows a command's thrown message in the conversation (error-styled)
  throw new Error("[mtplx] " + text);
};

// /memory home <address> | off: use a home base from this computer (any OS), or stop.
async function homeCommand(arg) {
  const url = String(arg || "").trim().replace(/\/+$/, "");
  if (!url) {
    say(
      homeBase()
        ? `this computer uses your home base at ${homeBase()}. /memory home off goes back to ~/.mtplx/memory on this computer.`
        : "memory is in ~/.mtplx/memory on this computer. To use your home base instead: /memory home https://<computer>.<tailnet>.ts.net"
    );
  }
  if (/^(off|none)$/i.test(url)) {
    writeState({ homeBase: "" });
    say("this computer no longer uses a home base: memory is in ~/.mtplx/memory again (what is on the home base stays there). Restart OpenCode to apply it.");
  }
  if (!/^https:\/\/[^\s/]+$/i.test(url)) say("give the address like https://<computer>.<tailnet>.ts.net");
  if (!keySet()) say("the MTPLX installer has not filled in your key: run it again");
  let res, info;
  try {
    res = await fetch(url + "/api/info", {
      headers: { Authorization: `Bearer ${homeToken()}` },
      signal: AbortSignal.timeout(10000),
    });
    info = await res.json().catch(() => ({}));
  } catch (e) {
    say(`could not reach ${url} (${String(e?.message || e).slice(0, 100)}). Is this computer on the same tailnet as your home base, and is it on?`);
  }
  if (res.status === 429) say("that home base locked out this computer for 15 minutes after wrong keys");
  if (res.status === 401 || res.status === 403) {
    say(info?.update ? "that home base needs this plugin's latest version: run the client installer with --update"
                     : "that home base did not accept your key: it belongs to someone else, or it needs updating (run mtplx-homebase-install.sh on it again)");
  }
  if (!res.ok || info?.app !== "mtplx-home") say(`${url} is not an MTPLX home base (it answered HTTP ${res.status})`);
  writeState({ homeBase: url });
  say(`this computer now uses your home base at ${url}. Restart OpenCode to apply it.${memoryOn() ? "" : " Memory itself is still off: /memory on."}`);
}

export default Plugin.define({
  id: "mtplx.memory",
  async setup(ctx) {
    await ctx.command.transform((editor) => {
      editor.add({
        name: "memory",
        description: "on | off | status | home <address>: let the agent remember things about you, kept on your machines",
        execute: async ({ prompt }) => {
          const words = String(prompt?.text ?? "").trim().split(/\s+/);
          const arg = (words[0] || "").toLowerCase();
          if (arg === "home") await homeCommand(words.slice(1).join(" "));
          if (arg === "on") {
            writeState({ memory: true });
            say(`memory is ON. Restart OpenCode to load the memory tools. It lives in ${where()}; the shared host never stores it.`);
          }
          if (arg === "off") {
            writeState({ memory: false });
            say("memory is OFF. Restart OpenCode and new conversations start without it. Nothing was deleted.");
          }
          if (arg === "" || arg === "status") {
            let detail = "";
            try {
              const m = await store().all();
              detail = ` Profile: ${m.profile.length} of ${PROFILE_MAX} characters; ${m.notes.length} project note(s).`;
            } catch (e) {
              detail = ` (${String(e?.message || e).slice(0, 120)})`;
            }
            say(`memory is ${memoryOn() ? "ON" : "OFF"}, in ${where()}.${detail} Use /memory on, /memory off or /memory home <address>.`);
          }
          say(`unknown option "${arg}". Use /memory on, /memory off, /memory status or /memory home <address>.`);
        },
      });
    });

    if (!memoryOn()) return; // off: no tools, so a conversation starts completely fresh

    await ctx.tool.transform((editor) => {
      editor.add({
        name: "memory_recall",
        options: { codemode: false }, // a normal tool call, not hidden behind Code Mode search
        description:
          "Load what the user asked you to remember about them: their short profile (who they are, how " +
          "they like answers) and the names of their saved project notes. Call it once, before your first " +
          "reply in a conversation, and not again in the same conversation. Use what it returns when it " +
          "helps; do not mention memory unless the user asks about it.",
        input: { type: "object", properties: {} },
        execute: async () =>
          guarded(async () => {
            const m = await store().all();
            const notes = m.notes.length
              ? m.notes.map((n) => `- ${n.title}`).join("\n")
              : "(none)";
            return {
              content:
                `The user's saved profile:\n${m.profile || "(nothing saved yet)"}\n\n` +
                `Project notes (look one up with memory_search when a task is about it):\n${notes}\n\n` +
                "When the user tells you something lasting about themselves or one of their projects, save it " +
                "with memory_save and tell them in one short line (never what you only looked up with tools). Facts saved during this conversation apply " +
                "from the next one.",
            };
          }),
      });
      editor.add({
        name: "memory_search",
        options: { codemode: false }, // a normal tool call, not hidden behind Code Mode search
        description:
          "Look up the user's saved project notes that match a topic, when the task is about an ongoing " +
          "project or something they asked you to remember. Returns at most 3 matching notes.",
        input: {
          type: "object",
          properties: { query: { type: "string", description: "Words that describe the project or topic." } },
          required: ["query"],
        },
        execute: async (input) =>
          guarded(async () => {
            const q = String(input?.query || "").trim();
            if (!q) return { content: "Give a few words to search for." };
            const m = await store().all();
            const hits = m.notes
              .map((n) => ({ n, s: score(q, n) }))
              .filter((x) => x.s >= 2)
              .sort((a, b) => b.s - a.s)
              .slice(0, 3);
            if (!hits.length) return { content: `No saved note matches "${q}".` };
            return { content: hits.map(({ n }) => `## ${n.title}\n${n.text || "(empty)"}`).join("\n\n") };
          }),
      });
      editor.add({
        name: "memory_save",
        options: { codemode: false }, // a normal tool call, not hidden behind Code Mode search
        description:
          "Save one short fact to the user's memory, for future conversations. Save when they ask you to " +
          "remember something, and also on your own when they tell you something lasting: who they are " +
          "(work, where they live, languages), how they want you to work, or an ongoing project and its key " +
          "decisions (use `note`). Only save what the user told you or decided with you, never details you " +
          "looked up with tools, in files or on the web. Do not save one-off requests, guesses, things already " +
          "saved, or private matters such as health, money, investments or relationships unless they ask; " +
          "never passwords, keys or other secrets. At most 2 saves per reply. Each time you save, tell the user in one short line what you " +
          "saved, so they can ask you to forget it. Without `note` it goes in their profile (who they are, how " +
          "they like answers); with `note` it goes in that project's note, created if needed. Saved facts " +
          "apply from the next conversation.",
        input: {
          type: "object",
          properties: {
            fact: { type: "string", description: "One short fact, in plain words." },
            note: { type: "string", description: "Project name, for a fact about a project. Omit for the profile." },
          },
          required: ["fact"],
        },
        execute: async (input) =>
          guarded(async () => {
            const fact = String(input?.fact || "").replace(/\s+/g, " ").trim();
            const note = String(input?.note || "").trim();
            if (!fact) return { content: "Nothing to save." };
            if (fact.length > 500) return { content: "That is too long for one fact: save a shorter one." };
            if (SECRET.test(fact)) return { content: "Not saved: memory never keeps passwords, keys or other secrets." };
            const r = await store().save(fact, note);
            if (!r.ok) {
              return {
                content:
                  r.full === "profile"
                    ? `Not saved: the profile is full (${PROFILE_MAX} characters). Ask the user which old fact to drop, or save it in a project note.`
                    : `Not saved: the note "${r.full}" is full. Ask the user what to drop.`,
              };
            }
            if (r.already) return { content: `That is already saved in ${r.where}; nothing changed.` };
            return {
              content:
                `Saved to ${r.where}. Tell the user in one short line what you saved (they can ask you to ` +
                "forget it). It applies from the next conversation.",
            };
          }),
      });
      editor.add({
        name: "memory_forget",
        options: { codemode: false }, // a normal tool call, not hidden behind Code Mode search
        description:
          "Remove facts from the user's memory when they ask you to forget something: every line containing " +
          "`match`, from their profile or from `note`. With `note` and no `match`, delete that whole note.",
        input: {
          type: "object",
          properties: {
            match: { type: "string", description: "Words that appear in the fact(s) to remove." },
            note: { type: "string", description: "Project note to change or delete. Omit for the profile." },
          },
        },
        execute: async (input) =>
          guarded(async () => {
            const r = await store().forget(String(input?.match || ""), String(input?.note || ""));
            if (r.missing) return { content: `There is no note called "${r.missing}".` };
            if (r.deleted) return { content: `Deleted the note "${r.deleted}".` };
            return { content: r.removed ? `Removed ${r.removed} line(s).` : "Nothing matched, so nothing was removed." };
          }),
      });
    });
  },
});
