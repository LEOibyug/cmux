import Foundation

extension CMUXCLI {
    private static let ompExtensionMarker = "cmux-omp-session-extension-marker"
    private static let ompExtensionFilename = "cmux-omp-session.ts"
    private static let ompExtensionSource = #"""
// cmux-omp-session-extension-marker v10
// Bridges OMP session lifecycle events into cmux's restorable session store.
// Installed by `cmux hooks omp install` or `cmux hooks setup`.
// DO NOT EDIT MANUALLY. cmux upgrades this file in place.

import { execFile, spawn } from "node:child_process";
import * as fs from "node:fs";
import * as path from "node:path";
import * as os from "node:os";
import { pathToFileURL } from "node:url";
import type { AgentEndEvent, ExtensionAPI, ExtensionContext } from "@oh-my-pi/pi-coding-agent";
import type { Token } from "@oh-my-pi/pi-utils/marked";

function firstString(...values: unknown[]): string | null {
  for (const value of values) {
    if (typeof value === "string" && value.trim().length > 0) return value.trim();
  }
  return null;
}

function resolveExecutable(name: string): string | null {
  // A launch path already identifies the executable; never replace it with
  // another installation found through PATH.
  if (path.isAbsolute(name)) return name;
  if (name.includes(path.sep)) return path.resolve(name);
  const pathEnv = process.env.PATH || "";
  for (const dir of pathEnv.split(path.delimiter)) {
    if (!dir) continue;
    const candidate = path.resolve(dir, name);
    try {
      fs.accessSync(candidate, fs.constants.X_OK);
      if (fs.statSync(candidate).isFile()) return candidate;
    } catch (_) {}
  }
  return null;
}

function looksLikeOmpExecutable(value: string): boolean {
  return path.basename(value).toLowerCase() === "omp";
}

function looksLikeOmpScript(value: string): boolean {
  const normalized = value.replaceAll("\\", "/").toLowerCase();
  const base = path.basename(normalized);
  return (
    normalized.includes("/@oh-my-pi/pi-coding-agent/") ||
    normalized.includes("/oh-my-pi/") ||
    ((base === "cli.js" || base === "cli.ts") && normalized.includes("pi-coding-agent"))
  );
}

function looksLikeJavaScriptRuntime(value: string): boolean {
  const base = path.basename(value).toLowerCase();
  return base === "node" || base === "bun" || base === "deno" || base === "tsx" || base === "ts-node";
}

function normalizedLaunchArgv(): string[] | null {
  const raw = Array.isArray(process.argv) ? process.argv.map((value) => String(value)) : [];
  if (raw.length === 0) {
    const executable = resolveExecutable("omp");
    return executable ? [executable] : null;
  }
  if (looksLikeOmpExecutable(raw[0])) {
    const executable = resolveExecutable(raw[0]);
    return executable ? [executable, ...raw.slice(1)] : null;
  }
  if (raw.length > 1 && (looksLikeOmpScript(raw[1]) || looksLikeJavaScriptRuntime(raw[0]))) {
    const executable = resolveExecutable(
      looksLikeOmpExecutable(raw[1]) || looksLikeOmpScript(raw[1]) ? raw[1] : "omp"
    );
    return executable ? [executable, ...raw.slice(2)] : null;
  }
  const executable = resolveExecutable("omp");
  return executable ? [executable, ...raw.slice(1)] : null;
}

function base64NulSeparated(values: string[]): string {
  const bytes: Buffer[] = [];
  for (const value of values) {
    bytes.push(Buffer.from(String(value), "utf8"));
    bytes.push(Buffer.from([0]));
  }
  return Buffer.concat(bytes).toString("base64");
}

function hookEnvironment(cwd: string): NodeJS.ProcessEnv {
  const env: NodeJS.ProcessEnv = { ...process.env };
  env.CMUX_OMP_PID = String(process.pid);
  if (!env.CMUX_AGENT_LAUNCH_ARGV_B64) {
    const argv = normalizedLaunchArgv();
    if (argv) {
      env.CMUX_AGENT_LAUNCH_KIND = "omp";
      env.CMUX_AGENT_LAUNCH_EXECUTABLE = argv[0];
      env.CMUX_AGENT_LAUNCH_ARGV_B64 = base64NulSeparated(argv);
      env.CMUX_AGENT_LAUNCH_CWD = cwd || process.cwd();
    }
  }
  return env;
}

interface HookInvocation {
  cmux: string;
  cwd: string;
  sessionId: string;
  payload: string;
  env: NodeJS.ProcessEnv;
}

function eventName(subcommand: string): string {
  switch (subcommand) {
    case "session-start":
      return "SessionStart";
    case "prompt-submit":
      return "UserPromptSubmit";
    case "stop":
      return "Stop";
    default:
      return subcommand;
  }
}

function textFromContent(content: unknown): string | null {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return null;
  const parts: string[] = [];
  for (const block of content) {
    if (!block || typeof block !== "object") continue;
    const typed = block as { type?: unknown; text?: unknown };
    if (typed.type === "text" && typeof typed.text === "string") parts.push(typed.text);
  }
  return parts.join("\n") || null;
}

function lastAssistantMessage(event: AgentEndEvent): string | undefined {
  for (let index = event.messages.length - 1; index >= 0; index -= 1) {
    const message = event.messages[index];
    if (!message || typeof message !== "object") continue;
    const typed = message as { role?: unknown; content?: unknown };
    if (typed.role !== "assistant") continue;
    const text = firstString(textFromContent(typed.content));
    if (text) return text;
  }
  return undefined;
}

function boundedHookText(value: string | undefined): string | undefined {
  if (value === undefined || value.length <= 32768) return value;
  return value.slice(0, 32768);
}

function isNestedArtifactSession(ctx: ExtensionContext): boolean {
  const sessionFile = firstString(ctx.sessionManager.getSessionFile());
  return sessionFile !== null && fs.existsSync(`${path.dirname(sessionFile)}.jsonl`);
}

function hookInvocation(subcommand: string, ctx: ExtensionContext, extra: Record<string, unknown> = {}): HookInvocation | null {
  if (process.env.CMUX_OMP_HOOKS_DISABLED === "1") return null;
  if (!process.env.CMUX_SURFACE_ID) return null;
  if (isNestedArtifactSession(ctx)) return null;

  const sessionId = firstString(ctx.sessionManager.getSessionId());
  if (!sessionId) return null;

  const cwd = firstString(ctx.cwd, process.cwd()) || process.cwd();
  const payload: Record<string, unknown> = {
    session_id: sessionId,
    cwd,
    hook_event_name: eventName(subcommand),
    event: eventName(subcommand),
    ...extra,
  };
  const cmux = process.env.CMUX_OMP_CMUX_BIN || "cmux";
  return {
    cmux,
    cwd,
    sessionId,
    payload: JSON.stringify(payload),
    env: hookEnvironment(cwd),
  };
}

interface RunningHook {
  completion: Promise<void>;
  cancel: () => void;
}

function startHook(invocation: HookInvocation, subcommand: string): RunningHook {
  let child: ReturnType<typeof spawn> | null = null;
  let settle = () => {};
  const terminate = () => {
    if (child && !child.killed) child.kill("SIGKILL");
  };
  const completion = new Promise<void>((resolve) => {
    let settled = false;
    const timeout = setTimeout(() => {
      terminate();
    }, 5000);
    timeout.unref();
    settle = () => {
      if (settled) return;
      settled = true;
      clearTimeout(timeout);
      resolve();
    };
    try {
      child = spawn(invocation.cmux, ["hooks", "enqueue", "omp", subcommand], {
        env: { ...invocation.env, CMUXTERM_CLI_RESPONSE_TIMEOUT_SEC: "1" },
        stdio: ["pipe", "ignore", "ignore"],
      });
      child.on("error", settle);
      child.on("close", settle);
      child.stdin.on("error", () => {});
      child.stdin.end(invocation.payload);
    } catch (_) {
      settle();
    }
  });
  return {
    completion,
    cancel: () => {
      terminate();
    },
  };
}

interface QueuedHook {
  invocation: HookInvocation;
  subcommand: string;
}

function hookPriority(subcommand: string): number {
  switch (subcommand) {
    case "stop":
      return 2;
    case "session-start":
      return 1;
    default:
      return 0;
  }
}

const maxQueuedHooks = 16;
const hookShutdownDeadlineMs = 2000;
const hookQueue: QueuedHook[] = [];
let hookWorker: Promise<void> | null = null;
let activeHook: RunningHook | null = null;
let activeHookSubcommand: string | null = null;

async function drainHookQueue(): Promise<void> {
  while (hookQueue.length > 0) {
    const next = hookQueue.shift();
    if (!next) continue;
    const running = startHook(next.invocation, next.subcommand);
    activeHook = running;
    activeHookSubcommand = next.subcommand;
    await running.completion;
    if (activeHook === running) {
      activeHook = null;
      activeHookSubcommand = null;
    }
  }
}

function startHookWorker(): void {
  if (hookWorker) return;
  hookWorker = drainHookQueue().finally(() => {
    hookWorker = null;
    if (hookQueue.length > 0) startHookWorker();
  });
}

async function waitForHookWorker(worker: Promise<void>, timeoutMs: number): Promise<boolean> {
  let completed = false;
  let timeout: ReturnType<typeof setTimeout> | null = null;
  await Promise.race([
    worker.then(() => {
      completed = true;
    }),
    new Promise<void>((resolve) => {
      timeout = setTimeout(resolve, timeoutMs);
    }),
  ]);
  if (timeout) clearTimeout(timeout);
  return completed;
}

async function awaitHookQueueDrain(): Promise<void> {
  for (let index = hookQueue.length - 1; index >= 0; index -= 1) {
    if (hookQueue[index]?.subcommand === "prompt-submit") hookQueue.splice(index, 1);
  }
  const worker = hookWorker;
  if (!worker) return;
  if (await waitForHookWorker(worker, hookShutdownDeadlineMs)) return;

  for (let index = hookQueue.length - 1; index >= 0; index -= 1) {
    if (hookQueue[index]?.subcommand !== "stop") hookQueue.splice(index, 1);
  }
  if (activeHookSubcommand !== "stop") activeHook?.cancel();
  if (await waitForHookWorker(worker, hookShutdownDeadlineMs)) return;

  hookQueue.splice(0);
  activeHook?.cancel();
  await worker;
}

function enqueueHook(invocation: HookInvocation, subcommand: string): void {
  const duplicate = hookQueue.findIndex(
    (queued) => queued.invocation.sessionId === invocation.sessionId && queued.subcommand === subcommand
  );
  if (duplicate >= 0) {
    hookQueue.splice(duplicate, 1);
    hookQueue.push({ invocation, subcommand });
  } else {
    if (hookQueue.length >= maxQueuedHooks) {
      const priority = hookPriority(subcommand);
      const evictable = hookQueue.findIndex((queued) => hookPriority(queued.subcommand) < priority);
      if (evictable >= 0) hookQueue.splice(evictable, 1);
      else return;
    }
    hookQueue.push({ invocation, subcommand });
  }
  startHookWorker();
}

function sendHook(subcommand: string, ctx: ExtensionContext, extra: Record<string, unknown> = {}): Promise<void> {
  const invocation = hookInvocation(subcommand, ctx, extra);
  if (!invocation) return Promise.resolve();
  enqueueHook(invocation, subcommand);
  return Promise.resolve();
}

// The pane's lifecycle in cmux must be owned by exactly one OMP session: the
// top-level session driving the terminal. Subagents spawned by the task tool
// run in the same process and inherit CMUX_SURFACE_ID, but each has its own
// session id; without an ownership check, every subagent's agent_end reports
// the whole pane idle while the main agent is still mid-turn, and Agent
// Hibernation then SIGHUPs the live pane (issue #9591).
//
// Ownership must live on globalThis, not in module scope: OMP loads a fresh
// copy of this module for every session in the process (each extension import
// uses a unique ?mtime= cache-busting URL), so module state is per-session
// while the pane is per-process.
interface CmuxOmpPaneOwnership {
  sessionId: string | null;
  phase?: "starting" | "running" | "idle";
  prompt?: string;
  input?: { readonly protocolVersion: number; update(ctx: ExtensionContext): void; close(): void };
  inputAPI?: ExtensionAPI;
  inputLoading?: Promise<void>;
  inputGeneration?: number;
  closeMath?: () => void;
}

const cmuxOmpGlobals = globalThis as typeof globalThis & {
  __cmuxOmpPaneOwnership?: CmuxOmpPaneOwnership;
};

function paneOwnership(): CmuxOmpPaneOwnership {
  cmuxOmpGlobals.__cmuxOmpPaneOwnership ??= { sessionId: null };
  return cmuxOmpGlobals.__cmuxOmpPaneOwnership;
}

function contextSessionId(ctx: ExtensionContext): string | null {
  return firstString(ctx.sessionManager.getSessionId());
}

function isOwnerContext(ctx: ExtensionContext): boolean {
  const sessionId = contextSessionId(ctx);
  return sessionId !== null && sessionId === paneOwnership().sessionId;
}

interface MathSpan {
  start: number;
  end: number;
  tex: string;
  display: boolean;
}

// Use the Markdown lexer shipped in the running OMP binary. It already knows
// the dollar/currency grammar, code spans, nested fences and incomplete math.
// Its tokens have no source offsets. List markers, quote prefixes, CRLF/tab
// normalization and emphasis drop no $ or backslash; count those marks in raw
// token order to locate the delimiters in the *original*, unnormalized text.
// GFM cells unescape \|, so exclude those pipes' escapes on both sides.
function mathSpans(source: string, tokens: Token[]): MathSpan[] {
  const marks = /\$|\\(?!\|)/g;
  const offsets = Array.from(source.matchAll(marks), match => match.index);
  const spans: MathSpan[] = [];
  function visit(children: Token[], cursor: number, singleRow: boolean): void {
    for (const token of children) {
      const first = cursor;
      marks.lastIndex = 0;
      while (marks.test(token.raw)) cursor++;
      if (cursor === first) continue;
      if (token.type === "math") {
        const raw = token.raw.trim();
        const open = /^(\$\$?|\\[[(])/.exec(raw)?.[1];
        if (!open || !token.text.trim()) continue; // Don't claim bare TeX environments.
        const close = open === "\\(" ? "\\)" : open === "\\[" ? "\\]" : open;
        const start = offsets[first];
        const end = offsets[cursor - 1] + (close.startsWith("\\") ? 2 : 1);
        if (raw.endsWith(close) && source.startsWith(open, start) && source.startsWith(close, end - close.length)) {
          spans.push({ start, end, tex: token.text, display: token.display && !singleRow });
        }
      } else if (token.type === "list") {
        visit(token.items, first, singleRow);
      } else if (token.type === "table") {
        // Hard breaks cannot live inside Markdown table cells.
        visit([...token.header, ...token.rows.flat()].flatMap(cell => cell.tokens), first, true);
      } else if ("tokens" in token && token.tokens && token.type !== "image") {
        visit(token.tokens, first, singleRow || token.type === "heading");
      }
    }
  }
  visit(tokens, 0, false);
  return spans;
}

// omp-math can precede us when loaded from a configured extension path. Its
// MathJax fences do not carry TeX. Recover only its generated figures, by
// matching the ordered display slots against an original message block. Never
// replace authored SVG or unrelated transforms, including edits to nearby prose.
function recoverMathFigures(drawn: string, originals: string[], scan: (text: string) => MathSpan[]): string {
  if (!drawn.includes('\n\n```svg\n<svg xmlns="http://www.w3.org/2000/svg" width="') || originals.includes(drawn)) return drawn;
  const figures = Array.from(drawn.matchAll(/\n\n```svg\n<svg xmlns="http:\/\/www\.w3\.org\/2000\/svg" width="\d+\.\d{3}" height="\d+\.\d{3}" viewBox="[-.\d\s]+" fill="currentColor">[\s\S]*?<\/svg>\n```\n\n/g));
  if (!figures.length) return drawn;
  const unchanged = scan(drawn).filter(span => span.display);
  let candidate: string | undefined;
  for (const source of originals) {
    const slots = scan(source).filter(span => span.display);
    const generated = figures.filter(match => !source.includes(match[0].trim()));
    if (!generated.length || slots.length !== generated.length + unchanged.length) continue;
    const ordered = [...generated.map(match => ({ start: match.index, end: match.index + match[0].length, tex: null })),
      ...unchanged].sort((a, b) => a.start - b.start);
    let from = 0, out = "", compatible = true;
    for (const [index, seen] of ordered.entries()) {
      const slot = slots[index];
      if (seen.tex !== null) {
        if (seen.tex !== slot.tex) { compatible = false; break; }
      } else {
        out += drawn.slice(from, seen.start) + source.slice(slot.start, slot.end);
        from = seen.end;
      }
    }
    if (!compatible) continue;
    out += drawn.slice(from);
    if (out === source) return source;
    if (candidate !== undefined && out !== candidate) return drawn; // Ambiguous tool-call segment.
    candidate = out;
  }
  return candidate ?? drawn;
}

interface MathBox { id: number; columns: number; rows: number }

// First 256 entries of Kitty's rowcolumn-diacritics.txt, in protocol index order.
const kittyDiacritics =
  "\u0305\u030D\u030E\u0310\u0312\u033D\u033E\u033F\u0346\u034A\u034B\u034C\u0350\u0351\u0352\u0357" +
  "\u035B\u0363\u0364\u0365\u0366\u0367\u0368\u0369\u036A\u036B\u036C\u036D\u036E\u036F\u0483\u0484" +
  "\u0485\u0486\u0487\u0592\u0593\u0594\u0595\u0597\u0598\u0599\u059C\u059D\u059E\u059F\u05A0\u05A1" +
  "\u05A8\u05A9\u05AB\u05AC\u05AF\u05C4\u0610\u0611\u0612\u0613\u0614\u0615\u0616\u0617\u0657\u0658" +
  "\u0659\u065A\u065B\u065D\u065E\u06D6\u06D7\u06D8\u06D9\u06DA\u06DB\u06DC\u06DF\u06E0\u06E1\u06E2" +
  "\u06E4\u06E7\u06E8\u06EB\u06EC\u0730\u0732\u0733\u0735\u0736\u073A\u073D\u073F\u0740\u0741\u0743" +
  "\u0745\u0747\u0749\u074A\u07EB\u07EC\u07ED\u07EE\u07EF\u07F0\u07F1\u07F3\u0816\u0817\u0818\u0819" +
  "\u081B\u081C\u081D\u081E\u081F\u0820\u0821\u0822\u0823\u0825\u0826\u0827\u0829\u082A\u082B\u082C" +
  "\u082D\u0951\u0953\u0954\u0F82\u0F83\u0F86\u0F87\u135D\u135E\u135F\u17DD\u193A\u1A17\u1A75\u1A76" +
  "\u1A77\u1A78\u1A79\u1A7A\u1A7B\u1A7C\u1B6B\u1B6D\u1B6E\u1B6F\u1B70\u1B71\u1B72\u1B73\u1CD0\u1CD1" +
  "\u1CD2\u1CDA\u1CDB\u1CE0\u1DC0\u1DC1\u1DC3\u1DC4\u1DC5\u1DC6\u1DC7\u1DC8\u1DC9\u1DCB\u1DCC\u1DD1" +
  "\u1DD2\u1DD3\u1DD4\u1DD5\u1DD6\u1DD7\u1DD8\u1DD9\u1DDA\u1DDB\u1DDC\u1DDD\u1DDE\u1DDF\u1DE0\u1DE1" +
  "\u1DE2\u1DE3\u1DE4\u1DE5\u1DE6\u1DFE\u20D0\u20D1\u20D4\u20D5\u20D6\u20D7\u20DB\u20DC\u20E1\u20E7" +
  "\u20E9\u20F0\u2CEF\u2CF0\u2CF1\u2DE0\u2DE1\u2DE2\u2DE3\u2DE4\u2DE5\u2DE6\u2DE7\u2DE8\u2DE9\u2DEA" +
  "\u2DEB\u2DEC\u2DED\u2DEE\u2DEF\u2DF0\u2DF1\u2DF2\u2DF3\u2DF4\u2DF5\u2DF6\u2DF7\u2DF8\u2DF9\u2DFA" +
  "\u2DFB\u2DFC\u2DFD\u2DFE\u2DFF\uA66F\uA67C\uA67D\uA6F0\uA6F1\uA8E0\uA8E1\uA8E2\uA8E3\uA8E4\uA8E5";

function mathRows(box: MathBox): string[] {
  // This is a text-width reservation, not an OMP image row. A Kitty base
  // character here would disable Markdown wrapping for *all* adjoining prose.
  // Ghostty promotes the complete formula grapheme on PTY ingress.
  const id = Array.from(box.id.toString(16).padStart(8, "0"),
    digit => String.fromCodePoint(0xe0100 + parseInt(digit, 16))).join("");
  const suffix = kittyDiacritics[box.id >>> 24] + id;
  const columns = Array.from({ length: box.columns }, (_, col) => kittyDiacritics[col] + suffix);
  return Array.from({ length: box.rows }, (_, row) => {
    const head = "\u2800" + kittyDiacritics[row];
    let line = "";
    for (const column of columns) line += head + column;
    return line;
  });
}

async function installMathRenderer(api: ExtensionAPI) {
  const surface = process.env.CMUX_SURFACE_ID;
  if (process.env.CMUX_INLINE_MATH !== "3" || process.env.CMUX_OMP_HOOKS_DISABLED === "1" || !surface ||
      !/^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/i.test(surface) || typeof api.registerAssistantTextRenderer !== "function") return;
  const [{ lexDocument }, { wrapTextWithAnsi }] = await Promise.all([
    import("@oh-my-pi/pi-tui/components/markdown"), import("@oh-my-pi/pi-tui/utils")
  ]);
  const cmux = process.env.CMUX_OMP_CMUX_BIN || process.env.CMUX_BUNDLED_CLI_PATH || "cmux";
  let context: ExtensionContext | undefined;
  let session: string | null = null;
  let disposed = false;
  let active = 0;
  let width = process.stdout.columns;
  let abort = new AbortController();
  const timestamps = new Set<number>();
  const redraw = new Set<number>();
  let frame: ReturnType<typeof setImmediate> | undefined;
  const invalidate = (ids: Iterable<number>) => {
    for (const id of ids) redraw.add(id);
    if (frame || !context || !redraw.size) return;
    frame = setImmediate(() => {
      frame = undefined;
      for (const id of redraw) context?.ui.rerenderMessage(id);
      redraw.clear();
    });
  };
  interface Job {
    params: { protocol_version: 3; surface_id: string; tex: string; display: boolean; max_columns: number };
    waiting?: Set<number>;
    rows?: string[];
  }
  const cache = new Map<string, Job>();
  const queue = new Set<Job>();
  function pump(): void {
    while (active < 3 && queue.size) {
      const job = queue.values().next().value!;
      queue.delete(job);
      active++;
      const signal = abort.signal;
      const finish = (error: unknown, stdout: string) => {
        try {
          if (!error && !signal.aborted) {
            const box = JSON.parse(stdout) as MathBox;
            if (Number.isInteger(box.id) && box.id >= 0x5a000001 && box.id <= 0x5a008000 &&
                Number.isInteger(box.columns) && box.columns >= 1 && box.columns <= job.params.max_columns &&
                Number.isInteger(box.rows) && box.rows >= 1 && box.rows <= (job.params.display ? 256 : 1)) {
              job.rows = mathRows(box);
            }
          }
        } catch (_) { /* Malformed/unavailable host: keep stock Markdown. */ }
        if (!signal.aborted) invalidate(job.waiting!);
        job.waiting = undefined;
        active--;
        pump();
      };
      try {
        execFile(cmux, ["rpc", "surface.math.prepare", JSON.stringify(job.params)],
          { encoding: "utf8", timeout: 10000, maxBuffer: 16384, signal }, finish);
      } catch (error) { finish(error, ""); }
    }
  }
  const reset = () => {
    queue.clear();
    cache.clear();
    abort.abort();
    abort = new AbortController();
  };
  const resize = () => {
    if (width === process.stdout.columns) return;
    width = process.stdout.columns;
    reset();
    invalidate(timestamps);
  };
  // A batch of formula completions redraws the same unchanged Markdown block.
  let parsed: { source: string; spans: MathSpan[] } | undefined;
  const scan = (source: string) => {
    if (parsed?.source !== source) parsed = { source, spans: mathSpans(source, lexDocument(source)) };
    return parsed.spans;
  };
  api.registerAssistantTextRenderer(({ text: drawn, message }) => {
    if (disposed) return;
    const text = drawn.includes("```svg") ? recoverMathFigures(drawn, message.content.flatMap(block =>
      block.type === "text" ? [block.text] : []), scan) : drawn;
    if (!/\$|\\[[(]/.test(text)) return;
    const spans = scan(text);
    if (!spans.length) return;
    timestamps.add(message.timestamp);
    if (!width) return;
    let from = 0, result = "";
    for (const { start, end, tex, display } of spans) {
      const line = text.slice(text.lastIndexOf("\n", start - 1) + 1, start);
      // Continue the same list/quote on subsequent display rows. Retain the
      // original marker on the first row; do not create another Markdown item.
      const lead = /^(?:(?:[ \t]*>[ \t]?)|(?:[ \t]*(?:[-+*]|\d{1,9}[.)])[ \t]+)|[ \t]+)*/.exec(line)![0];
      const indent = lead.replace(/[-+*]|\d{1,9}[.)]/g, marker => " ".repeat(marker.length));
      const columns = Math.max(1, width - 2 - indent.replaceAll("\t", "    ").length);
      const maxColumns = Math.min(columns, 256);
      const key = JSON.stringify([tex, display, maxColumns]);
      let job = cache.get(key);
      if (!job) {
        job = { params: { protocol_version: 3, surface_id: surface, tex, display, max_columns: maxColumns }, waiting: new Set() };
        cache.set(key, job);
        queue.add(job);
      }
      job.waiting?.add(message.timestamp);
      if (!job.rows) {
        if (display) {
          // Both pending and declined registrations stay on stock OMP's text
          // path; a downstream display-math plugin must not consume an image slot.
          result += text.slice(from, start) + "\\(" + text.slice(start + 2, end - 2) + "\\)";
          from = end;
        }
        continue;
      }
      const br = "  \n" + indent;
      result += text.slice(from, start);
      if (display && lead !== line) result += br;
      if (!display && line && !/\s$/.test(line)) {
        // OMP wraps an overlong unspaced word *through* its graphemes. Keep
        // an attached formula whole without adding spaces to normal prose.
        let boundary = result.length;
        while (boundary && !/\s/.test(result[boundary - 1])) boundary--;
        const row = job.rows[0];
        if (!wrapTextWithAnsi(result.slice(boundary) + row, columns).some(part => part.includes(row))) result += br;
      }
      result += job.rows.join(br);
      if (display && /^[^\S\r\n]*\S/.test(text.slice(end))) result += br;
      from = end;
    }
    // The first restored transcript can precede session_start: queue it but
    // don't send requests until this session has actually acquired the UI.
    if (context) pump();
    return from ? result + text.slice(from) : text !== drawn ? text : undefined;
  });
  const bind = (_event: unknown, ctx: ExtensionContext) => {
    if (disposed || ctx.mode !== "tui" || !ctx.hasUI || !isOwnerContext(ctx) || isNestedArtifactSession(ctx)) return;
    const next = contextSessionId(ctx);
    if (context && next !== session) {
      reset();
      parsed = undefined;
      redraw.clear();
      // The switched-to transcript may already have asked this renderer for its output.
      const keep = new Set(ctx.sessionManager.getBranch().flatMap(entry =>
        entry.type === "message" && entry.message.role === "assistant" ? [entry.message.timestamp] : []));
      for (const timestamp of timestamps) if (!keep.has(timestamp)) timestamps.delete(timestamp);
    }
    if (!context) {
      const owner = paneOwnership();
      owner.closeMath?.(); // A hot-reloaded factory supersedes the old resize listener and pending RPCs.
      owner.closeMath = close;
      process.stdout.on("resize", resize);
    }
    if (width !== process.stdout.columns) reset();
    context = ctx;
    session = next;
    width = process.stdout.columns;
    invalidate(timestamps);
  };
  // Registered after the lifecycle hooks below, which claim or transfer the pane first.
  api.on("session_start", bind);
  api.on("session_switch", bind);
  api.on("session_branch", bind);
  function close() {
    disposed = true;
    process.stdout.off("resize", resize);
    if (frame) clearImmediate(frame);
    context = undefined;
    parsed = undefined;
    reset();
    redraw.clear();
    timestamps.clear();
    if (paneOwnership().closeMath === close) paneOwnership().closeMath = undefined;
  }
  api.on("session_shutdown", close);
}

export default async function cmuxOmpSessionExtension(api: ExtensionAPI) {
  const ensureInput = async (ctx: ExtensionContext) => {
    if (!isOwnerContext(ctx) || isNestedArtifactSession(ctx) || process.env.CMUX_OMP_HOOKS_DISABLED === "1") return;
    const owner = paneOwnership();
    if (owner.inputLoading) await owner.inputLoading;
    if (!isOwnerContext(ctx)) return;
    if (owner.input && (owner.input.protocolVersion !== 2 || owner.inputAPI !== api)) {
      owner.input.close();
      owner.input = undefined;
      owner.inputAPI = undefined;
      owner.inputGeneration = (owner.inputGeneration ?? 0) + 1;
    }
    if (owner.input) {
      try { owner.input.update(ctx); } catch (_) { owner.input.close(); owner.input = undefined; }
      return;
    }
    const generation = owner.inputGeneration ?? 0;
    owner.inputLoading = (async () => {
      try {
        const root = path.join(os.homedir(), ".local/share/cmux-omp-extension");
        const entry = path.join(root, "live-input.mjs");
        for (const candidate of [root, entry]) {
          const stat = fs.lstatSync(candidate);
          if (stat.uid !== process.getuid?.() || (stat.mode & 0o022) !== 0 ||
              (candidate === root ? !stat.isDirectory() : !stat.isFile() || stat.nlink !== 1)) return;
        }
        const entryURL = pathToFileURL(entry);
        entryURL.searchParams.set("protocol", "2");
        entryURL.searchParams.set("mtime", String(fs.statSync(entry).mtimeMs));
        const bridge = await import(entryURL.href);
        if (isOwnerContext(ctx)) {
          const input = await bridge.attachLiveInput(api, ctx);
          if ((owner.inputGeneration ?? 0) === generation) {
            owner.input = input;
            owner.inputAPI = api;
          } else input?.close();
        }
      } catch (_) { /* Lifecycle hooks remain usable without the optional input component. */ }
    })();
    try { await owner.inputLoading; } finally { owner.inputLoading = undefined; }
  };
  api.on("session_start", async (_event, ctx) => {
    // Only the first bootstrap owns the pane. OMP can replay session_start
    // when loading extensions later; replaying it must not revive an idle pane.
    const ownership = paneOwnership();
    if (ownership.sessionId !== null) { await ensureInput(ctx); return; }
    ownership.sessionId = contextSessionId(ctx);
    if (!isOwnerContext(ctx)) return;
    ownership.phase = "starting";
    await sendHook("session-start", ctx);
    await ensureInput(ctx);
  });

  // In-process session transitions (/new, fork, resume, handoff) fire only on
  // the top-level runtime; subagent sessions never switch or branch. Re-pin
  // ownership to the new session id and rebind the surface in cmux.
  const adoptSwitchedSession = async (_event: unknown, ctx: ExtensionContext) => {
    const sessionId = contextSessionId(ctx);
    if (!sessionId) return;
    const ownership = paneOwnership();
    // OMP's reload() re-emits session_switch for the unchanged session file.
    // A same-id "switch" is not an ownership transition: a spurious
    // session-start would mark an idle pane running with no agent_end coming.
    if (ownership.sessionId === sessionId) { await ensureInput(ctx); return; }
    ownership.sessionId = sessionId;
    ownership.phase = "starting";
    ownership.prompt = undefined;
    await sendHook("session-start", ctx);
    await ensureInput(ctx);
  };
  api.on("session_switch", adoptSwitchedSession);
  api.on("session_branch", adoptSwitchedSession);

  api.on("before_agent_start", async (event, ctx) => {
    if (!isOwnerContext(ctx)) return;
    // OMP may prepare the same input repeatedly after system-prompt changes,
    // or prepare queued input during an existing run. Neither starts a turn.
    paneOwnership().prompt = boundedHookText(event.prompt);
  });

  api.on("agent_start", async (_event, ctx) => {
    if (!isOwnerContext(ctx)) return;
    const ownership = paneOwnership();
    if (ownership.phase === "running") return;
    ownership.phase = "running";
    const prompt = ownership.prompt;
    ownership.prompt = undefined;
    await sendHook("prompt-submit", ctx, { prompt });
  });

  api.on("agent_end", async (event, ctx) => {
    if (!isOwnerContext(ctx)) return;
    // Automatic continuations belong to the same logical turn. In particular,
    // their next agent_start must not increment cmux's active prompt depth.
    if ((event as { willContinue?: unknown }).willContinue === true) return;
    const ownership = paneOwnership();
    if (ownership.phase === "idle") return;
    ownership.phase = "idle";
    ownership.prompt = undefined;
    await sendHook("stop", ctx, { last_assistant_message: boundedHookText(lastAssistantMessage(event)) });
  });

  api.on("session_shutdown", async (_event, ctx) => {
    // A subagent session's teardown must not drain (and drop queued
    // prompt-submit entries of) the owner session's hook queue.
    if (!isOwnerContext(ctx)) return;
    paneOwnership().inputGeneration = (paneOwnership().inputGeneration ?? 0) + 1;
    paneOwnership().input?.close();
    paneOwnership().input = undefined;
    paneOwnership().inputAPI = undefined;
    await awaitHookQueueDrain();
  });
  await installMathRenderer(api);
}
"""#

    static func resolvedOmpAgentDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        // OMP_AGENT_DIR is OMP's own override and wins over PI_CODING_AGENT_DIR.
        // Both agents read the Pi variable, so someone who runs the two side by
        // side and points Pi at a directory would otherwise send OMP there too.
        // https://github.com/manaflow-ai/cmux/issues/4955
        let agentRootOverride = nonEmptyEnvironmentValue("OMP_AGENT_DIR", in: environment)
            ?? nonEmptyEnvironmentValue("PI_CODING_AGENT_DIR", in: environment)
        if let agentRoot = agentRootOverride {
            return URL(
                fileURLWithPath: NSString(string: agentRoot).expandingTildeInPath,
                isDirectory: true
            )
        }

        let home = nonEmptyEnvironmentValue("HOME", in: environment) ?? NSHomeDirectory()
        let configDir = nonEmptyEnvironmentValue("PI_CONFIG_DIR", in: environment) ?? ".omp"
        let expandedConfigDir = NSString(string: configDir).expandingTildeInPath
        let configRoot: URL
        if (expandedConfigDir as NSString).isAbsolutePath {
            configRoot = URL(fileURLWithPath: expandedConfigDir, isDirectory: true)
        } else {
            configRoot = URL(
                fileURLWithPath: NSString(string: home).expandingTildeInPath,
                isDirectory: true
            )
            .appendingPathComponent(configDir, isDirectory: true)
        }
        return configRoot.appendingPathComponent("agent", isDirectory: true)
    }

    private static func nonEmptyEnvironmentValue(_ name: String, in environment: [String: String]) -> String? {
        let trimmed = environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private func ompExtensionURL() -> URL {
        return Self.resolvedOmpAgentDirectory()
            .appendingPathComponent("extensions", isDirectory: true)
            .appendingPathComponent(Self.ompExtensionFilename, isDirectory: false)
    }

    private func existingOmpExtensionContents(at url: URL, fileManager: FileManager = .default) throws -> String {
        guard fileManager.fileExists(atPath: url.path) else { return "" }
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch {
            let message = String.localizedStringWithFormat(
                String(
                    localized: "cli.hooks.omp.error.readFailed",
                    defaultValue: "Failed to read %@"
                ),
                url.path
            )
            throw CLIError(message: "\(message): \(String(describing: error))")
        }
    }

    func installOmpExtensionHooks(_ _: AgentHookDef) throws {
        let extensionURL = ompExtensionURL()
        let fileManager = FileManager.default
        let skipConfirm = ProcessInfo.processInfo.arguments.contains("--yes")
            || ProcessInfo.processInfo.arguments.contains("-y")
        let existing = try existingOmpExtensionContents(at: extensionURL, fileManager: fileManager)
        if existing == Self.ompExtensionSource {
            print(String.localizedStringWithFormat(
                String(
                    localized: "cli.hooks.omp.alreadyUpToDate",
                    defaultValue: "OMP hooks already up to date at %@"
                ),
                extensionURL.path
            ))
            return
        }
        if !existing.isEmpty, !existing.contains(Self.ompExtensionMarker) {
            throw CLIError(message: String.localizedStringWithFormat(
                String(
                    localized: "cli.hooks.omp.error.notCmuxExtension",
                    defaultValue: "%@ exists and is not a cmux extension; leaving it alone"
                ),
                extensionURL.path
            ))
        }
        if !skipConfirm {
            Self.printInstallPreview(
                path: extensionURL.path,
                oldContent: existing,
                newContent: Self.ompExtensionSource,
                fallbackContent: Self.ompExtensionSource
            )
            print(String(localized: "cli.hooks.omp.confirmProceed", defaultValue: "\nProceed? [y/N] "), terminator: "")
            guard readLine()?.lowercased().hasPrefix("y") == true else {
                print(String(localized: "cli.hooks.omp.aborted", defaultValue: "Aborted."))
                return
            }
        }
        try fileManager.createDirectory(
            at: extensionURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Self.ompExtensionSource.write(to: extensionURL, atomically: true, encoding: .utf8)
        print(String.localizedStringWithFormat(
            String(
                localized: "cli.hooks.omp.installed",
                defaultValue: "OMP hooks installed at %@"
            ),
            extensionURL.path
        ))
    }

    func uninstallOmpExtensionHooks(_ _: AgentHookDef) throws {
        let extensionURL = ompExtensionURL()
        let fm = FileManager.default
        guard fm.fileExists(atPath: extensionURL.path) else {
            print(String.localizedStringWithFormat(
                String(
                    localized: "cli.hooks.omp.noneFound",
                    defaultValue: "No OMP cmux extension found at %@"
                ),
                extensionURL.path
            ))
            return
        }
        let existing = try existingOmpExtensionContents(at: extensionURL, fileManager: fm)
        guard existing.contains(Self.ompExtensionMarker) else {
            print(String.localizedStringWithFormat(
                String(
                    localized: "cli.hooks.omp.refuseRemoveMissingMarker",
                    defaultValue: "Refusing to remove %@: missing cmux marker"
                ),
                extensionURL.path
            ))
            return
        }
        try fm.removeItem(at: extensionURL)
        print(String.localizedStringWithFormat(
            String(
                localized: "cli.hooks.omp.removed",
                defaultValue: "Removed OMP cmux extension from %@"
            ),
            extensionURL.path
        ))
    }
}
