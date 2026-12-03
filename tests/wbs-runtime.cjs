#!/usr/bin/env node
"use strict";

// Run against an SBM-generated config, or { node, config } fixture:
// node tests/wbs-runtime.cjs <fixture.json> <sing-box executable>
// Every listener and dial target is replaced with a loopback endpoint. Other
// nodes, DNS servers and outbounds are excluded from this isolated runtime test.
const assert = require("node:assert/strict");
const crypto = require("node:crypto");
const fs = require("node:fs/promises");
const http = require("node:http");
const net = require("node:net");
const os = require("node:os");
const path = require("node:path");
const tls = require("node:tls");
const { execFile, spawn } = require("node:child_process");
const { promisify } = require("node:util");

const execute = promisify(execFile);
const HOST = "127.0.0.1";
const TIMEOUT = 6000;
const CHROME_SIGNATURE_ALGORITHMS = [
  "ecdsa_secp256r1_sha256", "rsa_pss_rsae_sha256", "rsa_pkcs1_sha256",
  "ecdsa_secp384r1_sha384", "rsa_pss_rsae_sha384", "rsa_pkcs1_sha384",
  "rsa_pss_rsae_sha512", "rsa_pkcs1_sha512",
].join(":");
const children = new Set();
const servers = new Set();
const sockets = new Set();
const secrets = new Set();
const targetTlsErrors = [];
let temporaryDirectory;
let cleanupPromise;

function redact(value) {
  let output = String(value);
  for (const secret of secrets) {
    if (secret) output = output.split(secret).join("[redacted]");
  }
  return output;
}

function trackSocket(socket) {
  sockets.add(socket);
  socket.once("close", () => sockets.delete(socket));
  return socket;
}

async function listen(server) {
  servers.add(server);
  server.on("connection", trackSocket);
  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, HOST, () => {
      server.off("error", reject);
      resolve();
    });
  });
  return server.address().port;
}

async function closeServer(server) {
  if (!server.listening) return;
  await new Promise((resolve) => server.close(resolve));
  servers.delete(server);
}

function cleanup() {
  if (cleanupPromise) return cleanupPromise;
  cleanupPromise = (async () => {
    for (const socket of sockets) socket.destroy();
    const results = await Promise.allSettled(
      [...children].map((child) => new Promise((resolve, reject) => {
        const exited = () => child.exitCode !== null || child.signalCode !== null;
        if (exited() || child.pid === undefined) return resolve();
        let timer;
        const finished = () => {
          clearTimeout(timer);
          child.off("exit", finished);
          resolve();
        };
        const terminate = (signal) => {
          if (exited()) return finished();
          try { child.kill(signal); } catch (error) {
            clearTimeout(timer);
            child.off("exit", finished);
            reject(error);
          }
        };
        child.once("exit", finished);
        // Only signal our own ChildProcess objects, then wait for actual exit.
        timer = setTimeout(() => terminate("SIGKILL"), 1500);
        terminate("SIGTERM");
      })),
    );
    await Promise.allSettled([...servers].map(closeServer));
    const failures = results.filter((result) => result.status === "rejected");
    if (failures.length) {
      throw new AggregateError(failures.map((result) => result.reason), "Test child cleanup failed");
    }
    if (temporaryDirectory) {
      await fs.rm(temporaryDirectory, { recursive: true, force: true });
    }
  })();
  return cleanupPromise;
}

// Minimal DER encoding for an ephemeral, locally trusted test certificate.
// The key and certificate stay in memory; no OpenSSL/package installation is needed.
function der(tag, ...parts) {
  const value = Buffer.concat(parts);
  let length;
  if (value.length < 128) {
    length = Buffer.from([value.length]);
  } else {
    const bytes = [];
    for (let size = value.length; size; size >>>= 8) bytes.unshift(size & 255);
    length = Buffer.from([0x80 | bytes.length, ...bytes]);
  }
  return Buffer.concat([Buffer.from([tag]), length, value]);
}

function testCertificate(serverName) {
  // Chrome advertises ECDSA/RSA certificate signatures, but not Ed25519.
  // Certificate keys are independent of the TLS key-exchange curve (X25519).
  const keys = crypto.generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const algorithm = der(0x30, der(0x06,
    Buffer.from([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02]),
  ));
  const name = der(0x30, der(0x31, der(0x30,
    der(0x06, Buffer.from([0x55, 0x04, 0x03])),
    der(0x0c, Buffer.from(serverName)),
  )));
  const utcTime = (date) => der(0x17, Buffer.from(
    date.toISOString().replace(/[-:]/g, "").slice(2, 15).replace("T", "") + "Z",
  ));
  const validity = der(0x30,
    utcTime(new Date(Date.now() - 300000)),
    utcTime(new Date(Date.now() + 86400000)),
  );
  const san = der(0x30,
    der(0x06, Buffer.from([0x55, 0x1d, 0x11])),
    der(0x04, der(0x30, der(0x82, Buffer.from(serverName)))),
  );
  // A nonzero low prefix keeps ASN.1 INTEGER positive and minimally encoded.
  const serial = Buffer.concat([Buffer.from([1]), crypto.randomBytes(16)]);
  const body = der(0x30,
    der(0xa0, der(0x02, Buffer.from([2]))), der(0x02, serial),
    algorithm, name, validity, name,
    keys.publicKey.export({ type: "spki", format: "der" }),
    der(0xa3, der(0x30, san)),
  );
  const certificate = der(0x30, body, algorithm,
    der(0x03, Buffer.from([0]), crypto.sign("sha256", body, keys.privateKey)),
  );
  const pem = "-----BEGIN CERTIFICATE-----\n"
    + certificate.toString("base64").match(/.{1,64}/g).join("\n")
    + "\n-----END CERTIFICATE-----\n";
  const parsed = new crypto.X509Certificate(pem);
  assert(parsed.verify(keys.publicKey), "Generated certificate signature is invalid");
  assert(parsed.checkHost(serverName), "Generated certificate SAN is invalid");
  return { cert: pem, key: keys.privateKey.export({ type: "pkcs8", format: "pem" }) };
}

async function runCore(binary, args) {
  try {
    return await execute(binary, args, {
      windowsHide: true, timeout: 10000, maxBuffer: 64 * 1024,
    });
  } catch (error) {
    throw new Error(`sing-box ${args[0]} failed: ${redact(error.stderr || error.message)}`);
  }
}

function startCore(binary, configPath) {
  const child = spawn(binary, ["run", "-c", configPath], {
    windowsHide: true, stdio: ["ignore", "pipe", "pipe"],
  });
  children.add(child);
  let output = "";
  child.stdout.on("data", (chunk) => { output = (output + chunk).slice(-16384); });
  child.stderr.on("data", (chunk) => { output = (output + chunk).slice(-16384); });
  let spawnError;
  child.on("error", (error) => { spawnError = error; });
  child.failure = () => spawnError
    ? redact(spawnError.message)
    : `${path.basename(configPath)} (${child.exitCode === null ? "running" : `exit ${child.exitCode}`}): ${redact(output)}`;
  child.clearOutput = () => { output = ""; };
  return child;
}

async function waitForPort(port, child) {
  const deadline = Date.now() + TIMEOUT;
  while (Date.now() < deadline) {
    if (child.exitCode !== null) throw new Error(`Core stopped before listening: ${child.failure()}`);
    const ready = await new Promise((resolve) => {
      const socket = trackSocket(net.createConnection({ host: HOST, port }));
      socket.once("connect", () => { socket.destroy(); resolve(true); });
      socket.once("error", () => resolve(false));
      socket.setTimeout(200, () => { socket.destroy(); resolve(false); });
    });
    if (ready) return;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  throw new Error(`Core did not start listening: ${child.failure()}`);
}

function tlsProbe(port, serverName, marker) {
  return new Promise((resolve) => {
    let secure = false;
    let data = "";
    let settled = false;
    const socket = trackSocket(tls.connect({
      host: HOST, port, servername: serverName || "", rejectUnauthorized: false,
      minVersion: "TLSv1.3", maxVersion: "TLSv1.3", ecdhCurve: "X25519",
      // A permissive OpenSSL probe must not conceal a Chrome-incompatible target.
      sigalgs: CHROME_SIGNATURE_ALGORITHMS,
      ALPNProtocols: ["http/1.1"],
    }));
    const finish = (outcome) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      socket.destroy();
      resolve({ outcome, secure, data });
    };
    const timer = setTimeout(() => finish("timeout"), TIMEOUT);
    socket.once("secureConnect", () => {
      secure = true;
      socket.write(`GET / HTTP/1.1\r\nHost: ${serverName || "no-sni.invalid"}\r\nConnection: close\r\n\r\n`);
    });
    socket.on("data", (chunk) => {
      data += chunk;
      if (data.includes(marker)) finish("response");
      else if (data.length > 32768) finish("oversized response");
    });
    socket.once("error", () => finish("rejected"));
    socket.once("close", () => finish("closed"));
  });
}

function plainProbe(port, serverName) {
  return new Promise((resolve) => {
    let settled = false;
    const socket = trackSocket(net.createConnection({ host: HOST, port }));
    const finish = (outcome) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      socket.destroy();
      resolve(outcome);
    };
    const timer = setTimeout(() => finish("timeout"), TIMEOUT);
    socket.once("connect", () => socket.write(`GET / HTTP/1.1\r\nHost: ${serverName}\r\n\r\n`));
    socket.on("data", () => finish("unexpected response"));
    socket.once("error", () => finish("rejected"));
    socket.once("close", () => finish("closed"));
  });
}

function readExactly(socket, size) {
  return new Promise((resolve, reject) => {
    const clear = () => {
      socket.off("readable", readable);
      socket.off("error", failed);
      socket.off("close", closed);
    };
    const failed = (error) => { clear(); reject(error); };
    const closed = () => failed(new Error("SOCKS connection closed early"));
    const readable = () => {
      const data = socket.read(size);
      if (data) { clear(); resolve(data); }
    };
    socket.on("readable", readable);
    socket.once("error", failed);
    socket.once("close", closed);
    readable();
  });
}

async function socksHttp(socksPort, targetPort) {
  const socket = trackSocket(net.createConnection({ host: HOST, port: socksPort }));
  socket.setTimeout(TIMEOUT, () => socket.destroy(new Error("SOCKS request timed out")));
  try {
    await new Promise((resolve, reject) => {
      socket.once("connect", resolve);
      socket.once("error", reject);
    });
    socket.write(Buffer.from([5, 1, 0]));
    assert.deepEqual(await readExactly(socket, 2), Buffer.from([5, 0]), "SOCKS authentication failed");
    socket.write(Buffer.from([5, 1, 0, 1, 127, 0, 0, 1, targetPort >> 8, targetPort & 255]));
    const response = await readExactly(socket, 4);
    assert.equal(response[0], 5, "Invalid SOCKS response version");
    assert.equal(response[1], 0, "SOCKS connection failed");
    if (response[3] === 1) await readExactly(socket, 6);
    else if (response[3] === 4) await readExactly(socket, 18);
    else if (response[3] === 3) await readExactly(socket, (await readExactly(socket, 1))[0] + 2);
    else throw new Error("Unknown SOCKS response address type");
    const result = new Promise((resolve, reject) => {
      let data = "";
      socket.on("data", (chunk) => { data += chunk; });
      socket.once("end", () => resolve(data));
      socket.once("error", reject);
      socket.resume();
    });
    socket.write("GET /authenticated HTTP/1.1\r\nHost: outside-whitelist.invalid\r\nConnection: close\r\n\r\n");
    return await result;
  } finally {
    socket.destroy();
  }
}

async function main() {
  const [fixturePath, binary] = process.argv.slice(2);
  assert(fixturePath && binary, "Usage: node tests/wbs-runtime.cjs <fixture.json> <sing-box executable>");
  const input = JSON.parse(await fs.readFile(fixturePath, "utf8"));
  const original = input.config || input;
  const sourceInbound = original.inbounds?.find((item) => item.type === "vless"
    && item.tls?.reality?.enabled && item.tls.reality.handshake?.server === HOST);
  assert(sourceInbound, "Fixture does not contain a loopback-protected Reality inbound");
  assert(sourceInbound.users?.length === 1
    && sourceInbound.users[0].flow === "xtls-rprx-vision",
  "Generated WBS node must contain its configured Vision user");
  const sourceGate = original.inbounds.find((item) => item.type === "direct"
    && item.listen === HOST && item.listen_port === sourceInbound.tls.reality.handshake.server_port);
  assert(sourceGate, "Reality handshake does not reference a loopback direct inbound");
  assert(!sourceGate.override_address || [HOST, "::1"].includes(sourceGate.override_address),
    "Gate preset destination must be absent or loopback; a domain can bypass missing-SNI filtering");
  const inbound = structuredClone(sourceInbound);
  const gate = structuredClone(sourceGate);
  const rules = structuredClone(original.route?.rules || [])
    .filter((rule) => Array.isArray(rule.inbound) && rule.inbound.includes(gate.tag));
  assert(rules.length > 0, "Fixture does not contain gate routing rules");
  const allowed = inbound.tls.server_name;
  assert(typeof allowed === "string" && /^[a-zA-Z0-9.-]+$/.test(allowed), "Invalid fixture SNI");
  const allow = rules.find((rule) => rule.action === "route" && rule.domain?.includes(allowed));
  assert(allow && allow.override_address === allowed && allow.override_port === 443,
    "Fixture lacks the fixed-target allow route");
  assert(rules.some((rule) => rule.action === "reject"), "Fixture lacks a fail-closed reject rule");
  assert(rules.every((rule) => ["sniff", "route", "reject"].includes(rule.action))
    && rules.filter((rule) => rule.action === "route").length === 1,
  "Isolated fixture supports exactly one fixed allow target and no additional routing actions");
  assert(rules.every((rule) => !rule.outbound || rule.outbound === allow.outbound),
    "Fixture gate routes to unexpected external outbounds");

  const version = (await runCore(binary, ["version"])).stdout.split(/\r?\n/)[0].trim();
  console.log(version);
  temporaryDirectory = await fs.mkdtemp(path.join(os.tmpdir(), "sbm-wbs-runtime-"));
  const credentials = crypto.generateKeyPairSync("x25519");
  const privateKey = credentials.privateKey.export({ format: "jwk" }).d;
  const publicKey = credentials.publicKey.export({ format: "jwk" }).x;
  const uuid = crypto.randomUUID();
  const shortId = crypto.randomBytes(8).toString("hex");
  for (const value of [privateKey, publicKey, uuid, shortId]) secrets.add(value);
  inbound.users = [{ ...inbound.users[0], uuid }];
  inbound.tls.reality.private_key = privateKey;
  inbound.tls.reality.short_id = [shortId];
  const fallbackMarker = `wbs-fallback-${crypto.randomBytes(8).toString("hex")}`;
  let targetConnections = 0;
  const target = tls.createServer({
    ...testCertificate(allowed), minVersion: "TLSv1.3", maxVersion: "TLSv1.3",
    ecdhCurve: "X25519", ALPNProtocols: ["http/1.1"],
  }, (socket) => {
    socket.on("error", () => {});
    socket.once("data", () => socket.end(
      `HTTP/1.1 200 OK\r\nContent-Length: ${fallbackMarker.length}\r\nConnection: close\r\n\r\n${fallbackMarker}`,
    ));
  });
  target.on("tlsClientError", (error) => {
    targetTlsErrors.push(`${error.code || "TLS_ERROR"}: ${error.message}`);
    if (targetTlsErrors.length > 8) targetTlsErrors.shift();
  });
  target.on("connection", () => { targetConnections += 1; });
  const targetPort = await listen(target);
  assert.equal((await tlsProbe(targetPort, allowed, fallbackMarker)).outcome, "response",
    "Local TLS 1.3 target did not answer");

  const publicReservation = net.createServer();
  const gateReservation = net.createServer();
  inbound.listen = gate.listen = HOST;
  inbound.listen_port = await listen(publicReservation);
  gate.listen_port = await listen(gateReservation);
  inbound.tls.reality.handshake = { server: HOST, server_port: gate.listen_port };
  allow.override_address = HOST;
  allow.override_port = targetPort;
  const serverConfig = {
    log: { level: "info" }, inbounds: [inbound, gate],
    outbounds: [{ type: "direct", tag: allow.outbound }],
    route: { rules, final: allow.outbound },
  };
  const serverPath = path.join(temporaryDirectory, "server.json");
  await fs.writeFile(serverPath, JSON.stringify(serverConfig), { mode: 0o600 });
  await runCore(binary, ["check", "-c", serverPath]);
  await closeServer(publicReservation);
  await closeServer(gateReservation);
  const server = startCore(binary, serverPath);
  await waitForPort(gate.listen_port, server);
  await waitForPort(inbound.listen_port, server);
  console.log("PASS generated server config accepted by the real core");

  for (const [label, port] of [["gate", gate.listen_port], ["public Reality fallback", inbound.listen_port]]) {
    const accepted = await tlsProbe(port, allowed, fallbackMarker);
    assert.equal(accepted.outcome, "response", `${label}: allowed SNI failed (${accepted.outcome})`);
    console.log(`PASS ${label}: exact SNI reaches the local TLS target`);
    for (const [name, sni] of [
      ["different SNI", "unrelated-wbs-test.invalid"],
      ["substring SNI", `prefix${allowed}`],
      ["suffix-appended SNI", `${allowed}.invalid`],
      ["subdomain SNI", `child.${allowed}`],
      ["missing SNI", ""],
    ]) {
      const before = targetConnections;
      const rejected = await tlsProbe(port, sni, fallbackMarker);
      assert(["closed", "rejected"].includes(rejected.outcome),
        `${label}: ${name} was not promptly rejected (${rejected.outcome})`);
      assert.equal(rejected.secure, false, `${label}: ${name} completed a TLS handshake`);
      assert.equal(targetConnections, before, `${label}: ${name} reached the TLS target`);
      console.log(`PASS ${label}: ${name} rejected before target dialing`);
    }
    const before = targetConnections;
    const rejected = await plainProbe(port, allowed);
    assert(["closed", "rejected"].includes(rejected), `${label}: non-TLS input was not rejected (${rejected})`);
    assert.equal(targetConnections, before, `${label}: non-TLS input reached the target`);
    console.log(`PASS ${label}: non-TLS input rejected before target dialing`);
  }

  // Expected negative probes can log asynchronously; keep authentication
  // diagnostics separate from their intentionally rejected connections.
  await new Promise((resolve) => setTimeout(resolve, 200));
  for (const child of children) child.clearOutput();
  targetTlsErrors.length = 0;
  const authenticatedMarker = `wbs-authenticated-${crypto.randomBytes(8).toString("hex")}`;
  let authenticatedRequests = 0;
  const destination = http.createServer((request, response) => {
    if (request.url === "/authenticated" && request.headers.host === "outside-whitelist.invalid") {
      authenticatedRequests += 1;
      response.writeHead(200, { "Content-Length": authenticatedMarker.length, Connection: "close" });
      response.end(authenticatedMarker);
    } else { response.writeHead(400); response.end(); }
  });
  const destinationPort = await listen(destination);
  const socksReservation = net.createServer();
  const socksPort = await listen(socksReservation);
  const clientConfig = {
    log: { level: "info" },
    inbounds: [{ type: "socks", tag: "test-socks", listen: HOST, listen_port: socksPort }],
    outbounds: [{
      type: "vless", tag: "test-proxy", server: HOST, server_port: inbound.listen_port,
      uuid, flow: "xtls-rprx-vision",
      tls: { enabled: true, server_name: allowed, utls: { enabled: true, fingerprint: "chrome" },
        reality: { enabled: true, public_key: publicKey, short_id: shortId } },
    }],
    route: { final: "test-proxy" },
  };
  const clientPath = path.join(temporaryDirectory, "client.json");
  await fs.writeFile(clientPath, JSON.stringify(clientConfig), { mode: 0o600 });
  await runCore(binary, ["check", "-c", clientPath]);
  await closeServer(socksReservation);
  const client = startCore(binary, clientPath);
  await waitForPort(socksPort, client);
  const response = await socksHttp(socksPort, destinationPort);
  assert(response.includes(authenticatedMarker),
    "Authenticated Reality+Vision connection did not reach the unrelated HTTP destination");
  assert.equal(authenticatedRequests, 1, "Expected exactly one authenticated HTTP request");
  console.log("PASS authenticated VLESS Reality+Vision via SOCKS5 reaches an unrelated local HTTP target");
  console.log("PASS all runtime checks; no external endpoint was used");
}

const deadline = setTimeout(() => {
  console.error("FAIL runtime test exceeded its 90-second deadline");
  cleanup().finally(() => process.exit(1));
}, 90000);
for (const signal of ["SIGINT", "SIGTERM"]) {
  process.once(signal, () => cleanup().finally(() => process.exit(130)));
}
main().catch(async (error) => {
  await new Promise((resolve) => setTimeout(resolve, 200));
  console.error(`FAIL ${redact(error.message)}`);
  for (const child of children) console.error(`Core diagnostics: ${child.failure()}`);
  for (const error of targetTlsErrors) console.error(`TLS target diagnostics: ${redact(error)}`);
  process.exitCode = 1;
}).finally(async () => {
  clearTimeout(deadline);
  await cleanup();
});
