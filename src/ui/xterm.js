import { Terminal } from "/vendor/xterm.mjs";
import { FitAddon } from "/vendor/addon-fit.mjs";
import { h, insert } from "/vendor/jsx6.mjs";

const encoder = new TextEncoder();
const FRAME = { hello: 0x01, stdin: 0x02, stdout: 0x03, resize: 0x04, cancel: 0x05, exit: 0x06, control: 0x07 };
const MAX_PAYLOAD = 16 * 1024 * 1024;
/// A WebSocket message must fit the relay's 64 KiB read buffer; a frame is split into several
/// STDIN frames, each in its own message. 32 KiB leaves headroom.
const STDIN_CHUNK = 32 * 1024;

const state = {
  sockets: [],
  socket: null,
  ws: null,
  terminal: null,
  fit: null,
  decoder: new TextDecoder(),
  buffer: new Uint8Array(0),
  helloSeen: false,
  cancelSent: false,
  exiting: false,
};

function randomId() {
  if (typeof crypto.randomUUID === "function") return crypto.randomUUID();
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
}

function frame(type, payload) {
  const body = payload instanceof Uint8Array ? payload : encoder.encode(payload ?? "");
  const out = new Uint8Array(6 + body.length);
  out[0] = type;
  out[1] = 0;
  new DataView(out.buffer).setUint32(2, body.length, true);
  out.set(body, 6);
  return out;
}

function send(type, payload) {
  if (!state.ws || state.ws.readyState !== WebSocket.OPEN || state.exiting) return false;
  state.ws.send(frame(type, payload));
  return true;
}

function sendHello() {
  const socket = state.socket;
  if (!socket) return;
  const hello = {
    v: 1,
    command: socket.command,
    args: Array.isArray(socket.args) ? socket.args : [],
    cwd: socket.cwd || "/",
    tty: { stdin: true, stdout: true, stderr: false },
    env: { TERM: "xterm-256color" },
    rows: state.terminal.rows,
    cols: state.terminal.cols,
    width_px: 0,
    height_px: 0,
  };
  send(FRAME.hello, encoder.encode(JSON.stringify(hello)));
}

function sendResize() {
  if (!state.helloSeen || !state.terminal) return;
  send(FRAME.resize, encoder.encode(JSON.stringify({
    rows: state.terminal.rows,
    cols: state.terminal.cols,
    width_px: 0,
    height_px: 0,
  })));
}

function sendInput(data) {
  const bytes = encoder.encode(data);
  let pending = [];
  const flush = () => {
    if (pending.length !== 0) {
      const bytes = new Uint8Array(pending);
      for (let offset = 0; offset < bytes.length; offset += STDIN_CHUNK) {
        send(FRAME.stdin, bytes.slice(offset, offset + STDIN_CHUNK));
      }
      pending = [];
    }
  };
  for (const byte of bytes) {
    if (byte !== 0x03) {
      pending.push(byte);
      continue;
    }
    flush();
    if (state.cancelSent) {
      closeSocket(true);
      return;
    }
    send(FRAME.cancel, new Uint8Array(0));
    state.cancelSent = true;
    status("cancel sent", "error");
    // Bytes after Ctrl-C in the same chunk belong to a session that is ending; drop them.
    return;
  }
  flush();
}

function handleFrame(type, payload) {
  switch (type) {
    case FRAME.hello: {
      state.helloSeen = true;
      let session = "";
      try {
        const hello = JSON.parse(new TextDecoder().decode(payload));
        session = hello.session ? " · " + hello.session : "";
      } catch {
        // The session id is informational; the stdout path still works.
      }
      status("connected" + session, "ok");
      return;
    }
    case FRAME.stdout:
      state.terminal.write(state.decoder.decode(payload, { stream: true }));
      return;
    case FRAME.exit: {
      let message = "closed";
      try {
        const info = JSON.parse(new TextDecoder().decode(payload));
        message = "exit " + info.status + (info.errtext ? ": " + info.errtext : "");
      } catch {
        // Keep the fallback message.
      }
      state.exiting = true;
      state.terminal.write("\r\n[" + message + "]\r\n");
      status(message, "error");
      closeSocket(true);
      return;
    }
    case FRAME.control:
      return;
    default:
      return;
  }
}

function handleBytes(data) {
  const incoming = new Uint8Array(data);
  const merged = new Uint8Array(state.buffer.length + incoming.length);
  merged.set(state.buffer, 0);
  merged.set(incoming, state.buffer.length);

  let offset = 0;
  while (merged.length - offset >= 6) {
    const view = new DataView(merged.buffer, merged.byteOffset + offset, merged.length - offset);
    const type = merged[offset];
    const flags = merged[offset + 1];
    const length = view.getUint32(2, true);
    if (flags !== 0 || length > MAX_PAYLOAD) {
      status("invalid binary frame", "error");
      closeSocket(true);
      return;
    }
    if (offset + 6 + length > merged.length) break;
    const payload = merged.slice(offset + 6, offset + 6 + length);
    handleFrame(type, payload);
    if (state.exiting) return;
    offset += 6 + length;
  }
  state.buffer = merged.slice(offset);
}

function closeSocket(fromExit = false) {
  const ws = state.ws;
  state.ws = null;
  state.helloSeen = false;
  state.cancelSent = false;
  if (state.terminal) state.terminal.options.disableStdin = true;
  if (ws) {
    try {
      ws.close();
    } catch {
      // Best effort.
    }
  }
  if (!fromExit) {
    state.exiting = false;
    status("idle");
  }
  updateButtons();
}

function connect() {
  const socket = state.socket;
  if (!socket) return;
  closeSocket(true);
  state.exiting = false;
  state.helloSeen = false;
  state.cancelSent = false;
  state.buffer = new Uint8Array(0);
  state.decoder = new TextDecoder();
  state.terminal.reset();
  state.terminal.options.disableStdin = false;
  state.terminal.focus();

  const id = randomId();
  const scheme = location.protocol === "https:" ? "wss:" : "ws:";
  const ws = new WebSocket(scheme + "//" + location.host + "/api/ws?id=" + encodeURIComponent(id) +
    "&name=" + encodeURIComponent(socket.name));
  ws.binaryType = "arraybuffer";
  state.ws = ws;
  status("connecting…", "busy");
  updateButtons();

  ws.addEventListener("open", () => {
    if (state.ws !== ws) return;
    state.fit.fit();
    sendHello();
    status("connected", "ok");
    updateButtons();
  });
  ws.addEventListener("message", (event) => {
    if (state.ws !== ws) return;
    if (typeof event.data === "string") {
      status("unexpected text frame", "error");
      return;
    }
    handleBytes(event.data);
  });
  ws.addEventListener("error", () => {
    if (state.ws === ws) status("connection error", "error");
  });
  ws.addEventListener("close", () => {
    if (state.ws !== ws) return;
    state.ws = null;
    state.helloSeen = false;
    state.cancelSent = false;
    state.terminal.options.disableStdin = true;
    if (!state.exiting) status("closed", "error");
    updateButtons();
  });
}

async function loadSockets() {
  try {
    const response = await fetch("/api/sockets", { cache: "no-store" });
    if (!response.ok) throw new Error("HTTP " + response.status);
    const payload = await response.json();
    state.sockets = (payload.sockets || []).filter((socket) =>
      socket.protocol === "binary" && typeof socket.command === "string" && socket.command.length > 0);
    socketSelect.replaceChildren();
    if (state.sockets.length === 0) {
      socketSelect.append(h("option", { value: "" }, "no configured binary sockets"));
      state.socket = null;
      status("no binary sockets", "error");
    } else {
      state.sockets.forEach((socket, index) => {
        socketSelect.append(h("option", { value: String(index) }, socket.name + " — " + socket.command));
      });
      socketSelect.value = "0";
      state.socket = state.sockets[0];
      status("idle");
    }
    updateButtons();
  } catch (error) {
    status("cannot list sockets: " + error.message, "error");
    updateButtons();
  }
}

function updateButtons() {
  const connected = state.ws !== null;
  connectButton.disabled = !state.socket || connected;
  disconnectButton.disabled = !connected;
  cancelButton.disabled = !connected || state.cancelSent;
}

function status(text, kind = "") {
  statusNode.textContent = text;
  statusNode.className = "demo-status" + (kind ? " " + kind : "");
}

const socketSelect = h("select", {
  "aria-label": "binary socket",
  onchange: () => {
    const index = Number(socketSelect.value);
    state.socket = Number.isInteger(index) ? state.sockets[index] || null : null;
    updateButtons();
  },
});
const connectButton = h("button", { type: "button", onclick: connect }, "Connect");
const disconnectButton = h("button", {
  type: "button",
  onclick: () => {
    closeSocket(false);
    state.terminal.write("\r\n[disconnected]\r\n");
  },
}, "Disconnect");
const cancelButton = h("button", {
  type: "button",
  onclick: () => {
    if (state.cancelSent) return;
    if (send(FRAME.cancel, new Uint8Array(0))) {
      state.cancelSent = true;
      status("cancel sent", "error");
      updateButtons();
    }
  },
}, "Cancel");
const refreshButton = h("button", { type: "button", onclick: loadSockets }, "Refresh");
const statusNode = h("span", { class: "demo-status" }, "idle");
const terminalHost = h("div", { class: "demo-host", id: "terminal-host" });

const app = h("div", { class: "demo" }, [
  h("header", { class: "demo-top" }, [
    h("h1", {}, "socutil xterm"),
    h("a", { href: "/vendor/NOTICE.md", target: "_blank", rel: "noopener" }, "notices"),
    h("a", { href: "/" }, "classic UI"),
  ]),
  h("div", { class: "demo-toolbar" }, [
    socketSelect,
    connectButton,
    disconnectButton,
    cancelButton,
    refreshButton,
    statusNode,
  ]),
  h("div", { class: "demo-note" }, [
    "Binary sockets only. Add ",
    h("code", {}, '{"protocol":"binary","command":"…","args":[],"cwd":"/"}'),
    " to a configured socket, then connect. Ctrl-C sends CANCEL.",
  ]),
  terminalHost,
]);
insert(document.body, app);
document.getElementById("boot")?.remove();

const terminal = new Terminal({
  cursorBlink: true,
  convertEol: false,
  fontFamily: 'ui-monospace, "Cascadia Mono", Consolas, monospace',
  fontSize: 14,
  scrollback: 5000,
  theme: {
    background: "#0b0e12",
    foreground: "#d5dde6",
    cursor: "#59b8ff",
    selectionBackground: "#2b3a4a",
  },
});
const fit = new FitAddon();
terminal.loadAddon(fit);
terminal.open(terminalHost);
terminal.options.disableStdin = true;
state.terminal = terminal;
state.fit = fit;

terminal.onData(sendInput);
terminal.onResize(sendResize);
terminal.onTitleChange((title) => {
  if (title) document.title = title + " — socutil";
});

let resizeTimer = null;
window.addEventListener("resize", () => {
  clearTimeout(resizeTimer);
  resizeTimer = setTimeout(() => {
    state.fit.fit();
  }, 100);
});
window.addEventListener("beforeunload", () => closeSocket(true));

requestAnimationFrame(() => {
  state.fit.fit();
  updateButtons();
  loadSockets();
});
