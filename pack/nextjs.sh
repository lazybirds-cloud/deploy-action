#!/usr/bin/env bash
# Empacota um Next.js standalone como artifact LazyHost (lazyhost.js na raiz).
# Espelho do openpods/builds/runtime/build.sh (o portal valida o contrato:
# lazyhost.js obrigatório na raiz).
set -euo pipefail
: "${SOURCE_DIR:?SOURCE_DIR obrigatório}"
OUT="${ARTIFACT_PATH:?ARTIFACT_PATH obrigatório}"
cd "$SOURCE_DIR"
# CI=1 etc. antes do install. NODE_ENV=production NÃO: com ele setado no
# install, npm/yarn1 omitem devDependencies (typescript/tailwind somem e o
# next build quebra) — igual ao build.sh do portal.
export CI=1 NEXT_TELEMETRY_DISABLED=1 COREPACK_ENABLE_DOWNLOAD_PROMPT=0
if [ -f pnpm-lock.yaml ]; then PM="corepack pnpm"; elif [ -f yarn.lock ]; then PM="corepack yarn"; else PM="npm"; fi
if [ -f pnpm-lock.yaml ]; then $PM install --frozen-lockfile
elif [ -f yarn.lock ]; then $PM install
elif [ -f package-lock.json ]; then npm ci --no-audit --no-fund
else npm install --no-audit --no-fund
fi
# Forces output: 'standalone' sem mexer no next.config (igual ao build.sh).
# NODE_ENV só aqui, DEPOIS do install — ver comentário acima.
export NEXT_PRIVATE_STANDALONE=true NODE_ENV=production
if node -e 'process.exit(require("./package.json").scripts?.build ? 0 : 1)'; then
  $PM run build
else
  npx next build
fi
# empacotamento idêntico ao build.sh (standalone + static + public + lazyhost.js):
PKG=$(mktemp -d)
if [ -f .next/standalone/server.js ] || [ -n "$(find .next/standalone -name server.js -not -path '*/node_modules/*' 2>/dev/null | head -1)" ]; then
  SERVER=$(cd .next/standalone && find . -name server.js -not -path '*/node_modules/*' | awk '{ print length, $0 }' | sort -n | head -1 | cut -d' ' -f2-)
  APPDIR=$(dirname "$SERVER")
  cp -a .next/standalone/. "$PKG/"
  mkdir -p "$PKG/$APPDIR/.next"
  [ -d .next/static ] && cp -a .next/static "$PKG/$APPDIR/.next/static"
  [ -d public ] && cp -a public "$PKG/$APPDIR/public"
  cat > "$PKG/lazyhost.js" <<JS
const path = require("path");
const dir = path.join(__dirname, "$APPDIR");
process.chdir(dir);
require(path.join(dir, "server.js"));
JS
elif [ -f out/index.html ]; then
  cp -a out "$PKG/site"
  cp "$(dirname "$0")/static_server.js" "$PKG/lazyhost.js" 2>/dev/null || {
    echo "::error::Static export (out/) via build: github ainda não é suportado — o portal injeta o static_server.js. Use build: portal para export estático."
    exit 1
  }
else
  echo "::error::Não encontramos a saída do build (.next/standalone nem out/). O projeto é Next.js?"
  exit 1
fi
tar czf "$OUT" -C "$PKG" .
