#!/usr/bin/env bun
// Drive the socutil page in a real browser over CDP: list, connect, send, receive, disconnect.
//
//   bun ui-smoke.mjs
//   bun ui-smoke.mjs --chrome /path/to/chrome
//
// This is the half `e2e.mjs` cannot see: it proves the embedded page's own wiring (EventSource, base64
// decoding, the form, the status line) against a real engine. It needs a Chromium-compatible browser;
// when none is found it prints SKIP and exits 0, because the server-side e2e is the mandatory test and
// this one is an enhancement. Set CHROME to point at one that is not in the usual place.
import net from "node:net";
import fs from "node:fs";
import path from "node:path";
import { spawn } from "node:child_process";

const here = import.meta.dir;
const scratch = path.join(here, ".tmp", "socutil-ui-smoke");
const sockDir = path.join(scratch, "sockdir");
const sockPath = path.join(sockDir, "demo.sock");
const profile = path.join(scratch, "chrome-profile");
const exe = path.join(here, "zig-out", "bin", process.platform === "win32" ? "socutil.exe" : "socutil");

const argv = process.argv.slice(2);
const chromeAt = argv.indexOf("--chrome");
const candidates = [
  chromeAt >= 0 ? argv[chromeAt + 1] : undefined,
  process.env.CHROME,
  "C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe",
  "C:\\Program Files (x86)\\Google\\Chrome\\Application\\chrome.exe",
  process.env.LOCALAPPDATA ? path.join(process.env.LOCALAPPDATA, "Google", "Chrome", "Application", "chrome.exe") : undefined,
  "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
  "/usr/bin/google-chrome",
  "/usr/bin/chromium",
  "/usr/bin/chromium-browser",
].filter(Boolean);
const chrome = candidates.find((candidate) => fs.existsSync(candidate));

if (!chrome) {
  console.log("SKIP: no Chromium-compatible browser found (set CHROME or use --chrome)");
  process.exit(0);
}
if (!fs.existsSync(exe)) {
  console.error(`socutil executable not found at ${exe}`);
  console.error("build it first: zig build (from the project root) - see README.md");
  process.exit(1);
}

fs.mkdirSync(sockDir, { recursive: true });
fs.rmSync(sockPath, { force: true });
fs.rmSync(profile, { recursive: true, force: true });

const fixture = net.createServer((socket) => {
  socket.write("demo online\n");
  socket.on("data", (data) => {
    if (data.toString("utf8").trim() === "bye") return socket.end();
    socket.write("echo:" + data.toString("utf8"));
  });
});
await new Promise((resolve, reject) => {
  fixture.once("error", reject);
  fixture.listen(sockPath, resolve);
});

const server = Bun.spawn([exe, "--port", "0", "--dir", sockDir], { stdout: "pipe", stderr: "pipe" });
let chromeProcess;
let binaryServer;
let binaryFixture;
let binaryScratch;

const cleanup = () => {
  try {
    chromeProcess?.kill();
  } catch {}
  try {
    server.kill();
  } catch {}
  try {
    fixture.close();
  } catch {}
  fs.rmSync(sockPath, { force: true });
};
process.on("exit", cleanup);

let base;
{
  let output = "";
  const reader = server.stdout.getReader();
  const deadline = Date.now() + 10_000;
  while (Date.now() < deadline) {
    const { value, done } = await reader.read();
    if (done) break;
    output += Buffer.from(value).toString("utf8");
    const match = /socutil listening on (http:\/\/[^\s/]+)\//.exec(output);
    if (match) {
      base = match[1];
      break;
    }
  }
  if (!base) {
    console.error("socutil did not print a listening URL");
    await stop(1);
  }
}

let cdpPort;
for (let port = 9224; port < 9240 && !chromeProcess; port += 1) {
  const child = spawn(
    chrome,
    [
      "--headless=new",
      `--remote-debugging-port=${port}`,
      `--user-data-dir=${profile}`,
      "--no-first-run",
      "--no-default-browser-check",
      "--disable-gpu",
      base + "/",
    ],
    { stdio: "ignore" },
  );
  await Bun.sleep(400);
  if (child.exitCode === null) {
    chromeProcess = child;
    cdpPort = port;
  }
}
if (!chromeProcess) {
  console.error("could not start a browser with a debugging port");
  await stop(1);
}

async function target() {
  for (let i = 0; i < 60; i += 1) {
    try {
      const listing = await (await fetch(`http://127.0.0.1:${cdpPort}/json`)).json();
      const page = listing.find((entry) => entry.type === "page" && entry.url.startsWith(base));
      if (page) return page;
    } catch {}
    await Bun.sleep(200);
  }
  throw new Error("the browser never offered a page target");
}

async function readListeningUrl(proc) {
  let output = "";
  const reader = proc.stdout.getReader();
  const deadline = Date.now() + 10_000;
  while (Date.now() < deadline) {
    const { value, done } = await reader.read();
    if (done) break;
    output += Buffer.from(value).toString("utf8");
    const match = /socutil listening on (http:\/\/[^\s/]+)\//.exec(output);
    if (match) return match[1];
  }
  throw new Error("server did not print a listening URL");
}

const page = await target();
const socket = new WebSocket(page.webSocketDebuggerUrl);
let next = 1;
const pending = new Map();
const exceptions = [];
socket.addEventListener("message", (message) => {
  const data = JSON.parse(message.data);
  if (data.method === "Runtime.exceptionThrown") {
    exceptions.push(
      data.params.exceptionDetails.exception?.description ?? data.params.exceptionDetails.text,
    );
  }
  const waiter = pending.get(data.id);
  if (waiter) {
    pending.delete(data.id);
    waiter(data);
  }
});
await new Promise((resolve) => socket.addEventListener("open", resolve));
await send("Runtime.enable", {});

function send(method, params) {
  return new Promise((resolve) => {
    const id = next++;
    pending.set(id, resolve);
    socket.send(JSON.stringify({ id, method, params }));
  });
}

const evaluate = async (expression) => {
  const answer = await send("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true });
  if (answer.result?.exceptionDetails) {
    throw new Error(
      answer.result.exceptionDetails.exception?.description ?? answer.result.exceptionDetails.text,
    );
  }
  return answer.result?.result?.value;
};

async function waitFor(expression, label, timeoutMs = 10_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await evaluate(expression)) return;
    await Bun.sleep(100);
  }
  throw new Error("timed out waiting for " + label);
}

const report = [];
const check = (name, ok, detail = "") =>
  report.push(`${ok ? "ok  " : "FAIL"} ${name}${detail ? " - " + detail : ""}`);

async function scenario(label, kind) {
  await waitFor("document.querySelectorAll('.socket').length === 1", `the socket list (${label})`);
  check(
    `[${label}] the page lists the fixture socket`,
    String(await evaluate("document.querySelector('.socket').title")) === sockPath,
  );
  check(
    `[${label}] the page reports idle`,
    String(await evaluate("document.getElementById('status').textContent")) === "idle",
  );

  await evaluate("document.querySelector('.socket').click(); true");
  await waitFor("document.getElementById('input').disabled === false", `the input to enable (${label})`);
  check(
    `[${label}] connecting enables input`,
    String(await evaluate("document.getElementById('status').textContent")) === "connected",
  );
  const actualKind = String(await evaluate("state.session && state.session.kind"));
  check(
    `[${label}] the session uses the ${kind} transport`,
    actualKind === kind,
    JSON.stringify(actualKind),
  );
  check(
    `[${label}] the session selects the socket by name`,
    String(await evaluate("state.session && state.session.name")) === "sockdir.demo.sock",
  );
  check(
    `[${label}] the page keeps the path for display only`,
    String(await evaluate("document.querySelector('.socket').title")) === sockPath,
  );
  await waitFor(
    "document.getElementById('output').textContent.includes('demo online')",
    `the greeting (${label})`,
  );

  await evaluate(
    "const input=document.getElementById('input'); input.value='hello'; document.getElementById('input-form').requestSubmit(); true",
  );
  await waitFor(
    "document.getElementById('output').textContent.includes('echo:hello')",
    `the echo (${label})`,
  );

  await evaluate("document.getElementById('disconnect').click(); true");
  await waitFor("document.getElementById('status').textContent === 'idle'", `the disconnect (${label})`);
  check(
    `[${label}] disconnect resets the page`,
    String(await evaluate("document.getElementById('target').textContent")) === "not connected",
  );
}

function makeBinaryFrame(type, payload) {
  const body = Buffer.isBuffer(payload) ? payload : Buffer.from(payload);
  const frame = Buffer.alloc(6 + body.length);
  frame[0] = type;
  frame[1] = 0;
  frame.writeUInt32LE(body.length, 2);
  body.copy(frame, 6);
  return frame;
}

const binaryState = {
  helloCount: 0,
  hello: null,
  resizeCount: 0,
  cancelCount: 0,
  badFrame: false,
};

function binaryFixtureHandler(socket) {
  let buffer = Buffer.alloc(0);
  const send = (type, payload) => {
    if (!socket.destroyed) socket.write(makeBinaryFrame(type, payload));
  };

  socket.on("data", (chunk) => {
    buffer = Buffer.concat([buffer, chunk]);
    while (buffer.length >= 6) {
      const type = buffer[0];
      const flags = buffer[1];
      const length = buffer.readUInt32LE(2);
      if (flags !== 0 || length > 16 * 1024 * 1024) {
        binaryState.badFrame = true;
        socket.end();
        return;
      }
      if (buffer.length < 6 + length) break;
      const payload = buffer.subarray(6, 6 + length);
      buffer = buffer.subarray(6 + length);

      if (type === 0x01) {
        binaryState.helloCount += 1;
        try {
          binaryState.hello = JSON.parse(payload.toString("utf8"));
        } catch {
          binaryState.badFrame = true;
        }
        const hello = makeBinaryFrame(
          0x01,
          JSON.stringify({ v: 1, session: "ui-test", rows: 24, cols: 80, width_px: 0, height_px: 0 }),
        );
        // Split the server HELLO across two writes so the page must reassemble a frame.
        socket.write(hello.subarray(0, 3));
        setTimeout(() => {
          if (!socket.destroyed) {
            socket.write(
              Buffer.concat([hello.subarray(3), makeBinaryFrame(0x03, "binary online\n")]),
            );
          }
        }, 20);
      } else if (type === 0x02) {
        send(0x03, Buffer.concat([Buffer.from("echo:"), payload]));
      } else if (type === 0x04) {
        binaryState.resizeCount += 1;
        send(0x03, "[resize]\n");
      } else if (type === 0x05) {
        binaryState.cancelCount += 1;
        send(0x06, JSON.stringify({ status: 130, errtext: "canceled" }));
        socket.end();
      } else {
        binaryState.badFrame = true;
        socket.end();
      }
    }
  });
}

try {
  await scenario("ws", "ws");

  // The same page over the tail transport, reloaded with ?transport=sse.
  await send("Page.navigate", { url: base + "/?transport=sse" });
  await scenario("sse", "sse");

  // A configured binary socket: HELLO, STDOUT, RESIZE, CANCEL and EXIT over binary WS frames.
  binaryScratch = path.join(scratch, "binary");
  fs.rmSync(binaryScratch, { recursive: true, force: true });
  fs.mkdirSync(binaryScratch, { recursive: true });
  const binarySock = path.join(binaryScratch, "binary.sock");
  binaryState.helloCount = 0;
  binaryState.hello = null;
  binaryState.resizeCount = 0;
  binaryState.cancelCount = 0;
  binaryState.badFrame = false;
  binaryFixture = net.createServer(binaryFixtureHandler);
  await new Promise((resolve, reject) => {
    binaryFixture.once("error", reject);
    binaryFixture.listen(binarySock, resolve);
  });
  const binaryConfig = path.join(binaryScratch, "config.json");
  fs.writeFileSync(
    binaryConfig,
    JSON.stringify({
      sockets: [
        {
          name: "bin",
          path: binarySock,
          protocol: "binary",
          command: "ui.bin",
          args: ["--demo"],
          cwd: "/tmp",
        },
      ],
    }),
  );
  binaryServer = Bun.spawn([exe, "--config", binaryConfig, "--port", "0"], {
    stdout: "pipe",
    stderr: "pipe",
  });
  const binaryBase = await readListeningUrl(binaryServer);
  await send("Page.navigate", { url: binaryBase + "/" });
  await waitFor("document.querySelectorAll('.socket').length === 1", "the binary socket list");
  check(
    "the binary socket is marked in the list",
    String(await evaluate("document.querySelector('.socket-dir').textContent")).includes("binary"),
  );
  check(
    "the cancel action starts hidden",
    Boolean(await evaluate("document.getElementById('cancel').hidden")),
  );
  await evaluate("document.querySelector('.socket').click(); true");
  await waitFor("document.getElementById('input').disabled === false", "the binary input to enable");
  await waitFor(
    "document.getElementById('output').textContent.includes('binary online')",
    "the binary greeting",
  );
  check("the binary session uses the binary protocol", String(await evaluate("state.session && state.session.protocol")) === "binary");
  check("the page sends exactly one client HELLO", binaryState.helloCount === 1, String(binaryState.helloCount));
  check("the HELLO carries configured command", binaryState.hello?.command === "ui.bin", JSON.stringify(binaryState.hello));
  check("the HELLO carries configured args", JSON.stringify(binaryState.hello?.args) === '["--demo"]');
  check("the HELLO carries configured cwd", binaryState.hello?.cwd === "/tmp");
  check("the HELLO carries a measured size", binaryState.hello?.rows > 0 && binaryState.hello?.cols > 0);
  check(
    "the classic binary page reports a text surface, not a tty",
    JSON.stringify(binaryState.hello?.tty) === '{"stdin":false,"stdout":false,"stderr":false}',
    JSON.stringify(binaryState.hello?.tty),
  );
  check(
    "the classic binary page reports TERM=dumb",
    binaryState.hello?.env?.TERM === "dumb",
    JSON.stringify(binaryState.hello?.env),
  );
  check(
    "the cancel action is available for binary mode",
    !Boolean(await evaluate("document.getElementById('cancel').hidden")),
  );

  await evaluate(
    "const input=document.getElementById('input'); input.value='hello'; document.getElementById('input-form').requestSubmit(); true",
  );
  await waitFor(
    "document.getElementById('output').textContent.includes('echo:hello')",
    "the binary echo",
  );

  await evaluate("window.dispatchEvent(new Event('resize')); true");
  {
    const deadline = Date.now() + 5_000;
    while (binaryState.resizeCount === 0 && Date.now() < deadline) await Bun.sleep(50);
  }
  await waitFor(
    "document.getElementById('output').textContent.includes('[resize]')",
    "the binary resize",
  );
  check("the page sends RESIZE on window resize", binaryState.resizeCount > 0, String(binaryState.resizeCount));

  await evaluate("document.getElementById('cancel').click(); true");
  await waitFor(
    "document.getElementById('status').textContent === 'idle'",
    "the binary cancel to finish",
  );
  await waitFor(
    "document.getElementById('output').textContent.includes('[exit 130')",
    "the binary EXIT display",
  );
  check("the page sends CANCEL", binaryState.cancelCount === 1, String(binaryState.cancelCount));
  check("the cancel action hides after EXIT", Boolean(await evaluate("document.getElementById('cancel').hidden")));
  check("no text control frames reached the binary fixture", binaryState.badFrame === false);

  // The self-contained xterm.js + JSX6 demo page against the same configured binary socket.
  await send("Page.navigate", { url: binaryBase + "/xterm" });
  await waitFor(
    "document.querySelector('.xterm') && document.querySelector('.demo-toolbar')",
    "the xterm demo page",
  );
  await waitFor(
    "Array.from(document.querySelectorAll('button')).some((button) => button.textContent === 'Connect' && !button.disabled)",
    "the xterm connect action",
  );
  await evaluate(
    "Array.from(document.querySelectorAll('button')).find((button) => button.textContent === 'Connect').click(); true",
  );
  await waitFor(
    "document.querySelector('.demo-status').textContent.includes('connected')",
    "the xterm binary connection",
  );
  await waitFor(
    "(document.querySelector('.xterm-rows')?.textContent || '').includes('binary online')",
    "the xterm binary greeting",
  );
  check("the xterm page sends a client HELLO", binaryState.helloCount >= 2, String(binaryState.helloCount));
  check("the xterm HELLO uses the configured command", binaryState.hello?.command === "ui.bin", JSON.stringify(binaryState.hello));
  check(
    "the xterm HELLO reports a terminal surface",
    JSON.stringify(binaryState.hello?.tty) === '{"stdin":true,"stdout":true,"stderr":false}',
    JSON.stringify(binaryState.hello?.tty),
  );
  check(
    "the xterm HELLO reports TERM=xterm-256color",
    binaryState.hello?.env?.TERM === "xterm-256color",
    JSON.stringify(binaryState.hello?.env),
  );
  await evaluate(
    "Array.from(document.querySelectorAll('button')).find((button) => button.textContent === 'Cancel').click(); true",
  );
  await waitFor(
    "document.querySelector('.demo-status').textContent.includes('exit 130')",
    "the xterm EXIT status",
  );

  check("no page exception was thrown", exceptions.length === 0, exceptions.join(" | "));
} catch (error) {
  report.push("FAIL " + (error?.stack ?? error));
}

console.log(report.join("\n"));
const failed = report.filter((line) => line.startsWith("FAIL")).length;
console.log(`${report.length - failed} ok, ${failed} failed`);
await stop(failed === 0 ? 0 : 1);

async function stop(code) {
  try {
    chromeProcess?.kill();
    await Promise.race([new Promise((resolve) => chromeProcess?.once("exit", resolve)), Bun.sleep(2000)]);
  } catch {}
  try {
    binaryServer?.kill();
    await Promise.race([binaryServer?.exited, Bun.sleep(2000)]);
  } catch {}
  try {
    server.kill();
    await Promise.race([server.exited, Bun.sleep(2000)]);
  } catch {}
  try {
    await new Promise((resolve) => fixture.close(resolve));
  } catch {}
  try {
    await new Promise((resolve) => binaryFixture?.close(resolve));
  } catch {}
  fs.rmSync(sockPath, { force: true });
  if (binaryScratch) fs.rmSync(binaryScratch, { recursive: true, force: true });
  process.exit(code);
}
