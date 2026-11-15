# shellcheck shell=bash
# The AI assistant's runtime settings (docs/ai/README.md), sourced by
# argocd-bootstrap.sh and by .github/scripts/deploy/tests/ai-settings/run.sh. Defines
# resolve_ai_settings only; it changes nothing until called.
#
# Inputs (environment): ENV_NAME, ACCOUNTS (on/off, already normalised),
#   AI_ASSISTANT       off: hidden; on: signed-in users; guests: everyone (dev
#                      only). Unset = on for dev, off for prod.
#   AI_DIAGRAM_CONTEXT on/off: the "Include this page" option, which sends a
#                      description of the open page with a message so the
#                      assistant can suggest changes (it never edits). Unset =
#                      on for dev, off for prod. Takes effect only with live
#                      Nova chat; prod needs the privacy notice first.
#   AI_MCP_DOCS        on/off: the public, read-only MCP endpoint (/api/mcp)
#                      that serves the user manual to any MCP client. Unset =
#                      on for dev, off for prod. Independent of chat.
#   AI_AGENTS          on/off: AI agents working as their person (Axoview ADR
#                      0059): outside agents (Claude Code, ChatGPT, ...) sign
#                      in through Axoview's OAuth server and use the workspace
#                      MCP server (/api/mcp/workspace), and the in-app
#                      assistant may make a suggested change once its person
#                      approves it (with page suggestions). Every change
#                      waits for the person. Needs accounts. Unset = on for
#                      dev, off for prod.
#   AI_BEDROCK_STRONG_MODEL_ID: from SSM, set only when Terraform's
#                      ai_model_routing_enabled is on; switches model routing on.
#   AI_BEDROCK_MODEL_ID, AI_GUARDRAIL_ID, AI_GUARDRAIL_VERSION: from SSM, set
#                      only when Terraform's ai_nova_enabled is on.
#   AI_DOCS_VECTOR_BUCKET, AI_DOCS_VECTOR_INDEX, AI_EMBED_MODEL_ID: from SSM,
#                      set only when Terraform's ai_docs_search_enabled is on;
#                      without them manual search is keyword-only.
# Outputs: AI_SETTINGS (kubectl --from-literal arguments, every AI_* flag
#   written explicitly), AI_MODE (one line for the log). Returns 1 on an
#   invalid input, after printing the error.
#
# RAG over private data stays false until its stage ships.

resolve_ai_settings() {
  local chat=false guest=false context=false
  if [ -z "${AI_ASSISTANT:-}" ]; then
    if [ "$ENV_NAME" = dev ]; then AI_ASSISTANT=on; else AI_ASSISTANT=off; fi
  fi
  case "$(tr '[:upper:]' '[:lower:]' <<<"$AI_ASSISTANT")" in
    on|true) AI_ASSISTANT=on; chat=true ;;
    guests) AI_ASSISTANT=guests; chat=true; guest=true ;;
    off|false) AI_ASSISTANT=off ;;
    *) echo "::error::AI_ASSISTANT must be on, guests or off. Got: $AI_ASSISTANT"; return 1 ;;
  esac
  if [ "$AI_ASSISTANT" = guests ] && [ "$ENV_NAME" = prod ]; then
    echo "::error::AI_ASSISTANT=guests is not allowed in prod yet: guest access needs rate limits, a budget and an emergency shutoff first (docs/ai/README.md). Use on or off."
    return 1
  fi
  if [ "$AI_ASSISTANT" = on ] && [ "${ACCOUNTS:-on}" = off ]; then
    echo "::warning title=AI assistant::AI_ASSISTANT is on but accounts are off in $ENV_NAME, so nobody is signed in and the assistant stays hidden."
  fi

  if [ -z "${AI_DIAGRAM_CONTEXT:-}" ]; then
    if [ "$ENV_NAME" = dev ]; then AI_DIAGRAM_CONTEXT=on; else AI_DIAGRAM_CONTEXT=off; fi
  fi
  case "$(tr '[:upper:]' '[:lower:]' <<<"$AI_DIAGRAM_CONTEXT")" in
    on|true) AI_DIAGRAM_CONTEXT=on ;;
    off|false) AI_DIAGRAM_CONTEXT=off ;;
    *) echo "::error::AI_DIAGRAM_CONTEXT must be on or off. Got: $AI_DIAGRAM_CONTEXT"; return 1 ;;
  esac

  if [ -z "${AI_MCP_DOCS:-}" ]; then
    if [ "$ENV_NAME" = dev ]; then AI_MCP_DOCS=on; else AI_MCP_DOCS=off; fi
  fi
  local mcp_docs=false
  case "$(tr '[:upper:]' '[:lower:]' <<<"$AI_MCP_DOCS")" in
    on|true) AI_MCP_DOCS=on; mcp_docs=true ;;
    off|false) AI_MCP_DOCS=off ;;
    *) echo "::error::AI_MCP_DOCS must be on or off. Got: $AI_MCP_DOCS"; return 1 ;;
  esac

  if [ -z "${AI_AGENTS:-}" ]; then
    if [ "$ENV_NAME" = dev ]; then AI_AGENTS=on; else AI_AGENTS=off; fi
  fi
  local agents=false
  case "$(tr '[:upper:]' '[:lower:]' <<<"$AI_AGENTS")" in
    on|true) AI_AGENTS=on; agents=true ;;
    off|false) AI_AGENTS=off ;;
    *) echo "::error::AI_AGENTS must be on or off. Got: $AI_AGENTS"; return 1 ;;
  esac
  # An agent works as a signed-in person: without accounts there is no one.
  if [ "$agents" = true ] && [ "${ACCOUNTS:-on}" = off ]; then
    echo "::warning title=AI agents::AI_AGENTS is on but accounts are off in $ENV_NAME, so agents stay off."
    agents=false
  fi

  # Live answers from Bedrock Nova need the model and the guardrail, which
  # exist only when Terraform's ai_nova_enabled is on (modules/ai/ai.tf,
  # loaded from SSM). Without them the API reports liveChat false and the
  # assistant keeps its mock preview.
  local live=false
  if [ "$chat" = true ] && [ -n "${AI_BEDROCK_MODEL_ID:-}" ] && [ -n "${AI_GUARDRAIL_ID:-}" ] && [ -n "${AI_GUARDRAIL_VERSION:-}" ]; then
    live=true
  fi
  # The page description goes to the model, so it is only offered where a
  # model answers; the mock preview has nothing to send it to.
  if [ "$AI_DIAGRAM_CONTEXT" = on ] && [ "$live" = true ]; then context=true; fi

  # Requires deployment flag and browser consent; off by default.
  local product_analytics=false
  case "$(tr '[:upper:]' '[:lower:]' <<<"${PRODUCT_ANALYTICS:-off}")" in
    on|true) product_analytics=true ;;
    off|false) ;;
    *) echo "::error::PRODUCT_ANALYTICS must be on or off."; return 1 ;;
  esac
  # How long after the last edit a diagram is saved, in ms (Axoview
  # src/autosaveDelay.js): the API uses it for live-session snapshots and tells
  # the app through /api/config. Unset = the app's default, 1.5 s. A value the
  # API would ignore fails the deploy here instead of going unnoticed.
  local autosave=()
  if [ -n "${AUTOSAVE_DELAY_MS:-}" ]; then
    if ! [[ "$AUTOSAVE_DELAY_MS" =~ ^[0-9]{1,5}$ ]] || [ "$AUTOSAVE_DELAY_MS" -lt 250 ] || [ "$AUTOSAVE_DELAY_MS" -gt 30000 ]; then
      echo "::error::AUTOSAVE_DELAY_MS must be a whole number of milliseconds from 250 to 30000 (1500 = 1.5 s); got '$AUTOSAVE_DELAY_MS'."
      return 1
    fi
    autosave=(--from-literal=AUTOSAVE_DELAY_MS="$((10#$AUTOSAVE_DELAY_MS))")
  fi
  AI_SETTINGS=(
    ${autosave[@]+"${autosave[@]}"}
    --from-literal=PRODUCT_ANALYTICS_ENABLED="$product_analytics"
    --from-literal=AI_CHAT_ENABLED="$chat"
    --from-literal=AI_GUEST_ENABLED="$guest"
    --from-literal=AI_DIAGRAM_CONTEXT_ENABLED="$context"
    --from-literal=AI_MCP_ENABLED="$agents"
    --from-literal=AI_MCP_DOCS_ENABLED="$mcp_docs"
    --from-literal=AI_RAG_ENABLED=false
    --from-literal=AI_AGENT_WRITE_ENABLED="$([ "$agents" = true ] && [ "$context" = true ] && echo true || echo false)"
  )
  # The manual's vector index (modules/ai/docs_search.tf): used by the assistant and MCP
  # search, and by the docs-index Job that fills it.
  local docs_search=keyword
  if [ -n "${AI_DOCS_VECTOR_BUCKET:-}" ] && [ -n "${AI_DOCS_VECTOR_INDEX:-}" ]; then
    AI_SETTINGS+=(
      --from-literal=AI_DOCS_VECTOR_BUCKET="$AI_DOCS_VECTOR_BUCKET"
      --from-literal=AI_DOCS_VECTOR_INDEX="$AI_DOCS_VECTOR_INDEX"
      --from-literal=AI_EMBED_MODEL_ID="${AI_EMBED_MODEL_ID:-cohere.embed-multilingual-v3}"
    )
    docs_search="keyword + vector ($AI_DOCS_VECTOR_BUCKET/$AI_DOCS_VECTOR_INDEX)"
  fi
  AI_MODE=preview
  if [ "$live" = true ]; then
    AI_SETTINGS+=(
      --from-literal=AI_BEDROCK_MODEL_ID="$AI_BEDROCK_MODEL_ID"
      --from-literal=AI_GUARDRAIL_ID="$AI_GUARDRAIL_ID"
      --from-literal=AI_GUARDRAIL_VERSION="$AI_GUARDRAIL_VERSION"
    )
    AI_MODE="live Nova chat ($AI_BEDROCK_MODEL_ID, guardrail $AI_GUARDRAIL_ID v$AI_GUARDRAIL_VERSION)"
    # Model routing (Axoview ADR 0061): the strong model's ID is in SSM only
    # when Terraform's ai_model_routing_enabled granted it, so its presence is
    # the switch. The API sends harder messages to it and falls back to the
    # configured model if it fails.
    if [ -n "${AI_BEDROCK_STRONG_MODEL_ID:-}" ]; then
      AI_SETTINGS+=(
        --from-literal=AI_MODEL_ROUTING_ENABLED=true
        --from-literal=AI_BEDROCK_STRONG_MODEL_ID="$AI_BEDROCK_STRONG_MODEL_ID"
      )
      AI_MODE+=", model routing to $AI_BEDROCK_STRONG_MODEL_ID"
    fi
    if [ "$context" = true ]; then
      AI_MODE+=", page suggestions on"
    else
      AI_MODE+=", page suggestions off"
    fi
  elif [ "$chat" = true ]; then
    AI_MODE="mock preview (ai_nova_enabled is off for $ENV_NAME)"
    [ "$AI_DIAGRAM_CONTEXT" = on ] && AI_MODE+=", page suggestions wait for live chat"
  fi
  if [ "$context" = true ] && [ "$ENV_NAME" = prod ]; then
    echo "::notice title=AI page suggestions in prod::Signed-in users can send a description of the open page (item names, connections, page text) to Amazon Nova. Make sure the privacy notice covers this (docs/ai/README.md, user actions)."
  fi
  if [ "$AI_ASSISTANT" = off ]; then
    echo "AI assistant in $ENV_NAME: off"
  else
    echo "AI assistant in $ENV_NAME: $AI_ASSISTANT, $AI_MODE"
  fi
  echo "Manual search in $ENV_NAME: $docs_search; public MCP (/api/mcp): $AI_MCP_DOCS"
  echo "AI agents in $ENV_NAME (workspace MCP /api/mcp/workspace, approvals): $([ "$agents" = true ] && echo on || echo off)"
}
