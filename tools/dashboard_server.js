// Live dashboard server for Supraland Online.
// Spawns the REAL Lua sync engine (dashboard_driver.lua) and bridges it to the
// browser: SSE for state, POST /cmd for actions. No external dependencies.
const http = require("http");
const fs = require("fs");
const path = require("path");
const { spawn, execSync } = require("child_process");

const ROOT = path.resolve(__dirname, "..");
const PORT = process.env.PORT || 3000;
const WEB = path.join(__dirname, "dashboard");

function findLua() {
  const local = path.join(ROOT, ".toolchain/lua-5.4.6/lua");
  if (fs.existsSync(local)) return local;
  // Build the toolchain on demand (Linux/macOS).
  try {
    console.log("Building Lua toolchain (first run)...");
    execSync("bash tools/build_toolchain.sh", { cwd: ROOT, stdio: "inherit" });
    if (fs.existsSync(local)) return local;
  } catch (e) { /* fall through */ }
  return "lua"; // hope it's on PATH
}

const LUA = findLua();
console.log("Using Lua:", LUA);
const driver = spawn(LUA, [path.join(__dirname, "dashboard_driver.lua")], { cwd: ROOT });

let latest = null;
const clients = new Set();
let buf = "";
driver.stdout.on("data", (chunk) => {
  buf += chunk.toString();
  let idx;
  while ((idx = buf.indexOf("\n")) >= 0) {
    const line = buf.slice(0, idx); buf = buf.slice(idx + 1);
    if (!line.trim()) continue;
    try {
      latest = JSON.parse(line);
      const payload = `data: ${JSON.stringify(latest)}\n\n`;
      for (const res of clients) { try { res.write(payload); } catch (e) {} }
    } catch (e) { console.error("bad driver line:", line.slice(0, 120)); }
  }
});
driver.stderr.on("data", (d) => console.error("[driver]", d.toString().trim()));
driver.on("exit", (code) => { console.log("driver exited", code); });

function send(cmd) { try { driver.stdin.write(JSON.stringify(cmd) + "\n"); } catch (e) {} }

// Drive the animation clock.
setInterval(() => send({ cmd: "tick" }), 60);
// SSE heartbeat.
setInterval(() => { for (const res of clients) { try { res.write(": hb\n\n"); } catch (e) {} } }, 15000);

const MIME = { ".html": "text/html", ".js": "text/javascript", ".css": "text/css" };
const server = http.createServer((req, res) => {
  // Allow the Arena preview host / iframe embedding.
  res.setHeader("Access-Control-Allow-Origin", "*");
  if (req.url === "/events") {
    res.writeHead(200, { "Content-Type": "text/event-stream", "Cache-Control": "no-cache", Connection: "keep-alive", "X-Accel-Buffering": "no" });
    res.write(": connected\n\n");
    if (latest) res.write(`data: ${JSON.stringify(latest)}\n\n`);
    clients.add(res);
    req.on("close", () => clients.delete(res));
    return;
  }
  if (req.url === "/cmd" && req.method === "POST") {
    let body = "";
    req.on("data", (c) => (body += c));
    req.on("end", () => {
      try { send(JSON.parse(body)); res.writeHead(200, { "Content-Type": "application/json" }); res.end('{"ok":true}'); }
      catch (e) { res.writeHead(400); res.end('{"ok":false}'); }
    });
    return;
  }
  let file = req.url === "/" ? "/index.html" : req.url.split("?")[0];
  const fp = path.join(WEB, path.normalize(file).replace(/^(\.\.[/\\])+/, ""));
  if (!fp.startsWith(WEB) || !fs.existsSync(fp)) { res.writeHead(404); res.end("not found"); return; }
  res.writeHead(200, { "Content-Type": MIME[path.extname(fp)] || "application/octet-stream" });
  fs.createReadStream(fp).pipe(res);
});

server.listen(PORT, "0.0.0.0", () => console.log(`Supraland Online dashboard on http://0.0.0.0:${PORT}`));