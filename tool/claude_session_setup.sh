#!/usr/bin/env bash
# Avvio di una sessione di Claude Code: installa Flutter (stable, come in CI)
# e scarica i pacchetti, così analisi e test girano prima di ogni push.
# Non blocca mai la sessione: se qualcosa non va, lo dice ed esce con 0.
set -u
FLUTTER_DIR="${FLUTTER_DIR:-$HOME/flutter}"
PROJECT="${CLAUDE_PROJECT_DIR:-$(cd "$(dirname "$0")/.." && pwd)}"

say() { echo "[setup flutter] $*"; }

if [ ! -x "$FLUTTER_DIR/bin/flutter" ]; then
  say "scarico Flutter (stable)…"
  git clone -q --depth 1 -b stable https://github.com/flutter/flutter.git "$FLUTTER_DIR" \
    || { say "clone di Flutter non riuscito: analisi e test restano solo in CI"; exit 0; }
fi
export PATH="$FLUTTER_DIR/bin:$PATH"

# Il primo avvio scarica il Dart SDK da storage.googleapis.com.
if ! flutter --disable-analytics >/dev/null 2>&1 || ! dart --version >/dev/null 2>&1; then
  say "Dart SDK non scaricabile (serve accesso a storage.googleapis.com e pub.dev):"
  say "analisi e test restano solo in CI"
  exit 0
fi

# Niente statistiche d'uso (google-analytics qui è bloccato e riempie i log).
flutter config --no-analytics >/dev/null 2>&1
dart --disable-analytics >/dev/null 2>&1

# Il PATH vale per tutti i comandi della sessione.
if [ -n "${CLAUDE_ENV_FILE:-}" ]; then
  echo "export PATH=\"$FLUTTER_DIR/bin:\$PATH\"" >> "$CLAUDE_ENV_FILE"
fi

cd "$PROJECT" || exit 0
if flutter pub get >/dev/null 2>&1; then
  say "pronto: $(flutter --version 2>/dev/null | head -1). Prima di ogni push: flutter analyze && flutter test"
else
  say "flutter pub get non riuscito: analisi e test restano solo in CI"
fi
exit 0
