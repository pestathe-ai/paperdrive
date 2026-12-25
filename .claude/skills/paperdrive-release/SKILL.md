---
name: paperdrive-release
description: Pubblica una nuova versione di D. PaperLink Lab - aumenta la versione, commit e push, attende la build su GitHub Actions e restituisce il link dell'APK con un riepilogo in italiano.
disable-model-invocation: true
---

# Rilascio di D. PaperLink Lab

Argomento facoltativo: il messaggio di commit (in italiano). Se manca, scrivilo
tu dalle modifiche.

1. **Controllo locale** (se `flutter` è disponibile):
   `flutter analyze --no-fatal-infos --no-fatal-warnings && flutter test`.
   Se fallisce, correggi prima di continuare.
2. **Privacy**: in `git diff --cached` e nei file nuovi di `test/` e `assets/` non devono
   esserci dati reali (codici fiscali validi, nomi, indirizzi, email dell'utente).
3. **Versione**: in `pubspec.yaml` aumenta la patch e il numero di build
   (es. `0.29.3+66` → `0.29.4+67`).
4. **Commit e push** su `main`:
   `git add -A && git commit -m "<messaggio in italiano>" && git push`.
5. **Attendi la build** (solo REST: GraphQL è bloccato):
   ```bash
   sha=$(git rev-parse --short HEAD)
   for i in $(seq 1 50); do
     r=$(gh api "repos/pestathe-ai/paperdrive/actions/runs?per_page=5" \
       -q ".workflow_runs[] | select(.head_sha | startswith(\"$sha\")) | \"\(.status) \(.conclusion) \(.id)\"" | head -1)
     case "$r" in completed*) break;; esac; sleep 15
   done; echo "$r"
   ```
6. **Se è fallita**: leggi gli errori con
   `gh api repos/pestathe-ai/paperdrive/check-runs/<id>/annotations` (prendi l'id del
   check-run da `gh api repos/pestathe-ai/paperdrive/commits/$sha/check-runs`), correggi
   e ricomincia dal punto 1.
7. **Link**: `gh api "repos/pestathe-ai/paperdrive/releases?per_page=1" -q '.[0] | "\(.tag_name) \(.assets[].browser_download_url)"'`
   e verifica che la release sia di questo commit.
8. **Riepilogo all'utente** in italiano, breve: cosa cambia per lui (non come è fatto),
   il link all'`app-arm64-v8a-release.apk`, e l'avviso che non è stato provato sul telefono.
