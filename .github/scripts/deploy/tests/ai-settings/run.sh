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
# A flag written !KEY must be absent.
check() {
  local name="$1" want_exit="$2" want="$3"; shift 4
  local out code got
  out="$(
    unset AUTOSAVE_DELAY_MS AI_ASSISTANT AI_DIAGRAM_CONTEXT AI_MCP_DOCS AI_AGENTS AI_BEDROCK_MODEL_ID AI_BEDROCK_STRONG_MODEL_ID AI_GUARDRAIL_ID AI_GUARDRAIL_VERSION AI_DOCS_VECTOR_BUCKET AI_DOCS_VECTOR_INDEX AI_EMBED_MODEL_ID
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
    if [[ "$flag" == '!'* ]]; then
      [[ " $got " != *" ${flag#!}="* ]] || problems+=("unexpected ${flag#!}")
    else
      [[ " $got " == *" $flag "* ]] || problems+=("missing $flag")
    fi
  done
  if [ ${#problems[@]} -eq 0 ]; then
    echo "ok   $name"
  else
    failures=$((failures + 1))
    echo "FAIL $name: ${problems[*]}"; sed 's/^/     | /' <<<"$out"
  fi
}

# AUTOSAVE_DELAY_MS (GitHub DEV_/PROD_AUTOSAVE_DELAY_MS): passed on when set
# and sane, absent when unset (the app's 1.5 s), and a bad value fails the deploy.
check "autosave delay: unset, so the app's 1.5 s default" 0 "!AUTOSAVE_DELAY_MS" -- ENV_NAME=dev
check "autosave delay: 1500 passed on" 0 "AUTOSAVE_DELAY_MS=1500" -- ENV_NAME=dev AUTOSAVE_DELAY_MS=1500
check "autosave delay: 3000 in prod" 0 "AUTOSAVE_DELAY_MS=3000" -- ENV_NAME=prod AUTOSAVE_DELAY_MS=3000
check "autosave delay: the range ends, and a leading zero read as decimal" 0 "AUTOSAVE_DELAY_MS=250" -- ENV_NAME=dev AUTOSAVE_DELAY_MS=0250
check "autosave delay: 30000 is the most" 0 "AUTOSAVE_DELAY_MS=30000" -- ENV_NAME=dev AUTOSAVE_DELAY_MS=30000
for bad in 1.5s 1.5 1500ms 249 30001 -1 abc 100000; do
  check "autosave delay: '$bad' fails the deploy" 1 "" -- ENV_NAME=dev AUTOSAVE_DELAY_MS="$bad"
done

check "dev defaults, Nova off: mock preview, no page context, agents on without in-chat approvals" 0 \
  "AI_CHAT_ENABLED=true AI_GUEST_ENABLED=false AI_DIAGRAM_CONTEXT_ENABLED=false AI_MCP_ENABLED=true AI_RAG_ENABLED=false AI_AGENT_WRITE_ENABLED=false" \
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

DOCS=(AI_DOCS_VECTOR_BUCKET=axoview-dev-docs AI_DOCS_VECTOR_INDEX=manual)
check "dev: public MCP on by default, keyword-only search without an index" 0 \
  "AI_MCP_DOCS_ENABLED=true" -- ENV_NAME=dev
check "prod: public MCP off by default" 0 "AI_MCP_DOCS_ENABLED=false" -- ENV_NAME=prod
check "prod, MCP switched on" 0 "AI_MCP_DOCS_ENABLED=true" -- ENV_NAME=prod AI_MCP_DOCS=on
check "an unknown AI_MCP_DOCS is refused" 1 "" -- ENV_NAME=dev AI_MCP_DOCS=public
check "with the docs index: bucket, index and the default embedding model" 0 \
  "AI_DOCS_VECTOR_BUCKET=axoview-dev-docs AI_DOCS_VECTOR_INDEX=manual AI_EMBED_MODEL_ID=cohere.embed-multilingual-v3" \
  -- ENV_NAME=dev "${DOCS[@]}"
check "docs index settings do not depend on the assistant" 0 \
  "AI_CHAT_ENABLED=false AI_DOCS_VECTOR_BUCKET=axoview-dev-docs" -- ENV_NAME=prod "${DOCS[@]}"

check "dev, Nova on: agents and in-chat approvals on" 0 \
  "AI_MCP_ENABLED=true AI_AGENT_WRITE_ENABLED=true" -- ENV_NAME=dev "${LIVE[@]}"
check "prod defaults: agents off" 0 "AI_MCP_ENABLED=false AI_AGENT_WRITE_ENABLED=false" \
  -- ENV_NAME=prod AI_ASSISTANT=on AI_DIAGRAM_CONTEXT=on "${LIVE[@]}"
check "prod, agents switched on" 0 "AI_MCP_ENABLED=true AI_AGENT_WRITE_ENABLED=true" \
  -- ENV_NAME=prod AI_ASSISTANT=on AI_DIAGRAM_CONTEXT=on AI_AGENTS=on "${LIVE[@]}"
check "agents need accounts" 0 "AI_MCP_ENABLED=false AI_AGENT_WRITE_ENABLED=false" \
  -- ENV_NAME=dev ACCOUNTS=off "${LIVE[@]}"
check "dev, agents switched off" 0 "AI_MCP_ENABLED=false AI_AGENT_WRITE_ENABLED=false" \
  -- ENV_NAME=dev AI_AGENTS=off "${LIVE[@]}"
check "an unknown AI_AGENTS is refused" 1 "" -- ENV_NAME=dev AI_AGENTS=maybe

check "model routing: off without the strong model from SSM" 0 "!AI_MODEL_ROUTING_ENABLED !AI_BEDROCK_STRONG_MODEL_ID" \
  -- ENV_NAME=dev "${LIVE[@]}"
check "model routing: on with live chat and the strong model from SSM" 0 \
  "AI_MODEL_ROUTING_ENABLED=true AI_BEDROCK_STRONG_MODEL_ID=apac.amazon.nova-pro-v1:0" \
  -- ENV_NAME=dev "${LIVE[@]}" AI_BEDROCK_STRONG_MODEL_ID=apac.amazon.nova-pro-v1:0
check "model routing: never in the mock preview" 0 "!AI_MODEL_ROUTING_ENABLED !AI_BEDROCK_STRONG_MODEL_ID" \
  -- ENV_NAME=dev AI_BEDROCK_STRONG_MODEL_ID=apac.amazon.nova-pro-v1:0
check "model routing: never with the assistant off" 0 "!AI_MODEL_ROUTING_ENABLED" \
  -- ENV_NAME=dev AI_ASSISTANT=off "${LIVE[@]}" AI_BEDROCK_STRONG_MODEL_ID=apac.amazon.nova-pro-v1:0

[ "$failures" -eq 0 ] || { echo "$failures case(s) failed."; exit 1; }
