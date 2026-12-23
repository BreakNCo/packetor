// On a redeploy the first pass of packetor-config/sync.sh runs while the previous container's gateway still owns the
// state on the shared volume, and OpenClaw then refuses `config set` (seen 23 Dec 2026). The wrapper runs the script
// again once its own gateway is up. True when the first pass left something unapplied.
export function syncNeedsRerun({ code, output } = {}) {
  return code !== 0 || /^\[packetor-config\] \S+: FAILED /m.test(output || "");
}
