// MTPLX media generation via MiniMax H3-Image / Qwen Image 2.1 / H3-Video,
// run on the host.
//
// Registers three agent-callable tools, `generate_image`, `generate_video`
// and `generate_3d` (Microsoft TRELLIS.2-4B, photo -> textured GLB), that call
// the host's job services over the tailnet:
//
//   POST <base>/image|video|3d/v1/jobs       -> submit, job id + queue pos
//   GET  <base>/image|video|3d/v1/jobs/<id>  -> poll status (position too)
//   GET  <base>/image/v1/jobs/<id>/image     -> finished PNG
//   GET  <base>/video/v1/jobs/<id>/video     -> finished MP4
//   GET  <base>/3d/v1/jobs/<id>/model        -> finished GLB
//
// The host serialises jobs behind one MLX lock, so any number of clients can
// fire at once; each one sees its queue position here through
// context.progress; files land where the user asks (defaults
// ~/.mtplx/h3-image-mlx/out and ~/.mtplx/h3-video-mlx/out on this machine).
// No local model, no Apple Silicon needed — this works the same on Windows.
//
// H3-Video jobs are long: one 5-second clip takes roughly 2.2-2.5 hours on
// the host and only 5-second clips are offered, so longer requests would
// exceed the host's 6-hour per-job timeout. Do not fire video jobs
// casually; confirm with the user before submitting one.
//
// The MTPLX installer replaces __MTPLX_BASE__ (host URL, e.g.
// https://<host>.<tailnet>.ts.net) and __MTPLX_KEY__ (your mtr_ key) when
// it writes this file. With placeholders left in place the tools still
// register, but return a clear "not installed" message.
import { existsSync } from "node:fs";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

import { Plugin } from "@opencode/plugin";

const BASE = "__MTPLX_BASE__"; // e.g. https://host.tailnet.ts.net
const KEY = "__MTPLX_KEY__";   // your mtr_... API key
const IMG_API = `${BASE}/image`;
const VID_API = `${BASE}/video`;
const T3D_API = `${BASE}/3d`;

const IMG_OUT_DIR = path.join(os.homedir(), ".mtplx", "h3-image-mlx", "out");
const VID_OUT_DIR = path.join(os.homedir(), ".mtplx", "h3-video-mlx", "out");

const T3D_OUT_DIR = path.join(os.homedir(), ".mtplx", "trellis-silicon", "out");

const T3D_POLL_MS = 10000;
const T3D_TIMEOUT_MS = 2 * 60 * 60 * 1000; // queue + generation combined
const IMG_POLL_MS = 5000;
const IMG_TIMEOUT_MS = 60 * 60 * 1000; // queue + generation combined
const VID_POLL_MS = 60000;              // video jobs run for hours
const VID_TIMEOUT_MS = 7 * 60 * 60 * 1000; // outlasts the host's 6h job cap

const installed = !BASE.startsWith("__") && !KEY.startsWith("__");

const round32 = (value, fallback) => {
  const raw = Number.isInteger(value) ? value : fallback;
  const clamped = Math.min(4096, Math.max(256, raw));
  return Math.round(clamped / 32) * 32;
};

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// fetch with a JSON response; throws with the server's error message.
const request = async (url, init) => {
  const res = await fetch(url, init);
  if (!res.ok) {
    let detail = "";
    try {
      detail = (await res.json())?.error?.message || "";
    } catch {
      /* non-JSON error body */
    }
    throw new Error(`HTTP ${res.status}${detail ? `: ${detail}` : ""}`);
  }
  return res;
};

const jobStatus = async (api, jobId, signal) =>
  (
    await request(`${api}/v1/jobs/${jobId}`, {
      headers: { Authorization: `Bearer ${KEY}` },
      signal,
    })
  ).json();

// Ask the host to stop a queued or running job; returns the updated job.
const cancelJob = async (api, jobId, signal) =>
  request(`${api}/v1/jobs/${jobId}/cancel`, {
    method: "POST",
    headers: { Authorization: `Bearer ${KEY}` },
    signal,
  }).then((r) => r.json());

// Opt-in prompt enhancer (Phase "optional" of the host plan): a short
// rewrite through the ROUTER with the user's own key (so memory scheduling
// and usage logging keep working), tagged with x-mtplx-purpose so the stats
// page keeps it out of human request counts. It prefers the model the
// conversation itself is on — already loaded, so no eviction and the fastest
// answer — and falls back to Qwen4 35B-A3B (unrestricted: every key may use it;
// the 9B it used before is retired). Any failure, refusal, runaway thinking
// or slowness (cold model) falls back silently to the original prompt.
const ENHANCE_TIMEOUT_MS = 25000;
const ENHANCE_SYSTEM =
  "You prepare prompts for a text-to-image model. Rewrite the request " +
  "below as ONE richly detailed English prompt (2-3 sentences): subject, " +
  "art style, lighting, composition, mood. Keep every part of the user's " +
  "intent, keep any text to render verbatim in quotes, invent nothing " +
  "new. Reply with the rewritten prompt only.";
const ENHANCE_SYSTEM_EDIT =
  "You prepare instructions for an image-editing model that receives the " +
  "request together with one or more reference images. Rewrite the request " +
  "below as ONE precise English instruction (1-2 sentences) saying exactly " +
  "what to change and what must stay untouched. Keep any text to render " +
  "verbatim in quotes. Reply with the rewritten instruction only.";

// The router's model table (ids get renamed between releases) is fetched
// once and cached; entries carry the provider prefix the request needs.
let routerModels = null;
const routerModelTable = async (signal) => {
  if (routerModels) return routerModels;
  try {
    const res = await fetch(`${BASE}/router/models`, { signal });
    routerModels = (await res.json()).providers || [];
  } catch {
    /* stays null: retried next call; fallthrough paths below still work */
  }
  return routerModels;
};

// If a whole enhance attempt fails (cold host, runaway thinking, offline),
// back off for ten minutes instead of burning ENHANCE_TIMEOUT_MS per call.
// (No timers available in this runtime; the check runs at call time.)
let enhanceDisabledUntil = 0;

const enhancePrompt = async (prompt, signal, edit = false, sessionModel = "") => {
  if (Date.now() < enhanceDisabledUntil) return "";
  try {
    const ctl = new AbortController();
    const timer = setTimeout(() => ctl.abort(), ENHANCE_TIMEOUT_MS);
    const both = AbortSignal.any
      ? AbortSignal.any([signal, ctl.signal].filter(Boolean))
      : signal || ctl.signal;
    try {
      const table = (await routerModelTable(both)) || [];
      // Prefer the conversation's own model when it lives on this router
      // (resident, no memory shuffle), then Qwen4 35B-A3B (unrestricted, so it
      // works for every key). Anything else on this machine is not asked.
      const wanted = table.find((p) => p.id === sessionModel) ||
        table.find((p) => p.prefix === "mtplx-qwen4") ||
        { prefix: "mtplx-qwen4", id: "mtplx-qwen4-35b-a3b" };
      const res = await fetch(`${BASE}/${wanted.prefix}/v1/chat/completions`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${KEY}`,
          "Content-Type": "application/json",
          "x-mtplx-purpose": "enhance_prompt",
        },
        body: JSON.stringify({
          model: wanted.id,
          messages: [
            {
              role: "user",
              content: `${edit ? ENHANCE_SYSTEM_EDIT : ENHANCE_SYSTEM}\n\n${prompt}`,
            },
          ],
          // Generous: some router models emit thinking first and the answer
          // after it. Well-behaved models stop early at no extra cost; a
          // runaway thinker just hits the cap and we fall back.
          max_tokens: 1500,
          temperature: 0.3,
          stream: false,
        }),
        signal: both,
      });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      const text = String(
        (await res.json())?.choices?.[0]?.message?.content || "",
      ).trim();
      // A refusal or an echoed instruction is worse than the original.
      if (text.length > 8 && text.length < 2000) return text;
      // Empty content (e.g. all budget spent thinking) will repeat: back off.
      throw new Error("empty rewrite");
    } catch (err) {
      // The user cancelling the tool call is not the host's fault.
      if (!signal?.aborted) enhanceDisabledUntil = Date.now() + 10 * 60 * 1000;
      return "";
    } finally {
      clearTimeout(timer);
    }
  } catch {
    return "";
  }
};

// Read a local image and inline it as base64 for the host service;
// returns { name, data_base64 }.
const inlineImage = async (filePath) => {
  const buf = await readFile(filePath);
  if (buf.length > 16 * 1024 * 1024) {
    throw new Error(`${filePath} is over the 16 MB per-image limit.`);
  }
  return { name: path.basename(filePath), data_base64: buf.toString("base64") };
};

// Where the finished file should be stored: `wantPath` is the user's
// output_path option ("" = default dir). Paths without a matching
// extension are treated as directories and get a generated file name.
const resolveOutput = (wantPath, defaultDir, prefix, ext) => {
  const want = wantPath
    ? path.resolve(os.homedir(), wantPath.replace(/^~/, os.homedir()))
    : "";
  const stamp = new Date().toISOString().replace(/[-:T]/g, "").slice(0, 14);
  const generated = `${prefix}-${stamp}-${Math.random().toString(36).slice(2, 6)}.${ext}`;
  if (!want) return path.join(defaultDir, generated);
  const asDir =
    want.endsWith("/") ||
    want.endsWith(path.sep) ||
    !want.toLowerCase().endsWith(`.${ext}`);
  return asDir ? path.join(want, generated) : want;
};

// ComfyUI kit results live on the host, sealed to your key. These two tools
// move files between this machine and the host's /comfy routes.
const COMFY_API = `${BASE}/comfy`;
const COMFY_OUT_DIR = path.join(os.homedir(), ".mtplx", "comfy-out");
const COMFY_HANDLE = /^(job|upload):([A-Za-z0-9-]{4,40})\/([^/\\]{1,200})$/;
const safeName = (name) =>
  path.basename(String(name)).replace(/[^A-Za-z0-9._-]+/g, "_").slice(0, 120) || "file";
const comfyFetch = async (url, init = {}) =>
  request(url, {
    ...init,
    headers: { Authorization: `Bearer ${KEY}`, ...(init.headers || {}) },
  });

export default Plugin.define({
  id: "mtplx.image-generation",
  async setup(ctx) {
    await ctx.tool.transform((editor) => {
      editor.add({
        name: "generate_image",
        description:
          "Generate or edit an image on the MTPLX host over the tailnet: " +
          "MiniMax H3-Image (default, best quality and text rendering) or " +
          "Qwen Image 2.1 turbo (model: \"qwen\" — quick drafts, variations " +
          "and edits, but low seed-to-seed variety). Text-to-image, or image " +
          "editing when reference images are given. Takes roughly 30-120s " +
          "per 1024x1024 image (longer if the queue is busy) and returns the " +
          "path of the saved PNG with its seed and size. To refine an image: " +
          "generate, look at the file if your model accepts image input, " +
          "then call again with references=[that file] and a prompt " +
          "describing only the change. Every call writes a new file — keep " +
          "each version, never overwrite the source image. Pass a result's " +
          "seed back in to reproduce that image exactly, or change one " +
          "parameter at a time to compare versions.",
        input: {
          type: "object",
          properties: {
            prompt: {
              type: "string",
              description:
                "Describe the image to generate, or the edit to apply when references are given. " +
                "Be concrete: subject, style, lighting, composition.",
            },
            model: {
              type: "string",
              enum: ["h3", "qwen"],
              description:
                "Generation model. Omit for h3 (MiniMax H3-Image): best " +
                "quality, best at rendering text. Use qwen (Qwen Image 2.1 " +
                "turbo) for fast drafts, many variations, or quick edits; " +
                "renders in seconds but keeps compositions similar across " +
                "seeds.",
            },
            width: {
              type: "integer",
              description: "Output width in pixels, multiple of 32, 256-4096. Default 1024.",
            },
            height: {
              type: "integer",
              description: "Output height in pixels, multiple of 32, 256-4096. Default 1024.",
            },
            seed: {
              type: "integer",
              description:
                "Optional seed for reproducible output. The host picks a " +
                "random one when omitted and reports it in the result, so " +
                "any image can be reproduced later.",
            },
            references: {
              type: "array",
              items: { type: "string" },
              description:
                "Absolute paths to up to 16 reference images to edit. Provide when the task is to " +
                "edit or remix existing pictures rather than a fresh generation.",
            },
            style: {
              type: "string",
              description:
                "Curated host style (implies model qwen). Read the live list " +
                "with its use-when notes from GET /v1/capabilities -> styles " +
                "and pick from the user's wording; omit to keep the model's " +
                "own look. Current catalog: consistency — pixel-stable edits " +
                "with reference_mode edit (keeps the picture aligned).",
            },
            style_strength: {
              type: "number",
              description: "Style strength 0-2; default is the style's own.",
            },
            negative_prompt: {
              type: "string",
              description: "qwen only: what to avoid, e.g. 'blurry, extra fingers'.",
            },
            steps: {
              type: "integer",
              description: "qwen only: sampler steps 1-64 (turbo default 8).",
            },
            memory_mode: {
              type: "string",
              enum: ["resident", "prefetch", "micro-fast", "micro"],
              description:
                "qwen only: host memory policy; default prefetch — leave it unless asked.",
            },
            reference_mode: {
              type: "string",
              enum: ["edit", "variation"],
              description:
                "qwen only, with references: edit = change what the prompt " +
                "says (default); variation = re-imagine the image, amount " +
                "set by strength.",
            },
            strength: {
              type: "number",
              description:
                "qwen only, reference_mode variation: 0-1 how much to change.",
            },
            transparent: {
              type: "boolean",
              description: "qwen only: ask for an RGBA (transparent) PNG.",
            },
            enhance_prompt: {
              type: "boolean",
              description:
                "Off by default. Let a host chat model rewrite the prompt into " +
                "a richer one before rendering — good for short or vague " +
                "requests; quoted text is kept verbatim. Uses the model your " +
                "conversation is on (instant when warm); falls back silently " +
                "to the original prompt when it is cold, busy or refused.",
            },
            output_path: {
              type: "string",
              description:
                "Optional path to store the PNG. Absolute, or relative to the home " +
                "directory; ~ is expanded. If it names a directory (or has no .png " +
                "extension), the file gets a generated name inside it; if it ends in " +
                ".png it is used as the file name. Default: ~/.mtplx/h3-image-mlx/out/.",
            },
          },
          required: ["prompt"],
          additionalProperties: false,
        },
        options: { codemode: false },
        execute: async (input, context) => {
          if (!installed) {
            return {
              content:
                "Image generation is not configured: this plugin still holds the " +
                "__MTPLX_BASE__/__MTPLX_KEY__ placeholders. Run the MTPLX client " +
                "installer, or edit ~/.config/opencode/plugins/mtplx-image-generation/index.js " +
                "and replace them with your host URL and mtr_ key.",
            };
          }
          const refs = Array.isArray(input.references)
            ? input.references.filter((r) => typeof r === "string").slice(0, 16)
            : [];
          const missing = refs.filter((r) => !existsSync(r));
          if (missing.length) {
            return { content: `Reference image(s) not found: ${missing.join(", ")}` };
          }

          // Read reference images and inline them as base64 for the host.
          let references = [];
          try {
            for (const refPath of refs) {
              references.push(await inlineImage(refPath));
            }
          } catch (e) {
            return { content: String(e.message || e) };
          }

          const deadline = Date.now() + IMG_TIMEOUT_MS;
          const body = {
            prompt: String(input.prompt),
            width: round32(input.width, 1024),
            height: round32(input.height, 1024),
          };
          if (input.model === "qwen" || input.model === "h3") {
            body.model = input.model;
          }
          const modelLabel =
            body.model === "qwen" ? "Qwen Image 2.1 turbo" : "H3-Image";
          if (Number.isInteger(input.seed)) body.seed = input.seed;
          const style = typeof input.style === "string" ? input.style.trim() : "";
          if (style) body.style = style;
          if (style && Number.isFinite(input.style_strength)) {
            body.style_strength = Number(input.style_strength);
          }
          // Qwen-only generation options; the host 400s them on h3 jobs.
          const qwenOnly = {
            negative_prompt: (v) => typeof v === "string" && v.trim(),
            steps: (v) => Number.isInteger(v) && v >= 1 && v <= 64,
            memory_mode: (v) =>
              ["resident", "prefetch", "micro-fast", "micro"].includes(v),
            reference_mode: (v) => ["edit", "variation"].includes(v),
            strength: (v) => typeof v === "number" && v >= 0 && v <= 1,
            transparent: (v) => v === true,
          };
          const dropped = [];
          // A style implies the qwen model server-side, so qwen-only
          // fields belong with it even if model was left at h3.
          const qwenJob = body.model === "qwen" || !!style;
          for (const [field, ok] of Object.entries(qwenOnly)) {
            const v = input[field];
            if (v === undefined || v === null || v === "") continue;
            if (qwenJob && ok(v)) body[field] = v;
            else dropped.push(field);
          }
          if (references.length) body.references = references;

          // Opt-in prompt enhancement (session model or Qwen4 via the router, user's key). Any
          // failure or slowness falls back silently to the original prompt.
          let enhanceNote = "";
          if (input.enhance_prompt === true) {
            await context.progress({ status: "Enhancing the prompt…" });
            const sessionModel =
              context.extra?.model?.api?.id ||
              context.extra?.model?.id ||
              context.model?.id ||
              context.model?.modelID ||
              "";
            const enhanced = await enhancePrompt(
              String(input.prompt),
              context.signal,
              references.length > 0,
              sessionModel,
            );
            if (enhanced) {
              body.prompt = enhanced;
              const short = enhanced.length > 160 ? enhanced.slice(0, 157) + "…" : enhanced;
              enhanceNote = `prompt enhanced before rendering: "${short}"`;
            } else {
              enhanceNote = "prompt enhancer unavailable or slow; used the original prompt";
            }
          }

          const noteText = (extra) =>
            [
              extra,
              enhanceNote,
              ...dropped.map((f) => `${f} ignored (qwen-only, this ran on h3)`),
            ]
              .filter(Boolean)
              .map((n) => ` Note: ${n}.`)
              .join("");

          // 1. Submit the job.
          let job;
          try {
            const res = await request(`${IMG_API}/v1/jobs`, {
              method: "POST",
              headers: {
                Authorization: `Bearer ${KEY}`,
                "Content-Type": "application/json",
              },
              body: JSON.stringify(body),
              signal: context.signal,
            });
            job = await res.json();
          } catch (e) {
            return {
              content:
                `Could not submit the image job to the MTPLX host (${IMG_API}): ` +
                `${String(e).slice(0, 300)}. Check Tailscale is up and the host's ` +
                "image service is running (`tailscale serve status` on the host).",
            };
          }

          // 2. Poll until done/failed, surfacing queue position.
          let status = job;
          while (status.status === "queued" || status.status === "running") {
            if (Date.now() > deadline) {
              return {
                content:
                  `Job ${job.job_id} is still ${status.status} after ` +
                  `${IMG_TIMEOUT_MS / 60000} minutes; check back with ` +
                  `GET ${IMG_API}/v1/jobs/${job.job_id}, or stop it with the ` +
                  `cancel_image tool using job id ${job.job_id}.`,
              };
            }
            const pos =
              typeof status.position === "number" ? status.position : null;
            await context.progress({
              status:
                status.status === "running"
                  ? `${modelLabel} is generating your image…`
                  : `Waiting for ${modelLabel} (${pos === 0 ? "next in" : pos} in front of the queue)…`,
            });
            await sleep(IMG_POLL_MS);
            status = await jobStatus(IMG_API, job.job_id, context.signal);
          }

          if (status.status === "cancelled") {
            return {
              content:
                `Image job ${job.job_id} was cancelled — it no longer holds a ` +
                "slot in the queue. Resubmit if you still need the image.",
            };
          }
          if (status.status !== "done") {
            return {
              content: `Image job ${job.job_id} ${status.status}: ${status.error || "no further detail"}.`,
            };
          }

          // 3. Download the PNG to the requested path (default out dir).
          const outPath = resolveOutput(
            typeof input.output_path === "string" ? input.output_path.trim() : "",
            IMG_OUT_DIR,
            "h3",
            "png",
          );
          await mkdir(path.dirname(outPath), { recursive: true });
          const imgRes = await request(`${IMG_API}/v1/jobs/${job.job_id}/image`, {
            headers: { Authorization: `Bearer ${KEY}` },
            signal: context.signal,
          });
          await writeFile(outPath, Buffer.from(await imgRes.arrayBuffer()));

          return {
            content:
              `Image saved to ${outPath} (${status.width}x${status.height}` +
              `${Number.isInteger(status.seed) ? `, seed ${status.seed}` : ""}).` +
              (Array.isArray(status.notes) && status.notes.length
                ? ` Note: ${status.notes.join("; ")}.`
                : "") +
              noteText(
                style
                  ? `style "${status.style || style}" applied on ` +
                    (status.model === "qwen"
                      ? "Qwen Image 2.1 turbo"
                      : "this job's model")
                  : "",
              ) +
              " Tell the user where it is. Do NOT open or read the image file unless " +
              "you know the current model accepts image input (many text-only " +
              "models reject it); to turn it into 3D, pass this path straight to " +
              "generate_3d, which needs no vision. " +
              "To refine this image, call generate_image again with " +
              "references=[this file] and a prompt describing only the change; " +
              "save to a new path so every version survives. " +
              `Generated by ${status.model === "qwen" ? "Qwen Image 2.1 turbo" : "MiniMax H3-Image"} on the MTPLX host.` +
              noteText(""),
          };
        },
      });

      editor.add({
        name: "cancel_image",
        description:
          "Cancel a queued or running MTPLX image job by its id (the id in " +
          "generate_image's progress messages and timeout output). A queued " +
          "job is dropped from the queue; a running job is stopped as soon as " +
          "its current step ends, freeing the GPU for whoever is next. Only " +
          "jobs started with the same key can be cancelled; if the id belongs " +
          "to another key, ask the user for the key that created it.",
        input: {
          type: "object",
          properties: {
            job_id: {
              type: "string",
              description:
                "Id of the image job to cancel, e.g. from a generate_image " +
                "timeout message like 'Job <id> is still queued...'.",
            },
          },
          required: ["job_id"],
          additionalProperties: false,
        },
        options: { codemode: false },
        execute: async (input, context) => {
          if (!installed) {
            return {
              content:
                "Image generation is not configured: this plugin still holds the " +
                "__MTPLX_BASE__/__MTPLX_KEY__ placeholders. Run the MTPLX client " +
                "installer first.",
            };
          }
          const jobId = String(input.job_id || "").trim();
          if (!jobId) {
            return { content: "Provide the image job id to cancel." };
          }
          try {
            const job = await cancelJob(IMG_API, jobId, context.signal);
            if (job.status === "cancelled") {
              return {
                content:
                  `Image job ${jobId} is cancelled and no longer holds a ` +
                  "queue slot.",
              };
            }
            return {
              content:
                `Image job ${jobId} was not cancellable (status: ` +
                `${job.status}).` +
                (job.status === "done"
                  ? " It already finished; its image is still downloadable."
                  : " It may already have finished or stopped."),
            };
          } catch (e) {
            return {
              content:
                `Could not cancel image job ${jobId}: ` +
                `${String(e.message || e).slice(0, 300)}. The id may be wrong, ` +
                "the job may predate the host's cancel support, or the job " +
                "belongs to another key.",
            };
          }
        },
      });

      editor.add({
        name: "upscale_image",
        description:
          "Upscale an image on the MTPLX host with Real-ESRGAN (MLX): 2x or " +
          "4x, tiled so memory stays flat, alpha preserved. Takes a local " +
          "file path, submits an upscale job, waits, and saves the result to " +
          "a NEW file (the original is never modified). Typically tens of " +
          "seconds to a few minutes plus any queue wait. Best on generated " +
          "art and photos; it is not a substitute for re-generating at a " +
          "higher resolution when detail matters.",
        input: {
          type: "object",
          properties: {
            image: {
              type: "string",
              description: "Absolute path of the PNG/JPEG image to upscale.",
            },
            scale: {
              type: "integer",
              enum: [2, 4],
              description: "Upscale factor. Default 2.",
            },
            output_path: {
              type: "string",
              description:
                "Optional path to store the PNG. Absolute, or relative to the " +
                "home directory; ~ is expanded. A directory (or a path " +
                "without .png) gets a generated file name inside it. " +
                "Default: ~/.mtplx/h3-image-mlx/out.",
            },
          },
          required: ["image"],
          additionalProperties: false,
        },
        options: { codemode: false },
        execute: async (input, context) => {
          if (!installed) {
            return {
              content:
                "Image generation is not configured: this plugin still holds the " +
                "__MTPLX_BASE__/__MTPLX_KEY__ placeholders. Run the MTPLX client " +
                "installer first.",
            };
          }
          const srcPath = input.image
            ? path.resolve(os.homedir(), String(input.image).replace(/^~/, os.homedir()))
            : "";
          if (!srcPath || !existsSync(srcPath)) {
            return { content: `Image not found: ${srcPath || "(no path given)"}` };
          }
          const scale = input.scale === 4 ? 4 : 2;
          let inlined;
          try {
            inlined = await inlineImage(srcPath);
          } catch (e) {
            return { content: String(e.message || e) };
          }
          const deadline = Date.now() + IMG_TIMEOUT_MS;
          let job;
          try {
            const res = await request(`${IMG_API}/v1/jobs`, {
              method: "POST",
              headers: {
                Authorization: `Bearer ${KEY}`,
                "Content-Type": "application/json",
              },
              body: JSON.stringify({
                operation: "upscale",
                scale,
                image_base64: inlined.data_base64,
              }),
              signal: context.signal,
            });
            job = await res.json();
          } catch (e) {
            return {
              content:
                `Could not submit the upscale job to the MTPLX host ` +
                `(${IMG_API}): ${String(e).slice(0, 300)}.`,
            };
          }
          if (job.error) {
            return { content: `Upscale job refused: ${job.error.message || JSON.stringify(job.error)}` };
          }
          let status = job;
          while (status.status === "queued" || status.status === "running") {
            if (Date.now() > deadline) {
              return {
                content:
                  `Upscale job ${job.job_id} is still ${status.status} after ` +
                  `${IMG_TIMEOUT_MS / 3600000} h. Poll GET /image/v1/jobs/` +
                  `${job.job_id} or cancel it with the cancel_image tool.`,
              };
            }
            const pos = Number(status.position) || 0;
            await context.progress({
              status:
                status.status === "running"
                  ? `Upscaling ${scale}x…`
                  : `Waiting for the upscaler (${pos === 0 ? "next in" : pos} in front of the queue)…`,
            });
            await new Promise((r) => setTimeout(r, status.status === "running" ? 5000 : 10000));
            status = await request(`${IMG_API}/v1/jobs/${job.job_id}`).then((r) => r.json());
          }
          if (status.status !== "done") {
            return {
              content: `Upscale job ${job.job_id} ${status.status}: ${status.error || "no further detail"}.`,
            };
          }
          const outPath = resolveOutput(
            typeof input.output_path === "string" ? input.output_path.trim() : "",
            IMG_OUT_DIR,
            "upscaled",
            "png",
          );
          await mkdir(path.dirname(outPath), { recursive: true });
          const imgRes = await request(`${IMG_API}/v1/jobs/${job.job_id}/image`, {
            headers: { Authorization: `Bearer ${KEY}` },
            signal: context.signal,
          });
          await writeFile(outPath, Buffer.from(await imgRes.arrayBuffer()));
          return {
            content:
              `Upscaled ${scale}x saved to ${outPath} from ${srcPath}. ` +
              "The original is untouched. Tell the user where it is; do not " +
              "open the image unless the current model accepts image input. " +
              "Upscaled by Real-ESRGAN (MLX) on the MTPLX host.",
          };
        },
      });

      editor.add({
        name: "generate_video",
        description:
          "Generate a short video clip (5 seconds, video + audio) with " +
          "MiniMax H3-Video, generated on the MTPLX host over the tailnet. " +
          "Expensive: a full render takes roughly 1.5-2.5 h (plus queue " +
          "time). The render itself is hands-free: once submitted it runs on " +
          "the host, survives session restarts via the job id, and the user " +
          "never needs to babysit it. Recommended gates BEFORE the full " +
          "render: make a keyframe with generate_image, check it with " +
          "review_image (artifacts, likeness), then optionally `preview: " +
          "true` (~15-30 min draft) to approve motion and identity-in-motion. " +
          "If the user has pre-approved, or says 'just run it', run those " +
          "gates yourself (decide from review_image's verdict) and report " +
          "back at the end — do not wait at each one. Only ask the user " +
          "mid-flow when the review verdict is bad and you need a new " +
          "direction. Returns the path of the saved MP4.",
        input: {
          type: "object",
          properties: {
            prompt: {
              type: "string",
              description:
                "Describe the clip to generate, or the edit to apply when a keyframe is given. " +
                "Be concrete: subject, motion, camera, style, sound.",
            },
            canvas: {
              type: "string",
              enum: ["16x9", "9x16", "1x1", "4x3", "3x4"],
              description:
                "Aspect ratio. H3 is trained for a 768-pixel short edge, so " +
                "16x9 renders 1344x768 etc. Default 16x9.",
            },
            keyframe: {
              type: "string",
              description:
                "Optional absolute path to an image to animate. Provide when " +
                "the task is to animate an existing picture rather than a " +
                "fresh generation.",
            },
            keyframe_anchor: {
              type: "string",
              enum: ["first", "last"],
              description:
                "Whether the keyframe is the first or last frame of the clip. Default first.",
            },
            seed: {
              type: "integer",
              description: "Optional seed for reproducible output.",
            },
            preview: {
              type: "boolean",
              description:
                "Draft render on a half-size canvas (~15-30 min, still " +
                "queues behind running jobs) to approve motion, gait and " +
                "identity-in-motion before committing to the full render. " +
                "Draft-grade sharpness is expected — approve the clip, not " +
                "the pixels. Default false.",
            },
            output_path: {
              type: "string",
              description:
                "Optional path to store the MP4. Absolute, or relative to the " +
                "home directory; ~ is expanded. If it names a directory (or " +
                "has no .mp4 extension), the file gets a generated name inside " +
                "it; if it ends in .mp4 it is used as the file name. " +
                "Default: ~/.mtplx/h3-video-mlx/out/.",
            },
          },
          required: ["prompt"],
          additionalProperties: false,
        },
        options: { codemode: false },
        execute: async (input, context) => {
          if (!installed) {
            return {
              content:
                "Video generation is not configured: this plugin still holds the " +
                "__MTPLX_BASE__/__MTPLX_KEY__ placeholders. Run the MTPLX client " +
                "installer, or edit ~/.config/opencode/plugins/mtplx-image-generation/index.js " +
                "and replace them with your host URL and mtr_ key.",
            };
          }

          const body = {
            prompt: String(input.prompt),
            canvas: ["16x9", "9x16", "1x1", "4x3", "3x4"].includes(input.canvas)
              ? input.canvas
              : "16x9",
          };
          if (Number.isInteger(input.seed)) body.seed = input.seed;
          if (input.preview === true) body.preview = true;

          // Keyframe editing: inline the image as base64 for the host.
          if (typeof input.keyframe === "string" && input.keyframe.trim()) {
            const kfPath = path.resolve(
              os.homedir(),
              input.keyframe.trim().replace(/^~/, os.homedir()),
            );
            if (!existsSync(kfPath)) {
              return { content: `Keyframe image not found: ${kfPath}` };
            }
            try {
              body.keyframe = await inlineImage(kfPath);
            } catch (e) {
              return { content: String(e.message || e) };
            }
            body.keyframe_anchor =
              input.keyframe_anchor === "last" ? "last" : "first";
          }

          // 1. Submit the job.
          let job;
          try {
            const res = await request(`${VID_API}/v1/jobs`, {
              method: "POST",
              headers: {
                Authorization: `Bearer ${KEY}`,
                "Content-Type": "application/json",
              },
              body: JSON.stringify(body),
              signal: context.signal,
            });
            job = await res.json();
          } catch (e) {
            return {
              content:
                `Could not submit the video job to the MTPLX host (${VID_API}): ` +
                `${String(e).slice(0, 300)}. Check Tailscale is up and the host's ` +
                "video service is running (`tailscale serve status` on the host).",
            };
          }

          // 2. Poll until done/failed; video jobs run for hours, so poll
          // coarsely and give up only after the host's own job timeout.
          let status = job;
          const deadline = Date.now() + VID_TIMEOUT_MS;
          while (status.status === "queued" || status.status === "running") {
            if (Date.now() > deadline) {
              return {
                content:
                  `Job ${job.job_id} is still ${status.status} after ` +
                  `${VID_TIMEOUT_MS / 60000} minutes; check back with ` +
                  `GET ${VID_API}/v1/jobs/${job.job_id}.`,
              };
            }
            const pos =
              typeof status.position === "number" ? status.position : null;
            await context.progress({
              status:
                status.status === "running"
                  ? "H3-Video is generating your clip (expect ~2.5 h)…"
                  : `Waiting for H3-Video (${pos === 0 ? "next in" : pos} in front of the queue)…`,
            });
            await sleep(VID_POLL_MS);
            status = await jobStatus(VID_API, job.job_id, context.signal);
          }

          if (status.status !== "done") {
            return {
              content: `Video job ${job.job_id} ${status.status}: ${status.error || "no further detail"}.`,
            };
          }

          // 3. Download the MP4 to the requested path (default out dir).
          const outPath = resolveOutput(
            typeof input.output_path === "string" ? input.output_path.trim() : "",
            VID_OUT_DIR,
            "h3-video",
            "mp4",
          );
          await mkdir(path.dirname(outPath), { recursive: true });
          const vidRes = await request(`${VID_API}/v1/jobs/${job.job_id}/video`, {
            headers: { Authorization: `Bearer ${KEY}` },
            signal: context.signal,
          });
          await writeFile(outPath, Buffer.from(await vidRes.arrayBuffer()));

          // Companion first-frame PNG (host-extracted): a still a vision
          // model can check the clip with, instead of the whole MP4.
          let framePath = "";
          if (status.frame) {
            const cand = outPath.replace(/\.mp4$/i, "") + "-frame.png";
            try {
              const fRes = await fetch(
                `${VID_API}/v1/jobs/${job.job_id}/frame`,
                { headers: { Authorization: `Bearer ${KEY}` }, signal: context.signal },
              );
              if (fRes.ok) {
                await writeFile(cand, Buffer.from(await fRes.arrayBuffer()));
                framePath = cand;
              }
            } catch {
              /* frame is a convenience copy; the MP4 is the result */
            }
          }

          return {
            content:
              `Video saved to ${outPath} (${status.duration || 5}s, ` +
              `${status.canvas || "16x9"}` +
              (status.preview ? ", DRAFT preview: draft-grade sharpness " +
               "is expected — this approves motion, not final quality" : "") +
              `${Number.isInteger(status.seed) ? `, seed ${status.seed}` : ""}). ` +
              (framePath
                ? `First frame also saved to ${framePath} — read or attach ` +
                  "that PNG (not the MP4) if you need to look at the clip. "
                : "") +
              "Tell the user where the video is; do not try to read the MP4 " +
              "as text. Powered by MiniMax-H3-Video.",
          };
        },
      });

      editor.add({
        name: "review_image",
        description:
          "Have one of the MTPLX host's vision models look at an image and write a review. " +
          "Use it when your current model cannot see images, or for the standard keyframe " +
          "check before expensive work: review a keyframe (artifacts, likeness, usability) " +
          "BEFORE firing an hours-long generate_video, or check the first frame a finished " +
          "video left behind. (If your current model can see images, you can also just look " +
          "at the file yourself.) Pass a local file path, or a ComfyUI result/upload handle " +
          "(job:<id>/<file>, upload:<id>/<file>) as-is: no download needed. Optionally a " +
          "second image as `reference` to also score likeness 0-10. The default rubric ends " +
          "the reply with `VERDICT: ok|problem <detail>`; with a reference, " +
          "`ARTIFACTS: ok|problem <detail>; LIKENESS: <0-10>`. The host uses a vision model " +
          "that is already loaded when it can, so it is usually quick; a cold load takes up to " +
          "a minute or two. Asking the same review twice within 10 minutes returns the first " +
          "answer, so do not send duplicates. It does not wait in the image queue.",
        input: {
          type: "object",
          properties: {
            image: {
              type: "string",
              description:
                "The image to review: an absolute path (relative paths resolve from the " +
                "home directory; ~ is expanded), or a ComfyUI handle job:<id>/<file> / " +
                "upload:<id>/<file> exactly as the comfyui tools returned it.",
            },
            reference: {
              type: "string",
              description:
                "Optional reference image (e.g. a portrait the user provided), as a path or " +
                "a handle; the review then also scores likeness 0-10.",
            },
            question: {
              type: "string",
              description:
                "Optional review prompt replacing the default rubric " +
                "(keep it short, e.g. 'does the sign text read HOTEL?').",
            },
          },
          required: ["image"],
          additionalProperties: false,
        },
        options: { codemode: false },
        execute: async (input, context) => {
          if (!installed) {
            return {
              content:
                "Image review is not configured: this plugin still holds the " +
                "__MTPLX_BASE__/__MTPLX_KEY__ placeholders. Run the MTPLX " +
                "client installer, or edit " +
                "~/.config/opencode/plugins/mtplx-image-generation/index.js " +
                "and replace them with your host URL and mtr_ key.",
            };
          }
          const resolveIn = (p) =>
            path.resolve(
              os.homedir(),
              String(p).trim().replace(/^~/, os.homedir()),
            );
          // A ComfyUI result or upload stays on the host: send the handle, not the bytes.
          const isHandle = (v) => COMFY_HANDLE.test(String(v || "").trim());
          const body = {};
          try {
            if (isHandle(input.image)) {
              body.image_handle = String(input.image).trim();
            } else {
              const imgPath = resolveIn(input.image);
              if (!existsSync(imgPath)) {
                return { content: `Image not found: ${imgPath}` };
              }
              body.image_base64 = (await inlineImage(imgPath)).data_base64;
            }
            if (typeof input.reference === "string" && input.reference.trim()) {
              if (isHandle(input.reference)) {
                body.reference_handle = input.reference.trim();
              } else {
                const refPath = resolveIn(input.reference);
                if (!existsSync(refPath)) {
                  return { content: `Reference image not found: ${refPath}` };
                }
                body.reference_base64 = (await inlineImage(refPath)).data_base64;
              }
            }
          } catch (e) {
            return { content: String(e.message || e) };
          }
          if (typeof input.question === "string" && input.question.trim()) {
            body.question = input.question.trim();
          }
          await context.progress({
            status:
              "Asking the MTPLX host's vision model to review the image " +
              "(quick if a vision model is loaded, up to a minute or two if not)…",
          });
          let out;
          try {
            const res = await request(`${IMG_API}/v1/review`, {
              method: "POST",
              headers: {
                Authorization: `Bearer ${KEY}`,
                "Content-Type": "application/json",
              },
              body: JSON.stringify(body),
              signal: context.signal,
            });
            out = await res.json();
          } catch (e) {
            return {
              content:
                `Could not review the image on the MTPLX host (${IMG_API}): ` +
                `${String(e).slice(0, 300)}. Check Tailscale is up and the ` +
                "host's image service is running.",
            };
          }
          return {
            content:
              `Vision review (${out.model}${out.cached ? ", same answer as a moment ago" : ""}):\n${out.review}` +
              (out.truncated
                ? "\n(reply hit the token budget — retry with a shorter question)"
                : ""),
          };
        },
      });

      editor.add({
        name: "generate_3d",
        description:
          "Turn a photo or picture of an object into a textured 3D model " +
          "(GLB) with Microsoft TRELLIS.2-4B, generated on the MTPLX host " +
          "over the tailnet. Takes roughly 3-10 minutes (more at higher " +
          "resolution or if the queue is busy) and returns the path of the " +
          "saved .glb. Works best on a single object on a plain background. " +
          "Takes the image by file path (e.g. the path generate_image returned); " +
          "you do not need to look at or read the image, so it works even when " +
          "the current model has no vision.",
        input: {
          type: "object",
          properties: {
            image: {
              type: "string",
              description:
                "Absolute path to the input image file (PNG, JPEG or WebP); just pass " +
                "the path, never read or attach the image first. " +
                "Relative paths resolve from the home directory; ~ is expanded.",
            },
            pipeline_type: {
              type: "string",
              enum: ["512", "1024", "1024_cascade"],
              description:
                "Resolution. 512 (default) is fastest; 1024 and 1024_cascade " +
                "give denser geometry and take roughly 8+ minutes.",
            },
            texture_size: {
              type: "integer",
              enum: [512, 1024, 2048],
              description: "PBR texture resolution. Default 1024.",
            },
            texture: {
              type: "boolean",
              description: "Bake textures (default true). False exports geometry only.",
            },
            steps: {
              type: "integer",
              description: "Optional sampler steps, 4-50 (default ~12; 8 is faster).",
            },
            seed: {
              type: "integer",
              description: "Optional seed for reproducible output (default 42).",
            },
            output_path: {
              type: "string",
              description:
                "Optional path to store the GLB. Absolute, or relative to the " +
                "home directory; ~ is expanded. A directory (or a path without " +
                ".glb) gets a generated file name inside it. " +
                "Default: ~/.mtplx/trellis-silicon/out/.",
            },
          },
          required: ["image"],
          additionalProperties: false,
        },
        options: { codemode: false },
        execute: async (input, context) => {
          if (!installed) {
            return {
              content:
                "3D generation is not configured: this plugin still holds the " +
                "__MTPLX_BASE__/__MTPLX_KEY__ placeholders. Run the MTPLX client " +
                "installer, or edit ~/.config/opencode/plugins/mtplx-image-generation/index.js " +
                "and replace them with your host URL and mtr_ key.",
            };
          }

          const imgPath = path.resolve(
            os.homedir(),
            String(input.image || "").trim().replace(/^~/, os.homedir()),
          );
          if (!input.image || !existsSync(imgPath)) {
            return { content: `Input image not found: ${imgPath}` };
          }
          const body = {};
          try {
            body.image_base64 = (await inlineImage(imgPath)).data_base64;
          } catch (e) {
            return { content: String(e.message || e) };
          }
          if (["512", "1024", "1024_cascade"].includes(input.pipeline_type))
            body.pipeline_type = input.pipeline_type;
          if ([512, 1024, 2048].includes(input.texture_size))
            body.texture_size = input.texture_size;
          if (typeof input.texture === "boolean") body.texture = input.texture;
          if (Number.isInteger(input.steps)) body.steps = input.steps;
          if (Number.isInteger(input.seed)) body.seed = input.seed;

          let job;
          try {
            const res = await request(`${T3D_API}/v1/jobs`, {
              method: "POST",
              headers: {
                Authorization: `Bearer ${KEY}`,
                "Content-Type": "application/json",
              },
              body: JSON.stringify(body),
              signal: context.signal,
            });
            job = await res.json();
          } catch (e) {
            return {
              content:
                `Could not submit the 3D job to the MTPLX host (${T3D_API}): ` +
                `${String(e).slice(0, 300)}. Check Tailscale is up and the host's ` +
                "3D service is running and set up.",
            };
          }

          let status = job;
          const deadline = Date.now() + T3D_TIMEOUT_MS;
          while (status.status === "queued" || status.status === "running") {
            if (Date.now() > deadline) {
              return {
                content:
                  `Job ${job.job_id} is still ${status.status} after ` +
                  `${T3D_TIMEOUT_MS / 60000} minutes; check back with ` +
                  `GET ${T3D_API}/v1/jobs/${job.job_id}.`,
              };
            }
            const pos =
              typeof status.position === "number" ? status.position : null;
            await context.progress({
              status:
                status.status === "running"
                  ? "TRELLIS.2 is building your 3D model…"
                  : `Waiting for TRELLIS.2 (${pos === 0 ? "next in" : pos} in front of the queue)…`,
            });
            await sleep(T3D_POLL_MS);
            status = await jobStatus(T3D_API, job.job_id, context.signal);
          }

          if (status.status !== "done") {
            return {
              content: `3D job ${job.job_id} ${status.status}: ${status.error || "no further detail"}.`,
            };
          }

          const outPath = resolveOutput(
            typeof input.output_path === "string" ? input.output_path.trim() : "",
            T3D_OUT_DIR,
            "trellis",
            "glb",
          );
          await mkdir(path.dirname(outPath), { recursive: true });
          const res = await request(`${T3D_API}/v1/jobs/${job.job_id}/model`, {
            headers: { Authorization: `Bearer ${KEY}` },
            signal: context.signal,
          });
          await writeFile(outPath, Buffer.from(await res.arrayBuffer()));

          return {
            content:
              `3D model saved to ${outPath} (${status.pipeline_type || "512"} ` +
              `pipeline, ${status.texture_size || 1024}px textures` +
              `${Number.isInteger(status.seed) ? `, seed ${status.seed}` : ""}). ` +
              "Tell the user where the file is; open it in any GLB viewer " +
              "(Blender, macOS Quick Look, https://gltf-viewer.donmccurdy.com). " +
              "Powered by Microsoft TRELLIS.2-4B.",
          };
        },
      });

      editor.add({
        name: "comfy_download",
        description:
          "Save the result files of a ComfyUI kit job (the `comfyui` tools) onto " +
          "THIS machine. Those tools only return handles like job:<id>/<file> " +
          "because the images are generated and kept sealed on the host; call " +
          "this with the job_id (all files of the job) or one handle to download " +
          "them with your key and get the local paths. Do this as soon as a " +
          "job is done: the host deletes results about an hour after you " +
          "download them (48 hours at the latest).",
        input: {
          type: "object",
          properties: {
            job_id: {
              type: "string",
              description: "Job id from run_workflow / get_job_status; downloads every output file.",
            },
            handle: {
              type: "string",
              description: "One file, as job:<id>/<file> (instead of job_id).",
            },
            output_dir: {
              type: "string",
              description:
                "Folder to save into (absolute, or relative to the home directory; ~ is " +
                "expanded). Default ~/.mtplx/comfy-out/.",
            },
          },
          additionalProperties: false,
        },
        options: { codemode: false },
        execute: async (input, context) => {
          if (!installed) {
            return { content: "The MTPLX client is not installed: re-run the installer." };
          }
          const want = typeof input.output_dir === "string" ? input.output_dir.trim() : "";
          const dir = want
            ? path.resolve(os.homedir(), want.replace(/^~/, os.homedir()))
            : COMFY_OUT_DIR;
          let files = [];
          try {
            if (typeof input.handle === "string" && input.handle) {
              const m = COMFY_HANDLE.exec(input.handle.trim());
              if (!m || m[1] !== "job") throw new Error("handle must look like job:<id>/<file>");
              files = [{ job: m[2], name: m[3] }];
            } else if (typeof input.job_id === "string" && input.job_id) {
              const id = input.job_id.trim().replace(/[^A-Za-z0-9-]/g, "");
              const res = await comfyFetch(`${COMFY_API}/v1/jobs/${id}`, { signal: context.signal });
              const info = await res.json();
              if (info.status !== "done" && !(info.files || []).length) {
                return {
                  content: `Job ${id} is ${info.status || "not finished"}; it has no files yet. Wait for it with wait_for_job, then call this again.`,
                };
              }
              files = (info.files || []).map((f) => ({ job: id, name: f.name }));
            } else {
              return { content: "Give a job_id or a handle." };
            }
            if (!files.length) return { content: "That job produced no files." };
            await mkdir(dir, { recursive: true });
            const saved = [];
            for (const f of files) {
              const res = await comfyFetch(
                `${COMFY_API}/v1/jobs/${f.job}/files/${encodeURIComponent(f.name)}`,
                { signal: context.signal },
              );
              let dest = path.join(dir, safeName(f.name));
              if (existsSync(dest)) {
                const ext = path.extname(dest);
                dest = path.join(dir, `${path.basename(dest, ext)}-${f.job}${ext}`);
              }
              await writeFile(dest, Buffer.from(await res.arrayBuffer()));
              saved.push(dest);
            }
            return {
              content:
                `Saved ${saved.length} file${saved.length === 1 ? "" : "s"}:\n` +
                saved.join("\n") +
                "\nTell the user where they are. They are decrypted copies on this machine; " +
                "the host keeps the sealed originals for about an hour.",
            };
          } catch (e) {
            return { content: `Download failed: ${String(e.message || e).slice(0, 300)}` };
          }
        },
      });

      editor.add({
        name: "comfy_upload",
        description:
          "Send a local image to the host so the ComfyUI kit tools can use it as an " +
          "input (editing, inspiration, masks, upscaling). The kit cannot read files on " +
          "this machine; this uploads the image sealed to your key and returns a handle " +
          "like upload:<id>/<file>. Pass that handle as image_path (or in a list of " +
          "images) to run_workflow / run_preset / postprocess_saved_output. Result " +
          "handles from earlier jobs (job:<id>/<file>) work the same way, no upload needed.",
        input: {
          type: "object",
          properties: {
            path: {
              type: "string",
              description: "Local image file (PNG, JPEG, WebP, AVIF; up to 50 MB). ~ is expanded.",
            },
          },
          required: ["path"],
          additionalProperties: false,
        },
        options: { codemode: false },
        execute: async (input, context) => {
          if (!installed) {
            return { content: "The MTPLX client is not installed: re-run the installer." };
          }
          try {
            const file = path.resolve(
              os.homedir(),
              String(input.path || "").trim().replace(/^~/, os.homedir()),
            );
            const data = await readFile(file);
            if (data.length > 50 * 1024 * 1024) throw new Error("larger than 50 MB");
            const res = await comfyFetch(
              `${COMFY_API}/v1/uploads?name=${encodeURIComponent(safeName(file))}`,
              {
                method: "POST",
                headers: { "Content-Type": "application/octet-stream" },
                body: data,
                signal: context.signal,
              },
            );
            const out = await res.json();
            return {
              content:
                `Uploaded ${path.basename(file)} (${out.bytes} bytes), sealed to your key. ` +
                `Handle: ${out.handle}\nUse it as image_path in the comfyui tools. ` +
                "The host deletes uploads after 24 hours.",
            };
          } catch (e) {
            return { content: `Upload failed: ${String(e.message || e).slice(0, 300)}` };
          }
        },
      });
    });
  },
});
