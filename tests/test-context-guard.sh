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

# 4. PostToolUse below 220k (e.g. 180k) -> silent
T_LOW="$TMP/low.jsonl"
printf '{"type":"assistant","message":{"usage":{"input_tokens":5000,"cache_read_input_tokens":175000}}}\n' > "$T_LOW"
out=$(jq -nc --arg t "$T_LOW" '{hook_event_name:"PostToolUse",tool_name:"Read",transcript_path:$t}' | bash "$HOOK")
[ -z "$out" ] || { echo "FAIL: 180k tokens should be silent, got: $out"; exit 1; }

# 5. PostToolUse at 245k -> soft warning (220k)
T_WARN="$TMP/warn.jsonl"
printf '{"type":"assistant","message":{"usage":{"input_tokens":15000,"cache_creation_input_tokens":30000,"cache_read_input_tokens":200000}}}\n' > "$T_WARN"
out=$(jq -nc --arg t "$T_WARN" '{hook_event_name:"PostToolUse",tool_name:"Bash",transcript_path:$t}' | bash "$HOOK")
echo "$out" | jq -e '.hookSpecificOutput.hookEventName == "PostToolUse" and (.hookSpecificOutput.additionalContext | contains("245k")) and (.hookSpecificOutput.additionalContext | contains("220k"))' >/dev/null \
  || { echo "FAIL: expected 220k soft warning, got: $out"; exit 1; }

# 6. PostToolUse at 365k -> strong warning (350k)
T_HIGH="$TMP/high.jsonl"
printf '{"type":"assistant","message":{"usage":{"input_tokens":15000,"cache_read_input_tokens":350000}}}\n' > "$T_HIGH"
out=$(jq -nc --arg t "$T_HIGH" '{hook_event_name:"PostToolUse",tool_name:"Bash",transcript_path:$t}' | bash "$HOOK")
echo "$out" | jq -e '.hookSpecificOutput.hookEventName == "PostToolUse" and (.hookSpecificOutput.additionalContext | contains("ALERTA FUERTE")) and (.hookSpecificOutput.additionalContext | contains("365k"))' >/dev/null \
  || { echo "FAIL: expected 350k strong warning, got: $out"; exit 1; }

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

# 8. Debounce check: 2nd call at same 245k tier is silent; escalation to 365k warns immediately; reminder after N calls
export CC_CONTEXT_STATE_DIR="$TMP/cg-state"
T_DEB="$TMP/debounce.jsonl"
printf '{"type":"assistant","message":{"usage":{"input_tokens":15000,"cache_read_input_tokens":230000}}}\n' > "$T_DEB"
out1=$(CC_CONTEXT_DEBOUNCE_CALLS=3 jq -nc --arg t "$T_DEB" '{hook_event_name:"PostToolUse",tool_name:"Bash",transcript_path:$t}' | CC_CONTEXT_DEBOUNCE_CALLS=3 bash "$HOOK")
echo "$out1" | jq -e '.hookSpecificOutput.additionalContext | contains("245k")' >/dev/null \
  || { echo "FAIL: first crossing should warn, got: $out1"; exit 1; }
out2=$(jq -nc --arg t "$T_DEB" '{hook_event_name:"PostToolUse",tool_name:"Bash",transcript_path:$t}' | CC_CONTEXT_DEBOUNCE_CALLS=3 bash "$HOOK")
[ -z "$out2" ] || { echo "FAIL: 2nd consecutive call at same tier should be debounced (silent), got: $out2"; exit 1; }
out3=$(jq -nc --arg t "$T_DEB" '{hook_event_name:"PostToolUse",tool_name:"Bash",transcript_path:$t}' | CC_CONTEXT_DEBOUNCE_CALLS=3 bash "$HOOK")
[ -z "$out3" ] || { echo "FAIL: 3rd call (2nd since warn) should still be debounced, got: $out3"; exit 1; }
out4=$(jq -nc --arg t "$T_DEB" '{hook_event_name:"PostToolUse",tool_name:"Bash",transcript_path:$t}' | CC_CONTEXT_DEBOUNCE_CALLS=3 bash "$HOOK")
echo "$out4" | jq -e '.hookSpecificOutput.additionalContext | contains("245k")' >/dev/null \
  || { echo "FAIL: 3rd call since warn should remind, got: $out4"; exit 1; }
# Escalate to 365k -> must warn immediately despite debounce
printf '{"type":"assistant","message":{"usage":{"input_tokens":15000,"cache_read_input_tokens":350000}}}\n' >> "$T_DEB"
out5=$(jq -nc --arg t "$T_DEB" '{hook_event_name:"PostToolUse",tool_name:"Bash",transcript_path:$t}' | CC_CONTEXT_DEBOUNCE_CALLS=10 bash "$HOOK")
echo "$out5" | jq -e '.hookSpecificOutput.additionalContext | contains("ALERTA FUERTE")' >/dev/null \
  || { echo "FAIL: escalation to 365k should bypass debounce, got: $out5"; exit 1; }

# 9. Tail >64 KiB check: usage record followed by 100 KiB tool result is still detected (512 KiB tail)
T_BIGTAIL="$TMP/bigtail.jsonl"
printf '{"type":"assistant","message":{"usage":{"input_tokens":15000,"cache_read_input_tokens":235000}}}\n' > "$T_BIGTAIL"
python3 -c 'print("{\"type\":\"user\",\"content\":\"" + ("x" * 100000) + "\"}")' >> "$T_BIGTAIL"
out=$(jq -nc --arg t "$T_BIGTAIL" '{hook_event_name:"PostToolUse",tool_name:"Read",transcript_path:$t}' | bash "$HOOK")
echo "$out" | jq -e '.hookSpecificOutput.additionalContext | contains("250k")' >/dev/null \
  || { echo "FAIL: 512 KiB tail should see usage before 100 KiB result, got: $out"; exit 1; }

# 10. PreCompact hook writes meta.json and returns handoff_id reminder
T_PC_DIR="$TMP/handoffs"
out=$(jq -nc --arg t "$T_HIGH" '{hook_event_name:"PreCompact",transcript_path:$t}' | CC_HANDOFF_DIR="$T_PC_DIR" bash "$HOOK")
echo "$out" | jq -e '.hookSpecificOutput.hookEventName == "PreCompact" and (.hookSpecificOutput.additionalContext | contains("consultar_sesion_anterior"))' >/dev/null \
  || { echo "FAIL: PreCompact should emit consultar_sesion_anterior reminder, got: $out"; exit 1; }
ls "$T_PC_DIR"/precompact-*.meta.json >/dev/null 2>&1 \
  || { echo "FAIL: PreCompact did not write meta.json in $T_PC_DIR"; exit 1; }

# 11. Latency check on a 3 MiB transcript (5 invocations average)
T_LARGE="$TMP/large.jsonl"
python3 -c '
with open("'"$T_LARGE"'", "w") as f:
    line = "{\"type\":\"user\",\"content\":\"" + ("a" * 1000) + "\"}\n"
    for _ in range(3000):
        f.write(line)
    f.write("{\"type\":\"assistant\",\"message\":{\"usage\":{\"input_tokens\":15000,\"cache_read_input_tokens\":200000}}}\n")
'
start_ns=$(date +%s%N)
for _ in 1 2 3 4 5; do
  jq -nc --arg t "$T_LARGE" '{hook_event_name:"PostToolUse",tool_name:"Bash",transcript_path:$t}' | bash "$HOOK" >/dev/null
done
end_ns=$(date +%s%N)
avg_ms=$(( (end_ns - start_ns) / 5000000 ))
echo "test-context-guard: OK (avg ${avg_ms}ms per PostToolUse invocation on 3 MiB JSONL)"
