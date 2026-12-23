#!/usr/bin/env bash
# Packetor config-as-code. Idempotent, never fatal, safe to run any number of times.
#
# Runs on every container start (called by src/server.js before the gateway starts) and by hand:
#   bash /app/packetor-config/sync.sh
#
# What it does:
#   1. skills     keep the packetor-skills clone on the volume up to date (fast-forward only)
#   2. config     apply OpenClaw settings: skills load path, #leads-capture mention rule
#   2c. telegram  route the leads-capture topic of the Packets Agency Telegram group to the lead flow (telegram.json)
#   2b. mcporter  add missing MCP servers (Firecrawl) to the Discord agent's mcporter.json
#   3. agents     keep a managed routing block in the Discord agent's AGENTS.md
#                 (text from <skills>/<name>/agents-block.md, else agents-blocks/<name>.md)
#
# Env (all optional):
#   GITHUB_PAT_TOKEN            read-only token for the private skills repo (never written to disk)
#   PACKETOR_SKILLS_DIR         default /data/workspace/packetor-skills
#   PACKETOR_SKILLS_REPO        default https://github.com/BreakNCo/packetor-skills.git
#   PACKETOR_SKILLS_REF         default main
#   PACKETOR_DISCORD_WORKSPACE  default /data/workspace-discord-ops
#   OPENCLAW_STATE_DIR          default /data/.openclaw
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILLS_DIR="${PACKETOR_SKILLS_DIR:-/data/workspace/packetor-skills}"
SKILLS_REPO="${PACKETOR_SKILLS_REPO:-https://github.com/BreakNCo/packetor-skills.git}"
SKILLS_REF="${PACKETOR_SKILLS_REF:-main}"
DISCORD_WS="${PACKETOR_DISCORD_WORKSPACE:-/data/workspace-discord-ops}"
STATE_DIR="${OPENCLAW_STATE_DIR:-/data/.openclaw}"

log() { echo "[packetor-config] $*"; }

# ---------------------------------------------------------------- 1. skills
sync_skills() {
  if ! command -v git >/dev/null 2>&1; then log "skills: git missing, skipped"; return; fi
  local askpass="" rc=0
  if [ -n "${GITHUB_PAT_TOKEN:-}" ]; then
    askpass="$(mktemp)"; chmod 700 "$askpass"
    # The script only echoes the env var at run time; the token is not stored in the file.
    printf '#!/bin/sh\necho "$GITHUB_PAT_TOKEN"\n' > "$askpass"
    export GIT_ASKPASS="$askpass"
  fi
  export GIT_TERMINAL_PROMPT=0
  local g=(git -c credential.helper= -c credential.username=x-access-token)

  if [ ! -d "$SKILLS_DIR/.git" ]; then
    if [ -z "${GITHUB_PAT_TOKEN:-}" ]; then
      log "skills: $SKILLS_DIR missing and GITHUB_PAT_TOKEN not set, cannot clone"
    else
      mkdir -p "$(dirname "$SKILLS_DIR")"
      if "${g[@]}" clone --quiet --branch "$SKILLS_REF" "$SKILLS_REPO" "$SKILLS_DIR" 2>&1 | sed 's/^/[packetor-config] git: /'; then
        log "skills: cloned $SKILLS_REPO@$SKILLS_REF"
      fi
    fi
  else
    # Keep the remote free of credentials.
    git -C "$SKILLS_DIR" remote set-url origin "$SKILLS_REPO" 2>/dev/null
    if [ -z "${GITHUB_PAT_TOKEN:-}" ]; then
      log "skills: GITHUB_PAT_TOKEN not set, leaving $SKILLS_DIR as is"
    elif [ -n "$(git -C "$SKILLS_DIR" status --porcelain 2>/dev/null)" ]; then
      log "skills: $SKILLS_DIR has local changes, not touching it"
    elif [ "$(git -C "$SKILLS_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null)" != "$SKILLS_REF" ]; then
      log "skills: $SKILLS_DIR is not on $SKILLS_REF, not touching it"
    else
      if "${g[@]}" -C "$SKILLS_DIR" fetch --quiet origin "$SKILLS_REF" 2>&1 | sed 's/^/[packetor-config] git: /' \
         && git -C "$SKILLS_DIR" merge --ff-only --quiet FETCH_HEAD 2>&1 | sed 's/^/[packetor-config] git: /'; then
        log "skills: $SKILLS_DIR at $(git -C "$SKILLS_DIR" rev-parse --short HEAD)"
      else
        log "skills: update failed, keeping $(git -C "$SKILLS_DIR" rev-parse --short HEAD 2>/dev/null)"
      fi
    fi
  fi
  [ -n "$askpass" ] && rm -f "$askpass"
  return 0
}

# ---------------------------------------------------------------- 2. config
# set_json <path> <json>: only writes when the value differs (a write triggers a config reload).
set_json() {
  local path="$1" want="$2" out cur raw wantraw
  # Read once: each `openclaw config get` takes several seconds while the container is starting.
  out="$(openclaw config get "$path" 2>/dev/null || true)"
  cur="$(printf '%s' "$out" | jq -S . 2>/dev/null || true)"
  # `config get` prints plain strings unquoted (room_event), so compare those raw as well.
  raw="$(printf '%s' "$out" | tr -d '\n')"
  wantraw="$(printf '%s' "$want" | jq -r 'if type=="string" then . else empty end' 2>/dev/null || true)"
  if { [ -n "$cur" ] && [ "$cur" = "$(printf '%s' "$want" | jq -S .)" ]; } || { [ -n "$wantraw" ] && [ "$raw" = "$wantraw" ]; }; then
    log "config: $path already set"
    return 0
  fi
  if openclaw config set --json "$path" "$want" >/dev/null 2>&1; then
    log "config: set $path"
  else
    log "config: FAILED to set $path"
  fi
}

apply_config() {
  command -v openclaw >/dev/null 2>&1 || { log "config: openclaw not on PATH, skipped"; return; }
  command -v jq >/dev/null 2>&1 || { log "config: jq missing, skipped"; return; }
  if [ ! -f "$STATE_DIR/openclaw.json" ]; then
    log "config: not onboarded yet ($STATE_DIR/openclaw.json missing), skipped; re-run after /setup"
    return
  fi
  set_json skills.load.extraDirs "$(jq -cn --arg d "$SKILLS_DIR" '[$d]')"
  set_json skills.load.watch true
  # Un-mentioned posts (only #leads-capture accepts them) must stay normal requests, not ambient "room_event"
  # messages. The channel has no autoThread (off since 16 Dec: it left an empty thread under every message);
  # the bot opens a thread itself, only for a post about one company whose lead has none yet.
  set_json messages.groupChat.unmentionedInbound '"user_request"'
  # Only a real @ mention (or a Reply to the bot) counts where a mention is required. A text pattern "packetor" woke
  # the bot on 22 Dec 2026 for a post to a colleague about "packetor-skills". Keep the empty list: without it
  # OpenClaw can derive patterns from the agent's name.
  set_json agents.entries.discord-ops.groupChat.mentionPatterns '[]'
  # #leads-capture posts share one channel session, so the bot must not also be handed the last 20 channel messages
  # (default historyLimit): on 15 Dec it did a pending Atticube request while answering a MySkills post. 0 keeps the
  # message being answered and its reply parent; explicit `message read` calls are unchanged.
  set_json channels.discord.historyLimit 0
  # A silent turn (NO_REPLY for chatter, or after handing research to a background agent) is not a failure.
  set_json agents.defaults.silentReply.group '"allow"'
  # Typing indicator from the first second for the Discord agent (does not change who it answers).
  set_json agents.entries.discord-ops.typingMode '"instant"'
  # lead threads and other channels run in their own sessions, so several can run at once
  set_json agents.defaults.maxConcurrent 10
  # Voice notes: transcribe with OpenAI gpt-4o-transcribe (already authorised through the OAuth login) and give it a spelling
  # hint, because company names are unusual brand spellings. The company itself still comes from what a person types.
  set_json tools.media.audio '{"enabled":true,"prompt":"A short voice note from a trade show about a company that was met, the person and their role. Company names are often unusual startup brand spellings, for example Navodyx, Appsmith, Retool, PayGlocal, Arsvitae, Mirrorfolio, Modner, TuckNow, Zoho, Bigin."}'
  # gpt-4o-transcribe (the old default) often stops after the first sentence on Malayalam voice notes (checked 15 Nov 2026: the same
  # 30 s audio gave 50 or 400 characters from run to run). gpt-4o-mini-transcribe was better but still truncated once in 4 runs and its
  # text changed a lot between runs. gpt-transcribe (OpenAI's file transcription model since July 2026) gave complete, repeatable text
  # on every one of 24 test runs, so use it for audio.
  set_json tools.media.models '[{"provider":"openai","model":"gpt-transcribe","capabilities":["audio"]}]'
  # Inbound attachments (photos, voice notes, call recordings from Discord and Telegram) were never deleted: 790 files / 765 MB filled the
  # 4.6 GB /data volume to 100% on 18-19 Nov 2026 (note files and session writes failed). Expire them after 7 days (168 is the allowed maximum).
  set_json attachments.ttlHours 168
  if [ -f "$HERE/discord.json" ]; then
    local gid chans
    gid="$(jq -r .guildId "$HERE/discord.json")"
    chans="$(jq -c .channels "$HERE/discord.json")"
    set_json "channels.discord.guilds.$gid.channels" "$chans"
  fi
}

# ---------------------------------------------------------------- 2c. Telegram leads-capture topic
# The Huddle lead flow also runs in ONE forum topic of the Packets Agency Telegram group (telegram.json). Only that topic is configured:
# its own routing block (<skills>/leads-capture/agents-block-telegram.md, the wording ships with a skills update) goes in as the topic's
# systemPrompt. The group entry repeats requireMention=false because an exact group entry does not inherit the "*" entry. The General
# topic and every other topic are not named here, so they keep routing to the main agent as before.
apply_telegram_topic() {
  local cfg="$HERE/telegram.json" blk="$SKILLS_DIR/leads-capture/agents-block-telegram.md"
  [ -f "$cfg" ] || return 0
  command -v openclaw >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || { log "telegram: openclaw or jq missing, skipped"; return; }
  [ -f "$STATE_DIR/openclaw.json" ] || { log "telegram: not onboarded yet, skipped"; return; }
  [ -f "$blk" ] || { log "telegram: $blk missing, skipped"; return; }
  local chat agent topic text topics_json="{}"
  chat="$(jq -r .chatId "$cfg")"; agent="$(jq -r .agentId "$cfg")"
  [ -n "$chat" ] && [ -n "$agent" ] && [ "$(jq '.topics | length' "$cfg" 2>/dev/null || echo 0)" -gt 0 ] || { log "telegram: telegram.json incomplete, skipped"; return; }
  text="$(sed "s#__SKILLS_DIR__#$SKILLS_DIR#g" "$blk")"
  for topic in $(jq -r '.topics[]' "$cfg"); do
    topics_json="$(jq -cn --argjson cur "$topics_json" --arg t "$topic" --arg a "$agent" --arg p "${text//__TOPIC_ID__/$topic}" \
      '$cur + {($t): {agentId: $a, requireMention: false, systemPrompt: $p}}')"
  done
  set_json "channels.telegram.groups.$chat" "$(jq -cn --argjson t "$topics_json" '{requireMention: false, topics: $t}')"
  # No "Working / Bash" status messages and no big link-preview cards under every card (applies to the whole Telegram channel).
  set_json channels.telegram.streaming '{"mode":"partial","preview":{"toolProgress":false}}'
  set_json channels.telegram.linkPreview false
}

# ---------------------------------------------------------------- 2b. mcporter servers
# Adds servers from mcporter-servers.json to the Discord agent's mcporter config when missing.
# Never overwrites or removes an existing server (zoho-bigin etc. are managed by hand).
apply_mcporter() {
  local cfg="$DISCORD_WS/config/mcporter.json" add="$HERE/mcporter-servers.json" tmp
  # Make the config reachable from any folder: mcporter only looks in ./config/mcporter.json and then
  # ~/.mcporter/mcporter.json, so an agent running it from the skills folder saw "No MCP servers configured"
  # and a research run failed with "Bigin MCP is unavailable on this worker" (12 Nov 2026, Lawqube).
  if [ -f "$cfg" ] && [ -n "${HOME:-}" ]; then
    mkdir -p "$HOME/.mcporter" 2>/dev/null && ln -sfn "$cfg" "$HOME/.mcporter/mcporter.json" \
      && log "mcporter: global config linked at \$HOME/.mcporter/mcporter.json"
  fi
  [ -f "$cfg" ] && [ -f "$add" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  tmp="$(mktemp)"
  if jq --slurpfile add "$add" '.mcpServers = (($add[0]) + (.mcpServers // {}))' "$cfg" > "$tmp" 2>/dev/null; then
    if [ "$(jq -S . "$tmp")" = "$(jq -S . "$cfg")" ]; then
      log "mcporter: servers already present"
    else
      cp -a "$cfg" "$cfg.pre-packetor-config" 2>/dev/null
      cat "$tmp" > "$cfg" && log "mcporter: added missing servers from mcporter-servers.json"
    fi
  else
    log "mcporter: FAILED to merge servers"
  fi
  rm -f "$tmp"
}

# ---------------------------------------------------------------- 3. agents
apply_agents_blocks() {
  local f="$DISCORD_WS/AGENTS.md"
  [ -f "$f" ] || { log "agents: $f missing, skipped"; return; }
  command -v python3 >/dev/null 2>&1 || { log "agents: python3 missing, skipped"; return; }
  local blk name
  for blk in "$HERE"/agents-blocks/*.md; do
    [ -f "$blk" ] || continue
    name="$(basename "$blk" .md)"
    # The skills repo owns the wording: <skills>/<name>/agents-block.md wins over the bundled copy,
    # so routing changes ship with a skills update. The bundled file is the fallback.
    if [ -f "$SKILLS_DIR/$name/agents-block.md" ]; then
      log "agents: $name block source = $SKILLS_DIR/$name/agents-block.md"
      blk="$SKILLS_DIR/$name/agents-block.md"
    fi
    python3 -I - "$f" "$blk" "$name" "$SKILLS_DIR" <<'PY'
import os, shutil, sys
agents, block_file, name, skills_dir = sys.argv[1:5]
begin = f"<!-- packetor-config:{name}:begin (managed by packetor-config/sync.sh, edit the repo not this block) -->"
end = f"<!-- packetor-config:{name}:end -->"
body = open(block_file).read().replace("__SKILLS_DIR__", skills_dir).strip("\n")
managed = f"{begin}\n{body}\n{end}\n"
text = open(agents).read()
marker = f"<!-- packetor-config:{name}:begin"
if marker in text:
    i = text.index(marker)
    j = text.index(end, i) + len(end)
    j = j + 1 if text[j:j+1] == "\n" else j
    new = text[:i] + managed + text[j:]
    action = "updated"
else:
    new = text.rstrip("\n") + "\n\n" + managed
    action = "added"
if new == text:
    print(f"[packetor-config] agents: {name} block already current")
else:
    bak = agents + ".pre-packetor-config"
    if not os.path.exists(bak):
        shutil.copy2(agents, bak)
    open(agents, "w").write(new)
    print(f"[packetor-config] agents: {name} block {action}")
PY
  done
}

log "start (skills=$SKILLS_DIR@$SKILLS_REF)"
sync_skills
# Quick file steps first: the wrapper stops this script at its time limit, and the settings below are the slow part
# (on 23 Dec 2026 a redeploy was cut off before the mcporter link, which is lost with every new container).
apply_mcporter
apply_agents_blocks
apply_config
apply_telegram_topic
log "done"
exit 0
