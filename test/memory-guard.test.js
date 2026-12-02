import test from "node:test";
import assert from "node:assert/strict";
import childProcess from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

import {
  evictFindFilter,
  buildEvictScript,
  gatewayIsIdle,
  heapSummary,
  parseGatewayStatus,
  wantIdleRestart,
} from "../src/memory-guard.js";

const idleStatus = {
  shutdownBudget: {
    activeWork: { rootRequests: 0, cronRuns: 0, sessionMutations: 0, terminalPersistence: 0, lifecycleWrites: 0 },
    writeCustody: [],
  },
  processMemory: { rssBytes: 1772797952, heapUsedBytes: 638971832, heapTotalBytes: 690544640, externalBytes: 43457583, arrayBuffersBytes: 5648954 },
  sessions: { count: 345 },
};

function listed(includeSqlite) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "evict-"));
  fs.writeFileSync(path.join(dir, "small.bin"), Buffer.alloc(10_000));
  for (const n of ["big.bin", "big.sqlite", "big.db", "big.sqlite-wal", "big.sqlite-shm", "big.sqlite-journal"]) {
    fs.writeFileSync(path.join(dir, n), Buffer.alloc(2 * 1024 * 1024));
  }
  const out = childProcess.spawnSync("find", [dir, ...evictFindFilter({ includeSqlite })], { encoding: "utf8" }).stdout;
  fs.rmSync(dir, { recursive: true, force: true });
  return out.trim().split("\n").map((p) => path.basename(p)).sort();
}

test("busy: evict only big non-database files", () => {
  assert.deepEqual(listed(false), ["big.bin"]);
});

test("idle: also evict SQLite databases, never WAL/SHM/journal", () => {
  assert.deepEqual(listed(true), ["big.bin", "big.db", "big.sqlite"]);
});

test("evict script is valid sh and takes the dirs as arguments", () => {
  const script = buildEvictScript({ includeSqlite: true });
  assert.match(script, /-size \+1M/);
  assert.match(script, /^find "\$@"/);
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "evict-"));
  fs.writeFileSync(path.join(dir, "big.bin"), Buffer.alloc(2 * 1024 * 1024));
  const r = childProcess.spawnSync("sh", ["-c", script, "_", dir], { encoding: "utf8" });
  // dd iflag=nocache is GNU-only; the box is Linux. Elsewhere dd errors are swallowed.
  if (process.platform === "linux") assert.equal(r.status, 0);
  assert.ok(fs.existsSync(path.join(dir, "big.bin")), "evicting never deletes files");
  fs.rmSync(dir, { recursive: true, force: true });
});

test("parseGatewayStatus skips CLI noise and survives garbage", () => {
  assert.equal(parseGatewayStatus('deprecated flag\n{"a":1}').a, 1);
  assert.equal(parseGatewayStatus("no json"), null);
  assert.equal(parseGatewayStatus('{"a":'), null);
  assert.equal(parseGatewayStatus(undefined), null);
});

test("gatewayIsIdle only when every activeWork counter is zero", () => {
  assert.equal(gatewayIsIdle(idleStatus), true);
  const busy = structuredClone(idleStatus);
  busy.shutdownBudget.activeWork.cronRuns = 1;
  assert.equal(gatewayIsIdle(busy), false);
  const custody = structuredClone(idleStatus);
  custody.shutdownBudget.writeCustody = [{ x: 1 }];
  assert.equal(gatewayIsIdle(custody), false);
});

test("gatewayIsIdle treats unknown shapes as busy", () => {
  assert.equal(gatewayIsIdle(null), false);
  assert.equal(gatewayIsIdle({}), false);
  assert.equal(gatewayIsIdle({ shutdownBudget: { activeWork: {} } }), false);
  assert.equal(gatewayIsIdle({ shutdownBudget: { activeWork: { a: "0" } } }), false);
});

test("heapSummary formats the status memory block", () => {
  assert.match(heapSummary(idleStatus), /rss=1691MB heapUsed=609MB heapTotal=659MB external=41MB arrayBuffers=5MB sessions=345/);
  assert.equal(heapSummary({}), null);
});

const cfg = { nightRssMb: 2000, dayRssMb: 3200, windowStartUtc: 21, windowHours: 2, minUptimeMs: 3_600_000, minGapMs: 10_800_000 };
const base = { rssMb: 2500, uptimeMs: 5 * 3_600_000, sinceLastMs: Infinity, hourUtc: 21 };

test("night window restarts a bloated gateway", () => {
  assert.equal(wantIdleRestart(base, cfg), "night-window");
  assert.equal(wantIdleRestart({ ...base, hourUtc: 22 }, cfg), "night-window");
  assert.equal(wantIdleRestart({ ...base, hourUtc: 23 }, cfg), null);
  assert.equal(wantIdleRestart({ ...base, hourUtc: 20 }, cfg), null);
});

test("window wraps past midnight", () => {
  const c = { ...cfg, windowStartUtc: 23, windowHours: 3 };
  assert.equal(wantIdleRestart({ ...base, hourUtc: 0 }, c), "night-window");
  assert.equal(wantIdleRestart({ ...base, hourUtc: 1 }, c), "night-window");
  assert.equal(wantIdleRestart({ ...base, hourUtc: 2 }, c), null);
});

test("small gateway is left alone", () => {
  assert.equal(wantIdleRestart({ ...base, rssMb: 1500 }, cfg), null);
});

test("day threshold applies at any hour, can be disabled", () => {
  assert.equal(wantIdleRestart({ ...base, rssMb: 3300, hourUtc: 10 }, cfg), "day-threshold");
  assert.equal(wantIdleRestart({ ...base, rssMb: 3300, hourUtc: 10 }, { ...cfg, dayRssMb: 0 }), null);
});

test("restart guards: young gateway and recent restart", () => {
  assert.equal(wantIdleRestart({ ...base, uptimeMs: 600_000 }, cfg), null);
  assert.equal(wantIdleRestart({ ...base, sinceLastMs: 3_600_000 }, cfg), null);
  assert.equal(wantIdleRestart({ ...base, rssMb: null }, cfg), null);
});

test("windowHours 0 disables night restarts", () => {
  assert.equal(wantIdleRestart(base, { ...cfg, windowHours: 0 }), null);
});
