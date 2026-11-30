#!/usr/bin/env bash
# LazyHost Deploy — calls the portal MCP deploy tools.
# Requires: zip, curl, jq (present on GitHub runners).
set -euo pipefail

PORTAL_URL="${INPUT_PORTAL_URL%/}"
MCP="$PORTAL_URL/mcp/"
TOKEN="$INPUT_TOKEN"
WAIT_SECONDS=$(( ${INPUT_WAIT_MINUTES:-15} * 60 ))
BUILD_MODE="${INPUT_BUILD:-portal}"
# Base das chamadas REST de artifact (upload + status). O Cloudflare desafia
# IPs de runners (Managed Challenge no portal inteiro), então o modo github
# fala com o host direto (DNS-only, sem CF) — mesmo padrão do registry-direct.
REST_BASE="${INPUT_UPLOAD_URL:-https://builds-direct.lazybirds.cloud}"

fail() { echo "::error::$1"; exit 1; }
command -v zip >/dev/null || fail "zip is required"
command -v jq >/dev/null || fail "jq is required"
command -v curl >/dev/null || fail "curl is required"
# Directory holding pack/, static_server.js etc. GITHUB_ACTION_PATH is only
# set inside Actions — a local run (agent, non-GH CI) falls back to the
# script's own directory.
ACTION_DIR="${GITHUB_ACTION_PATH:-$(dirname "$0")}"
case "$BUILD_MODE" in
  portal|github) ;;
  *) fail "build deve ser 'portal' ou 'github' (recebido: '$BUILD_MODE')." ;;
esac

ENV_JSON="${INPUT_ENV:-}"
SECRET_JSON="${INPUT_SECRET_ENV:-}"
[ -z "$ENV_JSON" ] && ENV_JSON='{}'
[ -z "$SECRET_JSON" ] && SECRET_JSON='{}'

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# The token goes in a header file (curl -H @file), so it never shows on the command line.
[ -n "$TOKEN" ] || fail "token is empty (set the LAZYBIRDS_TOKEN secret)"
echo "::add-mask::$TOKEN"
printf 'Authorization: Bearer %s\n' "$TOKEN" > "$WORK/auth.h"
chmod 600 "$WORK/auth.h"

# mcp_call <request file> <response file> → prints the HTTP status code (000 = no answer)
mcp_call() {
  curl -sS -X POST "$MCP" \
    -H @"$WORK/auth.h" \
    -H 'Content-Type: application/json' \
    -H 'Accept: application/json' \
    --data-binary "@$1" -o "$2" -w '%{http_code}' || echo 000
}

DEP_ID=""
BUILD_ID=""
URL=""

if [ "$BUILD_MODE" = "github" ]; then
  # ══ build: github — o artifact é compilado AQUI e sobe via REST ═════════
  # O portal valida o payload (pb_* dirs / lazyhost.js) e só monta + publica;
  # nenhum zip de código passa pelo MCP.
  # ── 1. Detect the kind ───────────────────────────────────────────────────
  cd "$INPUT_SOURCE_DIR"
  if [ -d pb_hooks ] || [ -d pb_migrations ] || [ -d pb_public ]; then
    KIND="pocketbase"
  elif [ -f package.json ] && grep -q '"next"' package.json; then
    KIND="nextjs"
  else
    fail "Não identificamos o projeto em '$INPUT_SOURCE_DIR': esperávamos pb_hooks/, pb_migrations/ ou pb_public/ (PocketBase) ou um package.json com \"next\" nas dependências (Next.js)."
  fi
  # ── 2. First deploy without deployment_id: only PocketBase (allows_empty) ─
  DEP_ID="${INPUT_DEPLOYMENT_ID:-}"
  if [ -z "$DEP_ID" ] && [ "$KIND" != "pocketbase" ]; then
    fail "Primeiro deploy do app '${INPUT_APP_SLUG:-$KIND}' via build: github ainda não é suportado — faça o primeiro deploy com build: portal (e depois mude para build: github)."
  fi
  # ── 3. Pack the artifact ─────────────────────────────────────────────────
  if [ "$KIND" = "pocketbase" ]; then
    # Artifact: pb_* na raiz do tar.gz; o binário do PocketBase é injetado
    # pelo LazyHost (versão/arquitetura da plataforma) — não o envie.
    DIRS=()
    for d in pb_hooks pb_migrations pb_public; do
      [ -d "$d" ] && DIRS+=("$d")
    done
    [ "${#DIRS[@]}" -gt 0 ] || fail "Nenhum pb_hooks/, pb_migrations/ ou pb_public/ para empacotar em '$INPUT_SOURCE_DIR'."
    tar czf "$WORK/artifact.tgz" "${DIRS[@]}"
  else
    SOURCE_DIR="$INPUT_SOURCE_DIR" ARTIFACT_PATH="$WORK/artifact.tgz" \
      bash "$ACTION_DIR/pack/nextjs.sh"
  fi
  SIZE=$(wc -c < "$WORK/artifact.tgz" | tr -d '[:space:]')
  MAX=$((95 * 1024 * 1024))
  [ "$SIZE" -le "$MAX" ] || fail "artifact.tgz is $SIZE bytes; the limit is 95 MB (check your excludes)."

  # ── 4. First deploy (PocketBase): create it blank via MCP ─────────────────
  if [ -z "$DEP_ID" ]; then
    [ -n "${INPUT_APP_SLUG:-}" ] || fail "app_slug is required for the first deploy (or pass deployment_id to update)"
    jq -n --arg tool "create_deployment" \
      --arg app "$INPUT_APP_SLUG" \
      --arg name "artifact-${GITHUB_SHA:-local}.tgz" \
      --argjson env "$ENV_JSON" --argjson sec "$SECRET_JSON" \
      '{jsonrpc:"2.0", id:1, method:"tools/call",
        params:{name:$tool,
          arguments:{app_slug:$app,
            env:(if $env == {} then null else $env end),
            secret_env:(if $sec == {} then null else $sec end),
            source_filename:$name}}}' \
      > "$WORK/req.json"
    HTTP=$(mcp_call "$WORK/req.json" "$WORK/resp.txt")
    case "$HTTP" in
      200) ;;
      401|403) fail "LazyHost: HTTP $HTTP — the token was refused (needs the deployments.write capability)." ;;
      000) fail "LazyHost: no answer from $MCP." ;;
      *) echo "Response: $(head -c 300 "$WORK/resp.txt")"; fail "LazyHost: HTTP $HTTP from $MCP." ;;
    esac
    jq -e . "$WORK/resp.txt" >/dev/null 2>&1 || { echo "Response: $(head -c 300 "$WORK/resp.txt")"; fail "LazyHost: the answer is not JSON."; }
    if jq -e '.error' "$WORK/resp.txt" >/dev/null; then
      fail "LazyHost: $(jq -r '.error.message // "JSON-RPC error"' "$WORK/resp.txt")"
    fi
    if jq -e '.result.isError == true' "$WORK/resp.txt" >/dev/null; then
      fail "LazyHost: $(jq -r '.result.content[0].text // "deploy failed"' "$WORK/resp.txt")"
    fi
    DEP_ID=$(jq -r '.result.structuredContent.deployment_id // .result.structuredContent.id // empty' "$WORK/resp.txt")
    URL=$(jq -r '.result.structuredContent.url // empty' "$WORK/resp.txt")
    [ -n "$DEP_ID" ] || fail "LazyHost: create_deployment não devolveu deployment_id."
    echo "LazyHost: deployment=$DEP_ID url=$URL (criado sem código; o artifact vem a seguir)"
  fi

  # ── 5. Upload the artifact via the REST endpoint ─────────────────────────
  HTTP=$(curl -sS -X POST \
    -H @"$WORK/auth.h" \
    -H "X-Artifact-Filename: artifact-${GITHUB_SHA:-local}.tgz" \
    -H 'Content-Type: application/x-tar+gzip' \
    --data-binary "@$WORK/artifact.tgz" \
    -o "$WORK/resp.json" -w "%{http_code}" \
    "$REST_BASE/builds/artifact-upload/$DEP_ID/" || echo 000)
  if [ "$HTTP" != "202" ]; then
    MSG=$(jq -r '.error // empty' "$WORK/resp.json" 2>/dev/null || true)
    # ${MSG%.} remove o ponto final da mensagem do portal (senão sai "..").
    fail "LazyHost: artifact upload HTTP $HTTP${MSG:+ — ${MSG%.}}."
  fi
  DEP_ID=$(jq -r '.deployment_id' "$WORK/resp.json")
  BUILD_ID=$(jq -r '.build_id' "$WORK/resp.json")
  echo "LazyHost: artifact aceito — deployment=$DEP_ID build=$BUILD_ID"
else
  # ══ build: portal — unchanged: zip → base64 → MCP ═══════════════════════
  # ── 1. Package the source ────────────────────────────────────────────────
  cd "$INPUT_SOURCE_DIR"
EXCLUDES=(-x 'node_modules/*' '.git/*' '.next/*' 'pb_data/*' '.DS_Store' '__MACOSX/*')
if [ -n "${INPUT_EXCLUDES:-}" ]; then
  for e in $INPUT_EXCLUDES; do EXCLUDES+=("-x" "$e"); done
fi
zip -qr "$WORK/app.zip" . "${EXCLUDES[@]}"
SIZE=$(wc -c < "$WORK/app.zip" | tr -d '[:space:]')
MAX=$((50 * 1024 * 1024))
[ "$SIZE" -le "$MAX" ] || fail "app.zip is $SIZE bytes; the limit is 50 MB (check your excludes)."
# base64 em arquivo (linha-a-linha ok: o servidor ignora whitespace) —
# o JSON da requisição é montado com --rawfile p/ não estourar ARG_MAX.
base64 -i "$WORK/app.zip" > "$WORK/app.b64"

# ── 2. Build the request JSON ────────────────────────────────────────────
if [ -n "${INPUT_DEPLOYMENT_ID:-}" ]; then
  jq -n --arg tool "upload_deployment_version" \
    --arg id "$INPUT_DEPLOYMENT_ID" \
    --arg name "${GITHUB_SHA:-source.zip}" \
    --rawfile b64 "$WORK/app.b64" \
    '{jsonrpc:"2.0", id:1, method:"tools/call",
      params:{name:$tool,
        arguments:{deployment_id:$id, source_zip_b64:$b64, source_filename:$name}}}' \
    > "$WORK/req.json"
else
  [ -n "${INPUT_APP_SLUG:-}" ] || fail "app_slug is required for the first deploy (or pass deployment_id to update)"
  jq -n --arg tool "create_deployment" \
    --arg app "$INPUT_APP_SLUG" \
    --arg name "${GITHUB_SHA:-source.zip}" \
    --argjson env "$ENV_JSON" --argjson sec "$SECRET_JSON" \
    --rawfile b64 "$WORK/app.b64" \
    '{jsonrpc:"2.0", id:1, method:"tools/call",
      params:{name:$tool,
        arguments:{app_slug:$app,
          env:(if $env == {} then null else $env end),
          secret_env:(if $sec == {} then null else $sec end),
          source_zip_b64:$b64, source_filename:$name}}}' \
    > "$WORK/req.json"
fi

# ── 3. Call the MCP endpoint ─────────────────────────────────────────────
HTTP=$(mcp_call "$WORK/req.json" "$WORK/resp.txt")
case "$HTTP" in
  200) ;;
  401|403) fail "LazyHost: HTTP $HTTP — the token was refused (needs the deployments.write capability)." ;;
  000) fail "LazyHost: no answer from $MCP." ;;
  *) echo "Response: $(head -c 300 "$WORK/resp.txt")"; fail "LazyHost: HTTP $HTTP from $MCP." ;;
esac
jq -e . "$WORK/resp.txt" >/dev/null 2>&1 || { echo "Response: $(head -c 300 "$WORK/resp.txt")"; fail "LazyHost: the answer is not JSON."; }
RESP=$(cat "$WORK/resp.txt")
if echo "$RESP" | jq -e '.error' >/dev/null; then
  fail "LazyHost: $(echo "$RESP" | jq -r '.error.message // "JSON-RPC error"')"
fi
if echo "$RESP" | jq -e '.result.isError == true' >/dev/null; then
  MSG=$(echo "$RESP" | jq -r '.result.content[0].text // "deploy failed"')
  fail "LazyHost: $MSG"
fi
DEP_ID=$(echo "$RESP" | jq -r '.result.structuredContent.deployment_id // .result.structuredContent.id // empty')
BUILD_ID=$(echo "$RESP" | jq -r '.result.structuredContent.build.id // .result.structuredContent.build_id // empty')
URL=$(echo "$RESP" | jq -r '.result.structuredContent.url // empty')
  echo "LazyHost: deployment=$DEP_ID build=$BUILD_ID url=$URL"
fi

# ── 4. Wait for the build ────────────────────────────────────────────────
# A failed poll (network blip, 5xx) is retried; only 5 failures in a row stop the job.
# build: github polls via REST (GET /builds/artifact-status/<id>/) because
# Cloudflare challenges /mcp/ (403 HTML) for GitHub runner IPs; build: portal
# keeps using the MCP get_build tool.
if [ -n "$BUILD_ID" ]; then
  if [ "$BUILD_MODE" != "github" ]; then
    jq -n --arg id "$BUILD_ID" \
      '{jsonrpc:"2.0", id:2, method:"tools/call", params:{name:"get_build", arguments:{build_id:$id, tail_lines:40}}}' \
      > "$WORK/poll.json"
  fi
  START=$(date +%s)
  MISSES=0
  while :; do
    ELAPSED=$(( $(date +%s) - START ))
    [ "$ELAPSED" -ge "$WAIT_SECONDS" ] && fail "Timed out waiting for the build (${WAIT_SECONDS}s)."
    if [ "$BUILD_MODE" = "github" ]; then
      HTTP=$(curl -sS -X GET -H @"$WORK/auth.h" \
        -o "$WORK/poll.json" -w '%{http_code}' \
        "$REST_BASE/builds/artifact-status/$BUILD_ID/" || echo 000)
      if [ "$HTTP" != 200 ] || ! jq -e '.status' "$WORK/poll.json" >/dev/null 2>&1; then
        MISSES=$((MISSES + 1))
        echo "build: status check failed (HTTP $HTTP, $MISSES/5)"
        [ "$MISSES" -ge 5 ] && fail "LazyHost: could not read the build status (HTTP $HTTP)."
        sleep 10
        continue
      fi
      MISSES=0
      S=$(jq -r '.status // "pending"' "$WORK/poll.json")
      echo "build: $S (${ELAPSED}s)"
      case "$S" in
        succeeded) break ;;
        failed|cancelled)
          # REST devolve o log como string (com "\n"); array só por segurança.
          jq -r '.log | if type == "array" then join("\n") else (. // "") end' "$WORK/poll.json" | tail -40
          fail "Build $S on LazyHost — see the log above."
          ;;
      esac
    else
      HTTP=$(mcp_call "$WORK/poll.json" "$WORK/poll.txt")
      if [ "$HTTP" != 200 ] || ! jq -e '.result.structuredContent' "$WORK/poll.txt" >/dev/null 2>&1; then
        MISSES=$((MISSES + 1))
        echo "build: status check failed (HTTP $HTTP, $MISSES/5)"
        [ "$MISSES" -ge 5 ] && fail "LazyHost: could not read the build status (HTTP $HTTP)."
        sleep 10
        continue
      fi
      MISSES=0
      S=$(jq -r '.result.structuredContent.status // "pending"' "$WORK/poll.txt")
      echo "build: $S (${ELAPSED}s)"
      case "$S" in
        succeeded) break ;;
        failed|cancelled)
          # get_build devolve o log como array de linhas — junte antes de imprimir
          # (jq -r numa lista sai como JSON array, com colchetes).
          jq -r '.result.structuredContent.log | if type == "array" then join("\n") else . end // empty' "$WORK/poll.txt" | tail -40
          fail "Build $S on LazyHost — see the log above."
          ;;
      esac
    fi
    sleep 10
  done
fi

OUT="${GITHUB_OUTPUT:-/dev/null}"
{
  echo "deployment_id=$DEP_ID"
  echo "build_id=$BUILD_ID"
  echo "build_status=succeeded"
  echo "url=$URL"
} >> "$OUT"
echo "LazyHost: deployed ✓"
