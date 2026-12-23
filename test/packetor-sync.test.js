import assert from "node:assert/strict";
import childProcess from "node:child_process";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import { syncNeedsRerun } from "../src/packetor-sync.js";

test("syncNeedsRerun: only when the first pass left something unapplied", () => {
  assert.equal(syncNeedsRerun({ code: 0, output: "[packetor-config] config: x already set\n[packetor-config] done\n" }), false);
  assert.equal(syncNeedsRerun({ code: 0, output: "[packetor-config] skills: update failed, keeping abc\n" }), false);
  assert.equal(syncNeedsRerun({ code: 0, output: "a\n[packetor-config] config: FAILED to set skills.load.watch\n" }), true);
  assert.equal(syncNeedsRerun({ code: 124, output: "" }), true);
});

const freePort = () =>
  new Promise((resolve) => {
    const s = net.createServer().listen(0, "127.0.0.1", () => {
      const { port } = s.address();
      s.close(() => resolve(port));
    });
  });

// Starts the real wrapper with a fake `openclaw` (its `gateway run` just listens) and a fake sync.sh whose first
// pass reports `first`. Returns the wrapper's log once the gateway is up and things have settled.
async function boot(first) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "packetor-boot-"));
  const bin = path.join(dir, "bin");
  const state = path.join(dir, "state");
  fs.mkdirSync(bin);
  fs.mkdirSync(state);
  fs.mkdirSync(path.join(dir, "packetor-config"));
  fs.writeFileSync(path.join(state, "openclaw.json"), "{}");
  fs.writeFileSync(
    path.join(bin, "openclaw"),
    `#!/usr/bin/env node
const a = process.argv.slice(2);
if (a.includes("gateway") && a.includes("run")) {
  require("node:http").createServer((q, r) => r.end("ok")).listen(Number(a[a.indexOf("--port") + 1]), "127.0.0.1");
  setTimeout(() => process.exit(0), 20000);
}
`,
    { mode: 0o755 },
  );
  fs.writeFileSync(
    path.join(dir, "packetor-config", "sync.sh"),
    `if [ -f "${dir}/ran" ]; then echo "[packetor-config] second pass"; exit 0; fi
touch "${dir}/ran"; echo "${first}"
`,
  );
  const child = childProcess.spawn(process.execPath, [path.resolve("src", "server.js")], {
    cwd: dir,
    env: {
      PATH: `${bin}:${process.env.PATH}`,
      HOME: dir,
      PORT: String(await freePort()),
      INTERNAL_GATEWAY_PORT: String(await freePort()),
      OPENCLAW_STATE_DIR: state,
      OPENCLAW_WORKSPACE_DIR: path.join(dir, "ws"),
    },
  });
  let out = "";
  child.stdout.on("data", (d) => (out += d));
  child.stderr.on("data", (d) => (out += d));
  const until = async (re, ms) => {
    for (const end = Date.now() + ms; Date.now() < end && !re.test(out); ) await new Promise((r) => setTimeout(r, 100));
  };
  await until(/gateway ready/, 15000);
  await until(/second pass/, 2000);
  child.kill("SIGKILL");
  return out;
}

test("the wrapper runs sync.sh again after the gateway is up when a setting was refused", async () => {
  const out = await boot("[packetor-config] config: FAILED to set skills.load.watch");
  assert.match(out, /second pass/, out);
  assert.ok(out.indexOf("gateway ready") < out.indexOf("second pass"), out);
});

test("the wrapper runs sync.sh once when everything applied", async () => {
  const out = await boot("[packetor-config] done");
  assert.match(out, /gateway ready/, out);
  assert.doesNotMatch(out, /second pass|running it again/);
});
