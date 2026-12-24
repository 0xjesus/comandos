#!/usr/bin/env bash
# Fast (<15ms) Claude Code context & efficiency guard hook for ComandOS.
# - PreToolUse (Bash): warns when standalone `sleep >= 3` is used for polling.
# - PostToolUse: warns at >=220k tokens (soft), >=350k tokens (strong), and
#   when the recent transcript window accumulates >3 screenshots/images.
#   Uses per-transcript debounce so it never spams every single tool call, and
#   caps scans to the last 512 KiB for predictable <15ms latency on huge JSONLs.
# - PreCompact: writes a handoff metadata checkpoint and reminds the agent to use
#   `call_tool(server="comandos", tool="query_previous_session", ...)` instead of
#   re-reading the full JSONL transcript.
# Never blocks execution (always exits 0); zero network calls, zero LLM tokens.
# Design references: see docs/REFERENCES.md (Context Rot, Lost in the Middle,
# Anthropic Prompt Caching & Effective Context Engineering).
set -u

command -v jq >/dev/null 2>&1 || exit 0

payload=$(cat)
[ -n "$payload" ] || exit 0

warn_tokens="${CC_CONTEXT_WARN_TOKENS:-220000}"
popup_tokens="${CC_CONTEXT_POPUP_TOKENS:-350000}"
max_screenshots="${CC_CONTEXT_MAX_SCREENSHOTS:-3}"
debounce_calls="${CC_CONTEXT_DEBOUNCE_CALLS:-10}"
tail_bytes="${CC_CONTEXT_TAIL_BYTES:-524288}"

# Single fast jq pass to extract 4 hook fields safely (newlines never collapse empty fields).
mapfile -t _fields < <(
  printf '%s' "$payload" | jq -r '
    (.hook_event_name // "" | tostring | gsub("[\r\n]"; " ")),
    (.tool_name // "" | tostring | gsub("[\r\n]"; " ")),
    ((.tool_input.command // "") | if type == "string" then gsub("[\t\r\n]"; " ") else "" end),
    (.transcript_path // "" | tostring | gsub("[\r\n]"; " "))
  ' 2>/dev/null
) || exit 0
ev="${_fields[0]:-}"
tool="${_fields[1]:-}"
cmd="${_fields[2]:-}"
transcript="${_fields[3]:-}"

emit_context() {
  local event_name="$1"
  local msg="$2"
  jq -nc --arg ev "$event_name" --arg msg "$msg" \
    '{hookSpecificOutput:{hookEventName:$ev,additionalContext:$msg}}'
}

if [ "$ev" = "UserPromptSubmit" ]; then
  if [ -n "${TMUX_PANE:-}" ] && command -v tmux >/dev/null 2>&1 && command -v curl >/dev/null 2>&1; then
    sess=$(tmux display-message -p -t "$TMUX_PANE" '#{session_name}' 2>/dev/null || true)
    if [ -n "$sess" ]; then
      dash_url="${COMANDOS_DASH_URL:-http://127.0.0.1:4777}"
      (curl -sS -m 1 -X POST "${dash_url%/}/api/session/context-prompt" \
        -H 'Content-Type: application/json' \
        -d "$(jq -nc --arg s "$sess" --arg p "$TMUX_PANE" '{session:$s,pane:$p}')" >/dev/null 2>&1 &)
    fi
  fi
  exit 0
fi

record_skill_session() {
  local event_name="$1"
  local tp="$2"
  [ -n "$tp" ] && [ -r "$tp" ] || return 0
  local sdir="${HOME}/.local/state/comandos/skill-candidates"
  mkdir -p "$sdir" 2>/dev/null && chmod 700 "$sdir" 2>/dev/null || true
  local cwd_val="${PWD:-}"
  (umask 077 && jq -nc --arg ts "$(date -Iseconds)" --arg ev "$event_name" --arg cwd "$cwd_val" --arg tp "$tp" \
    '{ts:$ts,event:$ev,cwd:$cwd,transcript:$tp}' >> "${sdir}/sessions.jsonl" 2>/dev/null) || true
}

if [ "$ev" = "SessionEnd" ] && [ -n "$transcript" ] && [ -r "$transcript" ]; then
  record_skill_session "SessionEnd" "$transcript"
  exit 0
fi

if [ "$ev" = "PreCompact" ] && [ -n "$transcript" ] && [ -r "$transcript" ]; then
  record_skill_session "PreCompact" "$transcript"
  hdir="${CC_HANDOFF_DIR:-${HOME}/.claude/hooks/session-handoffs}"
  mkdir -p "$hdir" 2>/dev/null && chmod 700 "$hdir" 2>/dev/null || true
  hid="precompact-$(date +%s)-$$"
  meta_file="${hdir}/${hid}.meta.json"
  (umask 077 && jq -nc --arg id "$hid" --arg tp "$transcript" \
    '{version:1,handoffId:$id,harness:"claude",transcriptPath:$tp,source:"PreCompact"}' > "$meta_file" 2>/dev/null) || true
  emit_context "PreCompact" \
    "[ComandOS context-guard] PreCompact checkpoint saved (${hid}). After compaction, do NOT read the raw JSONL transcript; if you need an exact earlier detail, call call_tool(server=\"comandos\", tool=\"query_previous_session\", arguments={handoff_id:\"${hid}\", question:\"...\"})"
  exit 0
fi

if [ "$ev" = "PreToolUse" ] && [ "$tool" = "Bash" ] && [ -n "$cmd" ]; then
  # Detect standalone sleep >= 3 seconds (integer or float) used for polling.
  if printf '%s' "$cmd" | grep -Eq '(^|[;&|[:space:]])sleep[[:space:]]+([3-9]([.][0-9]+)?|[1-9][0-9]+([.][0-9]+)?)([[:space:]]|[;&|]|$)'; then
    emit_context "PreToolUse" \
      "[ComandOS context-guard] Evita usar 'sleep' >= 3s para hacer polling en Bash: desperdicia turno y tiempo. Usa notificaciones reactivas, timeouts de proceso o espera orientada a eventos."
  fi
  exit 0
fi

if [ "$ev" = "PostToolUse" ] && [ -n "$transcript" ] && [ -r "$transcript" ]; then
  # Per-transcript debounce state (0700 private dir under TMPDIR).
  state_dir="${CC_CONTEXT_STATE_DIR:-${TMPDIR:-/tmp}/comandos-cg-state-$(id -u)}"
  mkdir -p "$state_dir" 2>/dev/null && chmod 700 "$state_dir" 2>/dev/null || true
  key=$(printf '%s' "$transcript" | cksum | awk '{print $1 "-" $2}')
  state_file="${state_dir}/${key}.state"

  last_tier=0
  calls_since=0
  last_shot_warned=0
  if [ -r "$state_file" ]; then
    read -r last_tier calls_since last_shot_warned < "$state_file" 2>/dev/null || true
    case "$last_tier" in ''|*[!0-9]*) last_tier=0 ;; esac
    case "$calls_since" in ''|*[!0-9]*) calls_since=0 ;; esac
    case "$last_shot_warned" in ''|*[!0-9]*) last_shot_warned=0 ;; esac
  fi

  # Single bounded 512 KiB tail read: extracts latest context tokens + recent image count in one pass.
  tail_buf=$(tail -c "$tail_bytes" "$transcript" 2>/dev/null || true)

  tokens=$(printf '%s' "$tail_buf" | jq -Rrs '
    split("\n") | reverse | map(fromjson? | select(type == "object"))
    | map(
        (.message.usage // .usage // null) as $u
        | select($u != null and ($u | type) == "object")
        | (($u.input_tokens // $u.prompt_tokens // 0)
           + ($u.cache_creation_input_tokens // 0)
           + ($u.cache_read_input_tokens // 0))
      )
    | map(select(. > 0))
    | first // 0
  ' 2>/dev/null || echo 0)
  case "$tokens" in ''|*[!0-9]*) tokens=0 ;; esac

  screenshots=$(printf '%s' "$tail_buf" | grep -Eo '"type"[[:space:]]*:[[:space:]]*"image"' 2>/dev/null | wc -l | tr -d '[:space:]')
  case "$screenshots" in ''|*[!0-9]*) screenshots=0 ;; esac

  tier=0
  if [ "$tokens" -ge "$popup_tokens" ]; then
    tier=2
  elif [ "$tokens" -ge "$warn_tokens" ]; then
    tier=1
  fi

  calls_since=$(( calls_since + 1 ))
  should_warn_tok=0
  if [ "$tier" -gt 0 ]; then
    if [ "$tier" -gt "$last_tier" ] || [ "$debounce_calls" -le 0 ] || [ "$calls_since" -ge "$debounce_calls" ]; then
      should_warn_tok=1
    fi
  fi

  should_warn_shot=0
  if [ "$screenshots" -gt "$max_screenshots" ]; then
    if [ "$screenshots" -gt "$last_shot_warned" ] || [ "$debounce_calls" -le 0 ] || [ "$calls_since" -ge "$debounce_calls" ]; then
      should_warn_shot=1
    fi
  fi

  warnings=""
  if [ "$should_warn_tok" -eq 1 ]; then
    tok_k=$(( tokens / 1000 ))
    if [ "$tier" -eq 2 ]; then
      pop_k=$(( popup_tokens / 1000 ))
      warnings="[ComandOS context-guard] ALERTA FUERTE: sesión cara (${tok_k}k >= ${pop_k}k tokens). Guarda handoff ahora y reinicia limpia en 0k para proteger la cuota."
    else
      warn_k=$(( warn_tokens / 1000 ))
      warnings="[ComandOS context-guard] Aviso de contexto (${tok_k}k >= ${warn_k}k tokens): planifica cerrar este bloque y hacer handoff antes de 350k."
    fi
  fi

  if [ "$should_warn_shot" -eq 1 ]; then
    shot_warn="[ComandOS context-guard] Esta sesión ya acumula ${screenshots} capturas/imágenes (>${max_screenshots}). Prefiere DOM/texto o delega navegación web a un modelo barato con compresión JPEG."
    if [ -n "$warnings" ]; then
      warnings="${warnings} ${shot_warn}"
    else
      warnings="$shot_warn"
    fi
  fi

  if [ -n "$warnings" ]; then
    new_tier="$tier"
    new_calls=0
    new_shot="$last_shot_warned"
    [ "$should_warn_shot" -eq 1 ] && new_shot="$screenshots"
    printf '%s %s %s\n' "$new_tier" "$new_calls" "$new_shot" > "$state_file" 2>/dev/null || true
    emit_context "PostToolUse" "$warnings"
  else
    # Keep highest reached tier while below debounce window; reset if context shrank (e.g. compaction).
    new_tier="$last_tier"
    [ "$tier" -lt "$last_tier" ] && new_tier="$tier"
    printf '%s %s %s\n' "$new_tier" "$calls_since" "$last_shot_warned" > "$state_file" 2>/dev/null || true
  fi
fi

exit 0
