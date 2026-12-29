// A stand-in for bolo-api (:8080) and bolo-web (:3000) in deploy/test-edge.sh. It answers with the name of the backend
// and the request headers it got, and with the same Cache-Control values the real Next.js server sends.
import http from "node:http";
import crypto from "node:crypto";
import zlib from "node:zlib";

const PAGE = `<!DOCTYPE html><title>Bolo</title><a href="mailto:someone@example.com">someone@example.com</a>${"<p>Bolo</p>".repeat(400)}`;

function server(name) {
  return http.createServer((req, res) => {
    const path = req.url.split("?")[0];
    res.setHeader("Server", "stub");
    if (name === "web") {
      const send = (type, cache, body) => { res.writeHead(200, { "Content-Type": type, ...(cache && { "Cache-Control": cache }) }); res.end(body); };
      if (path === "/privacy") return send("text/html; charset=utf-8", "s-maxage=31536000", PAGE);
      if (path === "/bare") return send("text/html; charset=utf-8", null, PAGE);
      if (path === "/gzipped") {
        res.writeHead(200, { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "s-maxage=31536000", "Content-Encoding": "gzip" });
        return res.end(zlib.gzipSync(PAGE));
      }
      if (path === "/sw.js" || path.startsWith("/worklets/")) return send("application/javascript; charset=UTF-8", "public, max-age=0", "/* js */");
      if (path.startsWith("/_next/static/")) return send("application/javascript; charset=UTF-8", "public, max-age=31536000, immutable", "/* js */");
    }
    res.writeHead(200, { "Content-Type": "application/json", "Cache-Control": "no-store" });
    res.end(JSON.stringify({ backend: name, url: req.url, headers: req.headers }));
  });
}

const api = server("api");
// Just enough WebSocket: accept, then send back each short text frame with the client address the API would see.
api.on("upgrade", (req, socket) => {
  if (req.url.startsWith("/ws/refused")) return socket.end("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
  const accept = crypto.createHash("sha1").update(req.headers["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest("base64");
  socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
  socket.on("error", () => {});
  socket.on("data", (d) => {
    if ((d[0] & 0x0f) !== 1) return socket.end();
    const len = d[1] & 0x7f, mask = d.subarray(2, 6);
    const text = Buffer.from(d.subarray(6, 6 + len)).map((b, i) => b ^ mask[i % 4]).toString();
    const reply = Buffer.from(`${text} from ${req.headers["x-forwarded-for"] ?? "nobody"}`);
    socket.write(Buffer.concat([Buffer.from([0x81, reply.length]), reply]));
  });
});
api.listen(8080);
server("web").listen(3000);
