#!/usr/bin/env bash
# Dopo ogni modifica di Claude a un file .dart: lo analizza.
# Gli errori dell'analisi tornano a Claude (exit 2) perché li corregga subito.
# Senza Dart installato non fa nulla.
set -u
input=$(cat)
file=$(printf '%s' "$input" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("tool_input",{}).get("file_path",""))' 2>/dev/null)
case "$file" in *.dart) ;; *) exit 0 ;; esac
[ -f "$file" ] || exit 0
export PATH="${FLUTTER_DIR:-$HOME/flutter}/bin:$PATH"
command -v dart >/dev/null 2>&1 || exit 0
# Solo se Dart è già pronto (il primo download lo fa lo script di avvio).
dart --version >/dev/null 2>&1 || exit 0

# Niente "dart format": il codice non è formattato con dart format e
# riformattare file interi renderebbe illeggibili le differenze.
cd "${CLAUDE_PROJECT_DIR:-.}" || exit 0
out=$(dart analyze --fatal-infos=false --fatal-warnings=false "$file" 2>&1)
if printf '%s' "$out" | grep -q 'error -'; then
  printf '%s\n' "$out" | grep -E 'error -' | head -30 >&2
  exit 2
fi
exit 0
