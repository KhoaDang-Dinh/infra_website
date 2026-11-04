#!/usr/bin/env bash
# Tests for bootstrap/ai-settings.sh: which AI_* flags the API gets for each
# combination of environment, repository variables and Terraform's Nova
# switch. No cluster or AWS needed. Run: run.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../bootstrap/ai-settings.sh
. "$HERE/../../bootstrap/ai-settings.sh"

failures=0
LIVE=(AI_BEDROCK_MODEL_ID=apac.amazon.nova-lite-v1:0 AI_GUARDRAIL_ID=gr1 AI_GUARDRAIL_VERSION=1)

# check <name> <expected exit> <expected flags, space-separated KEY=VALUE> -- <env assignments...>
check() {
  local name="$1" want_exit="$2" want="$3"; shift 4
  local out code got
  out="$(
    unset AI_ASSISTANT AI_DIAGRAM_CONTEXT AI_BEDROCK_MODEL_ID AI_GUARDRAIL_ID AI_GUARDRAIL_VERSION
    ACCOUNTS=on
    for assignment in "$@"; do export "${assignment?}"; done
    resolve_ai_settings || exit $?
    printf 'FLAGS %s\n' "${AI_SETTINGS[*]//--from-literal=/}"
  )"
  code=$?
  got="$(sed -n 's/^FLAGS //p' <<<"$out")"
  local problems=()
  [ "$code" = "$want_exit" ] || problems+=("exit $code, expected $want_exit")
  for flag in $want; do
    [[ " $got " == *" $flag "* ]] || problems+=("missing $flag")
  done
  if [ ${#problems[@]} -eq 0 ]; then
    echo "ok   $name"
  else
    failures=$((failures + 1))
    echo "FAIL $name: ${problems[*]}"; sed 's/^/     | /' <<<"$out"
  fi
}

check "dev defaults, Nova off: mock preview, no page context" 0 \
  "AI_CHAT_ENABLED=true AI_GUEST_ENABLED=false AI_DIAGRAM_CONTEXT_ENABLED=false AI_MCP_ENABLED=false AI_RAG_ENABLED=false AI_AGENT_WRITE_ENABLED=false" \
  -- ENV_NAME=dev
check "dev defaults, Nova on: live chat with page suggestions" 0 \
  "AI_CHAT_ENABLED=true AI_DIAGRAM_CONTEXT_ENABLED=true AI_BEDROCK_MODEL_ID=apac.amazon.nova-lite-v1:0 AI_GUARDRAIL_ID=gr1 AI_GUARDRAIL_VERSION=1" \
  -- ENV_NAME=dev "${LIVE[@]}"
check "dev, page suggestions switched off" 0 "AI_CHAT_ENABLED=true AI_DIAGRAM_CONTEXT_ENABLED=false" \
  -- ENV_NAME=dev AI_DIAGRAM_CONTEXT=off "${LIVE[@]}"
check "prod defaults: assistant off, nothing enabled" 0 \
  "AI_CHAT_ENABLED=false AI_DIAGRAM_CONTEXT_ENABLED=false" \
  -- ENV_NAME=prod "${LIVE[@]}"
check "prod, assistant on: live chat, page suggestions stay off by default" 0 \
  "AI_CHAT_ENABLED=true AI_DIAGRAM_CONTEXT_ENABLED=false" \
  -- ENV_NAME=prod AI_ASSISTANT=on "${LIVE[@]}"
check "prod, both on explicitly: page suggestions on" 0 \
  "AI_CHAT_ENABLED=true AI_DIAGRAM_CONTEXT_ENABLED=true" \
  -- ENV_NAME=prod AI_ASSISTANT=on AI_DIAGRAM_CONTEXT=ON "${LIVE[@]}"
check "assistant off: page context off even if asked" 0 "AI_CHAT_ENABLED=false AI_DIAGRAM_CONTEXT_ENABLED=false" \
  -- ENV_NAME=dev AI_ASSISTANT=off AI_DIAGRAM_CONTEXT=on "${LIVE[@]}"
check "dev guests" 0 "AI_CHAT_ENABLED=true AI_GUEST_ENABLED=true" -- ENV_NAME=dev AI_ASSISTANT=guests
check "prod guests is refused" 1 "" -- ENV_NAME=prod AI_ASSISTANT=guests
check "an unknown AI_DIAGRAM_CONTEXT is refused" 1 "" -- ENV_NAME=dev AI_DIAGRAM_CONTEXT=maybe
check "an unknown AI_ASSISTANT is refused" 1 "" -- ENV_NAME=dev AI_ASSISTANT=sometimes

[ "$failures" -eq 0 ] || { echo "$failures case(s) failed."; exit 1; }
