// The agent's only way out. Forwards one route to one fixed upstream and adds
// the token, which the agent never sees. Everything else is refused.
const http = require("http"), https = require("https"), fs = require("fs");

const upstream = new URL(process.env.UPSTREAM);
const MAX_BODY = 20 * 1024 * 1024;
const MAX_REQUESTS = Number(process.env.MAX_REQUESTS);
const MAX_ACTIVE = 4;
let total = 0, active = 0;

const log = (...a) => console.log(new Date().toISOString(), ...a);
const refuse = (res, code, message) => {
  log("REFUSED", code, message);
  if (res.headersSent) return res.destroy();
  res.writeHead(code, { "content-type": "application/json", connection: "close" });
  res.end(JSON.stringify({ error: { message: "sandbox gateway: " + message } }));
};

http.createServer((req, res) => {
  if (req.method !== "POST" || req.url !== "/openai/v1/chat/completions")
    return refuse(res, 403, `${req.method} ${req.url.slice(0, 100)} is not allowed`);
  if (total >= MAX_REQUESTS) return refuse(res, 403, `session limit of ${MAX_REQUESTS} requests reached`);
  if (active >= MAX_ACTIVE) return refuse(res, 429, "too many requests at once");
  total++; active++;
  res.on("close", () => active--);

  const chunks = [];
  let size = 0;
  req.on("data", (c) => {
    size += c.length;
    if (size > MAX_BODY) { req.removeAllListeners("end"); req.pause(); return refuse(res, 413, "request too large"); }
    chunks.push(c);
  });
  req.on("end", () => {
    const body = Buffer.concat(chunks), n = total;
    log(`request ${n}: ${body.length} bytes`);
    const out = (upstream.protocol === "https:" ? https : http).request(upstream, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "content-length": body.length,
        authorization: "Bearer " + fs.readFileSync("/run/token", "utf8").trim(),
      },
    }, (up) => {
      log(`request ${n}: HTTP ${up.statusCode}`);
      res.writeHead(up.statusCode, { "content-type": up.headers["content-type"] || "application/json" });
      up.pipe(res);
      up.on("error", () => res.destroy());
    });
    out.setTimeout(600000, () => out.destroy(new Error("timed out")));
    out.on("error", (e) => refuse(res, 502, "upstream error: " + (e.code || e.message)));
    res.on("close", () => out.destroy());
    out.end(body);
  });
}).listen(8080, "0.0.0.0", () => log("ready"));
