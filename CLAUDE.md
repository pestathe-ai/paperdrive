# D. PaperLink Lab (Paperdrive)

App Android in Flutter: archivio personale di documenti sincronizzato con Google
Drive, che legge (OCR), classifica, rinomina e archivia da solo e impara dalle
correzioni dell'utente. L'utente scrive in italiano (spesso a voce: parole a
volte trascritte male).

## Come si lavora
- Le scelte tecniche e di design si fanno da soli, senza chiedere. Per una
  funzione nuova e grande: prima si scrive il piano, poi si fa.
- Compilazione: solo GitHub Actions (`.github/workflows/build-apk.yml`). Ogni
  push su `main` crea la release `build-N` con `app-arm64-v8a-release.apk`.
  `[skip ci]` nel messaggio salta la build.
- Se Flutter è installato (hook di avvio, `tool/claude_session_setup.sh`):
  `flutter analyze && flutter test` prima di ogni push.
- GitHub: usare `gh api` (REST). GraphQL (`gh run watch`, `gh release list`) qui
  è bloccato.
- Consegna: aumentare la versione in `pubspec.yaml`, commit in italiano, push,
  attendere la build, dare il link dell'APK con un breve riepilogo in italiano
  (skill `/paperdrive-release`).
- Commenti e testi dell'interfaccia in italiano.

## Regole del prodotto (non cambiarle senza che l'utente lo chieda)
- Percorsi su Drive: prima la persona, poi categoria e sottocartelle imparate.
- La data va in FONDO al nome del file.
- Mai file o cartelle doppie (le cartelle si confrontano con `folderKey`).
- Su Drive non si cancella nulla: solo cestino. Le cartelle in `placed` o
  `stillUsed` non vanno mai nel cestino.
- Le correzioni fatte su Drive si leggono PRIMA dei caricamenti.
- "Da pagare": il documento resta solo nell'app (niente cartella su Drive), finché
  non è pagato.
- "Da importare": i file si trattano come quelli aggiunti dal telefono; le
  cartelle in cui stavano (es. Dropbox) non contano.
- Ogni foto, file o condivisione passa dalla coda (`import_queue.dart`) PRIMA di
  essere letta, ed esce solo a documento salvato: mai chiamare `_ingestAll`
  direttamente e mai buttare un file che non si riesce a leggere.
- Spese a rate (soprattutto condominio): il nome dice sempre quale rata e quale
  spesa (`installments.dart`); non si copiano mai dal documento d'esempio.
- Backup (`backup_service.dart`): deve dire sempre se manca qualche PDF; mai
  password delle email dentro.
- Persona: prima i codici fiscali già noti, poi il nome, poi l'AI.
- Ciò che l'app ha imparato vince sulle regole iniziali; l'AI crea categorie o
  tag solo finché ci sono meno di `Learner.minTraining` esempi.

## Privacy
- Il repository è PUBBLICO. Nei test e nelle risorse solo dati inventati: mai
  documenti, nomi, indirizzi, email o codici fiscali reali dell'utente.

## Dove stanno le cose
- `lib/core/`: logica pura (classificazione, persone, percorsi, OCR, importi), con i test in `test/`.
- `lib/services/`: Drive (`drive_sync.dart`) e salvataggio locale (`storage.dart`).
- `lib/state/app_state.dart`: stato dell'app, importazione, coda, sincronizzazione.
- `lib/ui/`: schermate.
- `test/risk_regressions_test.dart`: un test per ogni bug corretto. Aggiungerne uno a ogni correzione.
