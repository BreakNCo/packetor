// Pure helpers for the wrapper's memory/cost controls (no side effects, unit-tested).
//
// Railway bills the container's cgroup memory.current (RSS + page cache + kernel slab) and
// CPU seconds. Two measured cost drivers on the 8 GB box (2 Dec 2026):
//   1. The page-cache evictor forked `dd` once per file for ~75k files every 5 minutes
//      (~58 CPU-seconds per run, ~0.19 vCPU on average) while only ~217 files are large
//      enough to matter for page cache.
//   2. The gateway's RSS ratchets up after bursts of work (1.3 GB -> 3.7 GB in 5 days) and
//      never comes back down until it is restarted.

// find(1) selection for the evictor. Only files over 1 MiB can hold a meaningful amount of
// page cache; skipping the rest cuts the forks from ~75k to a few hundred. WAL, SHM and
// journal files are always excluded (SQLite maps the shared-memory index and the WAL is hot
// while writing).
//
// SQLite database files are included only while the bot is idle. Measured 2 Dec 2026:
// dropping the cache of the three big agent/state DBs freed 448 MB and only 1 MB came back
// in the next 100 s (nothing reads them while idle). But a cold read from the volume costs
// about 2 ms per page, so during active runs the DB cache is left alone.
export const EVICT_MIN_SIZE = "+1M";
const EVICT_BASE = ["-xdev", "-type", "f", "-size", EVICT_MIN_SIZE, "!", "-name", "*-wal", "!", "-name", "*-shm", "!", "-name", "*-journal"];

export function evictFindFilter({ includeSqlite }) {
  return includeSqlite ? [...EVICT_BASE] : [...EVICT_BASE, "!", "-name", "*.sqlite*", "!", "-name", "*.db"];
}

export function buildEvictScript({ includeSqlite = false } = {}) {
  const q = (s) => `"${s}"`;
  const filter = evictFindFilter({ includeSqlite })
    .map((a) => (/[*!]/.test(a) ? q(a) : a))
    .join(" ");
  return (
    `find "$@" ${filter} -print0 2>/dev/null` +
    " | xargs -0 -r -n64 sh -c 'for f; do dd if=\"$f\" iflag=nocache count=0 2>/dev/null; done' _"
  );
}

// `openclaw gateway call status --json` prints some noise before the JSON object.
export function parseGatewayStatus(output) {
  const text = String(output ?? "");
  const start = text.indexOf("{");
  if (start < 0) return null;
  try {
    return JSON.parse(text.slice(start));
  } catch {
    return null;
  }
}

// True only when the gateway reports no work in flight at all. Anything unknown (missing
// fields, failed call) counts as busy so we never restart on a guess.
export function gatewayIsIdle(status) {
  const active = status?.shutdownBudget?.activeWork;
  if (!active || typeof active !== "object") return false;
  const values = Object.values(active);
  if (values.length === 0) return false;
  if (!values.every((v) => typeof v === "number" && v === 0)) return false;
  const custody = status?.shutdownBudget?.writeCustody;
  return !Array.isArray(custody) || custody.length === 0;
}

export function heapSummary(status) {
  const m = status?.processMemory;
  if (!m) return null;
  const mb = (b) => (typeof b === "number" ? Math.round(b / 1048576) : "?");
  return `rss=${mb(m.rssBytes)}MB heapUsed=${mb(m.heapUsedBytes)}MB heapTotal=${mb(m.heapTotalBytes)}MB external=${mb(m.externalBytes)}MB arrayBuffers=${mb(m.arrayBuffersBytes)}MB sessions=${status?.sessions?.count ?? "?"}`;
}

// Decide whether an idle gateway should be restarted to give back ratcheted memory.
// Cheap inputs only; the caller confirms idleness with the status RPC afterwards.
//   rssMb        current gateway RSS
//   uptimeMs     gateway process age
//   sinceLastMs  time since the last memory-driven restart (Infinity if none)
//   hourUtc      current UTC hour 0-23
// cfg:
//   nightRssMb   restart inside the quiet window when RSS is above this
//   dayRssMb     restart at any hour when RSS is above this (0 disables)
//   windowStartUtc / windowHours  quiet window (windowHours 0 disables the night restart)
//   minUptimeMs, minGapMs  guards against restart loops
export function wantIdleRestart({ rssMb, uptimeMs, sinceLastMs, hourUtc }, cfg) {
  if (!rssMb || uptimeMs < cfg.minUptimeMs || sinceLastMs < cfg.minGapMs) return null;
  if (cfg.dayRssMb && rssMb > cfg.dayRssMb) return "day-threshold";
  if (cfg.windowHours > 0 && cfg.nightRssMb && rssMb > cfg.nightRssMb) {
    const offset = (hourUtc - cfg.windowStartUtc + 24) % 24;
    if (offset < cfg.windowHours) return "night-window";
  }
  return null;
}
