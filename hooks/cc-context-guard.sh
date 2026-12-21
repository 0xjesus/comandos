#!/usr/bin/env bash
# Fast (<15ms) Claude Code context & efficiency guard hook for ComandOS.
# - PreToolUse (Bash): warns when standalone `sleep >= 3` is used for polling.
# - PostToolUse: warns at >=120k tokens (soft), >=200k tokens (strong), and
#   when the session accumulates >3 screenshots/images.
# Never blocks execution (always exits 0); zero network calls, zero LLM tokens.
set -u

command -v jq >/dev/null 2>&1 || exit 0

payload=$(cat)
[ -n "$payload" ] || exit 0

warn_tokens="${CC_CONTEXT_WARN_TOKENS:-120000}"
popup_tokens="${CC_CONTEXT_POPUP_TOKENS:-200000}"
max_screenshots="${CC_CONTEXT_MAX_SCREENSHOTS:-3}"

# Single fast jq pass to extract hook fields.
IFS=$'\t' read -r ev tool cmd transcript < <(
  printf '%s' "$payload" | jq -r '[
    (.hook_event_name // ""),
    (.tool_name // ""),
    ((.tool_input.command // "") | if type == "string" then gsub("[\t\r\n]"; " ") else "" end),
    (.transcript_path // "")
  ] | @tsv' 2>/dev/null
) || exit 0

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

if [ "$ev" = "PreToolUse" ] && [ "$tool" = "Bash" ] && [ -n "$cmd" ]; then
  # Detect standalone sleep >= 3 seconds (integer or float) used for polling.
  if printf '%s' "$cmd" | grep -Eq '(^|[;&|[:space:]])sleep[[:space:]]+([3-9]([.][0-9]+)?|[1-9][0-9]+([.][0-9]+)?)([[:space:]]|[;&|]|$)'; then
    emit_context "PreToolUse" \
      "[ComandOS context-guard] Evita usar 'sleep' >= 3s para hacer polling en Bash: desperdicia turno y tiempo. Usa notificaciones reactivas, timeouts de proceso o espera orientada a eventos."
  fi
  exit 0
fi

if [ "$ev" = "PostToolUse" ] && [ -n "$transcript" ] && [ -r "$transcript" ]; then
  tokens=0
  # Read last 64 KiB of JSONL to find latest turn's context tokens in <5ms.
  tokens=$(tail -c 65536 "$transcript" 2>/dev/null | jq -Rrs '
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

  # Count image/screenshot blocks across the session transcript (fast grep -o).
  screenshots=$(grep -Eo '"type"[[:space:]]*:[[:space:]]*"image"' "$transcript" 2>/dev/null | wc -l | tr -d '[:space:]')
  case "$screenshots" in ''|*[!0-9]*) screenshots=0 ;; esac

  warnings=""
  if [ "$tokens" -ge "$popup_tokens" ]; then
    tok_k=$(( tokens / 1000 ))
    pop_k=$(( popup_tokens / 1000 ))
    warnings="[ComandOS context-guard] ALERTA FUERTE: sesión cara (${tok_k}k >= ${pop_k}k tokens). Guarda handoff ahora y reinicia limpia en 0k para proteger la cuota."
  elif [ "$tokens" -ge "$warn_tokens" ]; then
    tok_k=$(( tokens / 1000 ))
    warn_k=$(( warn_tokens / 1000 ))
    warnings="[ComandOS context-guard] Aviso de contexto (${tok_k}k >= ${warn_k}k tokens): planifica cerrar este bloque y hacer handoff antes de 200k."
  fi

  if [ "$screenshots" -gt "$max_screenshots" ]; then
    shot_warn="[ComandOS context-guard] Esta sesión ya acumula ${screenshots} capturas/imágenes (>${max_screenshots}). Prefiere DOM/texto o delega navegación web a un modelo barato con compresión JPEG."
    if [ -n "$warnings" ]; then
      warnings="${warnings} ${shot_warn}"
    else
      warnings="$shot_warn"
    fi
  fi

  if [ -n "$warnings" ]; then
    emit_context "PostToolUse" "$warnings"
  fi
fi

exit 0
