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
          const noteText = (extra) =>
            [
              extra,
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
          "Each run takes roughly 2.2-2.5 hours (plus queue time) — confirm " +
          "with the user before firing one; it survives session restarts via " +
          "the job id. Returns the path of the saved MP4.",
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

          return {
            content:
              `Video saved to ${outPath} (${status.duration || 5}s, ` +
              `${status.canvas || "16x9"}` +
              `${Number.isInteger(status.seed) ? `, seed ${status.seed}` : ""}). ` +
              "Tell the user where the video is; do not try to read it as text. " +
              "Powered by MiniMax-H3-Video.",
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
    });
  },
});
