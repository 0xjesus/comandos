#!/usr/bin/env bash
# Zero-token unit & latency test suite for hooks/cc-context-guard.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="$ROOT/hooks/cc-context-guard.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

[ -x "$HOOK" ] || { echo "FAIL: $HOOK is not executable"; exit 1; }

# 1. PreToolUse Bash with sleep 5 -> warns
out=$(jq -nc '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:"sleep 5 && ls"}}' | bash "$HOOK")
echo "$out" | jq -e '.hookSpecificOutput.hookEventName == "PreToolUse" and (.hookSpecificOutput.additionalContext | contains("sleep"))' >/dev/null \
  || { echo "FAIL: expected sleep>=3 warning, got: $out"; exit 1; }

# 2. PreToolUse Bash with sleep 1 -> silent
out=$(jq -nc '{hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:"sleep 1 && echo ok"}}' | bash "$HOOK")
[ -z "$out" ] || { echo "FAIL: sleep 1 should be silent, got: $out"; exit 1; }

# 3. PreToolUse non-Bash -> silent
out=$(jq -nc '{hook_event_name:"PreToolUse",tool_name:"Read",tool_input:{file_path:"/tmp/x"}}' | bash "$HOOK")
[ -z "$out" ] || { echo "FAIL: Read tool should be silent, got: $out"; exit 1; }

# 4. PostToolUse below 120k -> silent
T_LOW="$TMP/low.jsonl"
printf '{"type":"assistant","message":{"usage":{"input_tokens":5000,"cache_read_input_tokens":75000}}}\n' > "$T_LOW"
out=$(jq -nc --arg t "$T_LOW" '{hook_event_name:"PostToolUse",tool_name:"Read",transcript_path:$t}' | bash "$HOOK")
[ -z "$out" ] || { echo "FAIL: 80k tokens should be silent, got: $out"; exit 1; }

# 5. PostToolUse at 135k -> soft warning (120k)
T_WARN="$TMP/warn.jsonl"
printf '{"type":"assistant","message":{"usage":{"input_tokens":15000,"cache_creation_input_tokens":20000,"cache_read_input_tokens":100000}}}\n' > "$T_WARN"
out=$(jq -nc --arg t "$T_WARN" '{hook_event_name:"PostToolUse",tool_name:"Bash",transcript_path:$t}' | bash "$HOOK")
echo "$out" | jq -e '.hookSpecificOutput.hookEventName == "PostToolUse" and (.hookSpecificOutput.additionalContext | contains("135k")) and (.hookSpecificOutput.additionalContext | contains("120k"))' >/dev/null \
  || { echo "FAIL: expected 120k soft warning, got: $out"; exit 1; }

# 6. PostToolUse at 215k -> strong warning (200k)
T_HIGH="$TMP/high.jsonl"
printf '{"type":"assistant","message":{"usage":{"input_tokens":15000,"cache_read_input_tokens":200000}}}\n' > "$T_HIGH"
out=$(jq -nc --arg t "$T_HIGH" '{hook_event_name:"PostToolUse",tool_name:"Bash",transcript_path:$t}' | bash "$HOOK")
echo "$out" | jq -e '.hookSpecificOutput.hookEventName == "PostToolUse" and (.hookSpecificOutput.additionalContext | contains("ALERTA FUERTE")) and (.hookSpecificOutput.additionalContext | contains("215k"))' >/dev/null \
  || { echo "FAIL: expected 200k strong warning, got: $out"; exit 1; }

# 7. PostToolUse with >3 screenshots -> screenshot warning
T_SHOTS="$TMP/shots.jsonl"
{
  printf '{"type":"user","content":[{"type":"image","source":{"type":"base64","data":"a"}}]}\n'
  printf '{"type":"user","content":[{"type":"image","source":{"type":"base64","data":"b"}}]}\n'
  printf '{"type":"user","content":[{"type":"image","source":{"type":"base64","data":"c"}}]}\n'
  printf '{"type":"user","content":[{"type":"image","source":{"type":"base64","data":"d"}}]}\n'
  printf '{"type":"assistant","message":{"usage":{"input_tokens":10000,"cache_read_input_tokens":30000}}}\n'
} > "$T_SHOTS"
out=$(jq -nc --arg t "$T_SHOTS" '{hook_event_name:"PostToolUse",tool_name:"Read",transcript_path:$t}' | bash "$HOOK")
echo "$out" | jq -e '.hookSpecificOutput.hookEventName == "PostToolUse" and (.hookSpecificOutput.additionalContext | contains("4 capturas"))' >/dev/null \
  || { echo "FAIL: expected >3 screenshots warning, got: $out"; exit 1; }

# 8. Latency check (10 invocations average)
start_ns=$(date +%s%N)
for _ in 1 2 3 4 5; do
  jq -nc --arg t "$T_HIGH" '{hook_event_name:"PostToolUse",tool_name:"Bash",transcript_path:$t}' | bash "$HOOK" >/dev/null
done
end_ns=$(date +%s%N)
avg_ms=$(( (end_ns - start_ns) / 5000000 ))
echo "test-context-guard: OK (avg ${avg_ms}ms per PostToolUse invocation)"
