import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:file_picker/file_picker.dart' show FilePicker, FileType;
import 'package:enough_mail/enough_mail.dart' show ContentDisposition, MimeMessage;
import 'package:material_ui/material_ui.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../core/ai.dart';
import '../core/amounts.dart';
import '../core/archive.dart';
import '../core/assistant.dart';
import '../core/backup_plan.dart';
import '../core/learner.dart';
import '../core/dates.dart';
import '../core/drive_learning.dart';
import '../core/extract.dart' show detectIssuer;
import '../core/formats.dart';
import '../core/import_hint.dart';
import '../core/mail_rules.dart';
import '../core/matching.dart';
import '../core/meaning.dart';
import '../core/models.dart';
import '../core/organize.dart';
import '../core/payments.dart';
import '../core/people.dart';
import '../core/starter.dart';
import '../core/search.dart';
import '../core/sync_merge.dart';
import '../core/text_utils.dart';
import '../core/workflows.dart';
import '../services/ai_assistant.dart';
import '../services/backup_service.dart';
import '../services/drive_sync.dart';
import '../services/import_queue.dart';
import '../services/ingest.dart';
import '../services/mail_import.dart';
import '../services/meaning_service.dart';
import '../services/originals.dart';
import '../services/share_receiver.dart';
import '../services/storage.dart';

/// Esito dell'importazione di un singolo file.
class IngestResult {
  IngestResult(this.message, {this.doc, this.ok = true});
  final String message;
  final Document? doc;

  /// Importato o saltato come duplicato (falso = errore).
  final bool ok;
}

/// Stato dell'app: archivio, impostazioni e operazioni.
class AppState extends ChangeNotifier {
  late final Storage storage;
  late Archive archive;
  late Settings settings;
  late MailConfig mail;
  late final Ingestor ingestor;
  late final DriveSync drive;
  late final MailImporter mailImporter;

  /// Apprendimento per esempi, dai documenti
  /// già esaminati. Null finché non ci sono dati.
  Learner? classifier;
  bool training = false;
  Timer? _trainTimer;
  String? _trainedSignature;
  final SearchIndex searchIndex = SearchIndex();

  /// File (nomi interni) già su Google Drive.
  Set<String> onDrive = <String>{};

  /// Il documento è tutto su Drive (null se Drive non è collegato).
  bool? isOnDrive(Document d) => settings.driveEnabled ? onDrive.contains(d.primaryFile) : null;

  /// Modello linguistico sul telefono (facoltativo).
  final AiAssistant ai = AiAssistant();

  /// Rete neurale della somiglianza per significato (facoltativa) e i
  /// vettori dei documenti, che restano sul telefono.
  final MeaningService meaningNet = MeaningService();
  MeaningStore meanings = MeaningStore();

  /// Calcolo dei vettori dei documenti già in archivio: fatti / totale.
  (int, int)? indexing;
  Timer? _meaningSaveTimer;

  /// Importazione dalla cartella "Da importare" su Drive.
  bool importing = false;
  bool _stopImport = false;

  /// Il modello da usare all'importazione, se attivato e scaricato.
  AiModelOption? get aiModel => settings.aiEnabled ? aiModelById(settings.aiModel) : null;

  bool ready = false;

  /// Messaggio dell'operazione in corso (importazione), o null.
  String? busy;
  bool syncing = false;
  String? syncStatus;
  bool checkingMail = false;

  /// Esito dell'ultima importazione da "Condividi" (la home lo mostra).
  final ValueNotifier<List<String>?> shareResults = ValueNotifier(null);

  Timer? _saveTimer;
  Timer? _syncTimer;
  bool _syncAgain = false;

  Future<void> init() async {
    storage = await Storage.open();
    archive = await storage.loadArchive();
    settings = await storage.loadSettings();
    mail = await storage.loadMail();
    onDrive = await storage.loadOnDrive();
    meanings = await storage.loadMeanings();
    driveFolders = await storage.loadDriveFolders();
    // Passaggio a "prima la persona": i file si spostano alla prossima
    // sincronizzazione, poi il riordino toglie le vecchie cartelle vuote.
    if (!settings.personFirst) {
      settings
        ..personFirst = true
        ..lastRepair = null;
      await storage.saveSettings(settings);
    }
    ingestor = Ingestor(storage);
    drive = DriveSync(storage);
    mailImporter = MailImporter(ingestor);
    Session.user = settings.driveEnabled ? settings.driveAccount : null;
    // Chi arriva da una versione precedente senza categorie le riceve subito.
    // e le regole predefinite non modificate si aggiornano.
    if (archive.activeTypes.isEmpty || archive.types.keys.any((k) => k.startsWith('st-'))) {
      addStarterEntities(archive);
      ensurePeopleEntities(archive);
      migrateLearnedPaths(archive);
      for (final d in fixPersonTypes(archive)) {
        if (d.typeId == null) {
          applyMatches(archive, d);
          applyKindCategory(archive, d);
        }
      }
      await storage.saveArchive(archive);
    }
    // Importo dei documenti già in archivio (una volta, senza toccarli: non
    // serve ricaricarli su Drive, ogni telefono lo legge da sé).
    var amounts = 0;
    for (final d in archive.activeDocuments) {
      if (d.amount == null && !d.amountEdited && fillAmount(d)) amounts++;
    }
    if (fixPersonInPaths(archive) > 0) amounts++;
    // Versioni dal 5 novembre: un documento ancora da sistemare poteva finire
    // nel cestino perché l'app toglieva da Drive una cartella che credeva
    // vuota. Quelli finiti lì così (e non ancora esaminati) tornano al loro posto.
    if (!settings.restoredAutoTrash) {
      final inbox = archive.inboxTags.map((t) => t.id).toSet();
      final since = DateTime(2026, 11, 5).millisecondsSinceEpoch;
      for (final d in archive.documents.values) {
        if (d.deleted || !d.inTrash || (d.trashedAt ?? 0) < since || !d.tagIds.any(inbox.contains)) continue;
        if (d.history.isEmpty || !d.history.last.text.contains('cancellato su Google Drive')) continue;
        d
          ..inTrash = false
          ..trashedAt = null
          ..log('Recuperato dal cestino: ci era finito per errore')
          ..touch();
        amounts++;
      }
      settings.restoredAutoTrash = true;
      await storage.saveSettings(settings);
    }
    if (retireEmptyLearnedPaths(archive) > 0) amounts++;
    if (amounts > 0) await storage.saveArchive(archive);
    await storage.clearTmp(all: true);
    await storage.freshBackupDir();
    // Quando l'app va in secondo piano Android può chiuderla in ogni momento:
    // le modifiche in attesa si salvano subito.
    AppLifecycleListener(onHide: _flush);
    ready = true;
    notifyListeners();
    unawaited(_startup());
  }

  /// Firma di ciò che il classificatore impara: se non cambia, non si
  /// ricalcola.
  String _trainingSignature() {
    final inbox = archive.inboxTags.map((t) => t.id).toSet();
    final b = StringBuffer();
    for (final d in archive.activeDocuments) {
      if (d.tagIds.any(inbox.contains)) continue;
      b
        ..write(d.id)
        ..write(d.correspondentId)
        ..write(d.typeId)
        ..write(d.storagePathId)
        ..write((d.tagIds.toList()..sort()).join(','))
        ..write(d.content.length)
        ..write(meanings.has(d) ? 'm' : '');
    }
    for (final m in <Matchable>[
      ...archive.activeTags,
      ...archive.activeCorrespondents,
      ...archive.activeTypes,
      ...archive.activeStoragePaths,
    ]) {
      if (m.algorithm == MatchAlgorithm.auto) b.write(m.id);
    }
    return b.toString().hashCode.toString();
  }

  /// Riaddestra il classificatore in un processo separato.
  Future<void> retrain({bool force = false}) async {
    // Già in corso (es. all'avvio, quando arriva un file condiviso): si
    // aspetta che finisca. Senza, il documento verrebbe classificato come se
    // l'app non avesse imparato nulla.
    while (_trainRun != null) {
      await _trainRun;
    }
    final sig = _trainingSignature();
    if (!force && sig == _trainedSignature) return;
    final run = _train(sig);
    _trainRun = run;
    try {
      await run;
    } finally {
      _trainRun = null;
    }
  }

  Future<void>? _trainRun;

  Future<void> _train(String sig) async {
    training = true;
    notifyListeners();
    try {
      final json = archive.toJson();
      final vectors = settings.meaningEnabled ? meanings.current(archive.activeDocuments) : <String, Float32List>{};
      classifier = await Isolate.run(() => Learner.train(Archive.fromJson(json), meanings: vectors));
      _trainedSignature = sig;
    } catch (_) {
      // Senza classificatore valgono comunque le regole.
    } finally {
      training = false;
      notifyListeners();
    }
  }

  void _scheduleTraining() {
    _trainTimer?.cancel();
    _trainTimer = Timer(const Duration(seconds: 20), () => retrain());
  }

  Future<void> _startup() async {
    unawaited(retrain());
    // Documenti rimasti in coda l'ultima volta (app chiusa a metà).
    await storage.queue.load();
    if (storage.queue.next != null) {
      unawaited(processQueue().then((m) {
        if (m.isNotEmpty) shareResults.value = m;
      }));
    }
    if (settings.meaningEnabled) {
      // I documenti arrivati da altri telefoni (o da Drive) non hanno ancora
      // il vettore: si calcola con calma dopo l'avvio.
      Timer(const Duration(seconds: 30), () => unawaited(indexMeanings()));
    }
    if (settings.driveEnabled && settings.autoSync) {
      await syncNow(silent: true);
    }
    if (mail.checkOnOpen && mail.rules.any((r) => r.enabled) && !readOnly) {
      await checkMail(silent: true);
    }
    if (settings.driveEnabled && settings.autoImport && !readOnly) {
      final msg = await importDriveInbox();
      if (!msg.contains('vuota')) shareResults.value = [msg];
    }
  }

  /// Archivio condiviso in sola lettura: niente modifiche.
  bool get readOnly =>
      settings.driveEnabled && settings.driveShared && !settings.driveCanEdit;

  /// Cartella Drive da usare (null = la mia, da trovare o creare).
  String? get _folder => settings.driveFolderId;

  // Cartelle su Drive di ogni documento, calcolate una volta sola finché
  // l'archivio non cambia: l'archivio e la scelta cartella le leggono a ogni
  // ridisegno e ricalcolarle per tutti i documenti rallenta l'app.
  final Map<String, List<String>> _folderCache = {};
  Archive? _folderCacheOf;

  /// Cartelle su Drive del documento (come [drivePath], ma in cache).
  List<String> foldersOf(Document d) {
    if (!identical(_folderCacheOf, archive)) {
      _folderCache.clear();
      _folderCacheOf = archive;
    }
    return _folderCache[d.id] ??= drivePath(archive, d).$1;
  }

  @override
  void notifyListeners() {
    _folderCache.clear();
    super.notifyListeners();
  }

  /// Da chiamare dopo ogni modifica: salva e (se attivo) sincronizza.
  void changed({bool entities = false, bool sync = true}) {
    if (entities) searchIndex.clear();
    _scheduleTraining();
    notifyListeners();
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 400), () {
      storage.saveArchive(archive);
    });
    if (sync && settings.driveEnabled && settings.autoSync) {
      _syncTimer?.cancel();
      _syncTimer = Timer(const Duration(seconds: 8), () => syncNow(silent: true));
    }
  }

  void _flush() {
    if (_saveTimer?.isActive ?? false) {
      _saveTimer!.cancel();
      unawaited(storage.saveArchive(archive));
    }
    if (_meaningSaveTimer?.isActive ?? false) {
      _meaningSaveTimer!.cancel();
      unawaited(storage.saveMeanings(meanings));
    }
  }

  @override
  void dispose() {
    for (final t in [_saveTimer, _syncTimer, _trainTimer, _meaningSaveTimer]) {
      t?.cancel();
    }
    super.dispose();
  }

  void _saveMeaningsSoon() {
    _meaningSaveTimer?.cancel();
    _meaningSaveTimer = Timer(const Duration(seconds: 2), () => storage.saveMeanings(meanings));
  }

  /// Scarica la rete della somiglianza e calcola i vettori dei documenti.
  Future<void> enableMeaning() async {
    await meaningNet.install();
    settings.meaningEnabled = true;
    await saveSettings();
    await indexMeanings();
  }

  /// Toglie la rete e i vettori: si torna alla somiglianza a parole.
  Future<void> disableMeaning() async {
    settings.meaningEnabled = false;
    await saveSettings();
    await meaningNet.uninstall();
    meanings.clear();
    await storage.saveMeanings(meanings);
    await retrain(force: true);
  }

  /// Calcola i vettori mancanti dei documenti in archivio.
  Future<void> indexMeanings() async {
    if (indexing != null || !settings.meaningEnabled) return;
    final todo = archive.activeDocuments.where((d) => d.content.trim().length >= 20 && !meanings.has(d)).toList();
    meanings.retain(archive.documents.keys.toSet());
    if (todo.isEmpty) return;
    indexing = (0, todo.length);
    notifyListeners();
    var done = 0;
    try {
      for (final d in todo) {
        if (!settings.meaningEnabled) break;
        final v = await meaningNet.embed(meaningText(d));
        if (v == null && meaningNet.error != null && done == 0) break;
        if (v != null) meanings.put(d, v);
        done++;
        if (done % 10 == 0 || done == todo.length) {
          indexing = (done, todo.length);
          notifyListeners();
        }
        if (done % 100 == 0) await storage.saveMeanings(meanings);
      }
    } finally {
      await storage.saveMeanings(meanings);
      await meaningNet.release();
      indexing = null;
      notifyListeners();
    }
    await retrain(force: true);
  }

  Future<void> saveSettings() async {
    await storage.saveSettings(settings);
    notifyListeners();
  }

  Future<void> saveMail() async {
    await storage.saveMail(mail);
    notifyListeners();
  }

  // ---------------------------------------------------------------------
  // Importazione

  /// Scansiona un documento con la fotocamera.
  Future<List<String>> scanDocument({bool toPay = false}) async {
    // Se Android chiude l'app mentre lo scanner è aperto, la foto la salva il
    // codice nativo e torna da [importScans].
    await ShareReceiver.scanStarting(toPay: toPay);
    final input = await ingestor.scan();
    if (input == null) return const [];
    // La foto non ha un originale: prima di leggerla (OCR, AI: anche un
    // minuto) va al sicuro nella coda.
    await storage.queue.add(
      path: input.pdfPath,
      name: input.originalName,
      source: DocSource.scan.name,
      images: input.ocrImages,
      toPay: toPay,
    );
    return processQueue();
  }

  /// Foto fatte mentre Android aveva chiuso l'app: si riprendono qui.
  Future<void> importScans(List<RescuedScan> scans) async {
    for (final s in scans) {
      await storage.queue.add(
        path: s.path,
        name: Ingestor.scanName(s.taken),
        source: DocSource.scan.name,
        images: s.images,
        toPay: s.toPay,
      );
    }
    _processInBackground();
  }

  /// Legge la coda senza far aspettare chi ha consegnato i file.
  void _processInBackground() {
    unawaited(processQueue().then((m) {
      if (m.isNotEmpty) shareResults.value = m;
      if (settings.driveEnabled && !readOnly) unawaited(syncNow(silent: true));
    }));
  }

  /// Importa PDF o immagini dal telefono (anche da Drive o altre app).
  Future<List<String>> importFiles() async {
    // Selettore di Android: si tiene il permesso sull'originale, così dopo
    // l'archiviazione lo si può eliminare (se attivato).
    final native = await Originals.pick();
    if (native != null) {
      if (native.isEmpty) return const [];
      return _importCopies(native, source: DocSource.file);
    }
    final files = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: pickerExtensions,
    );
    if (files.isEmpty) return const [];
    final copies = <(String, String, String?)>[];
    final errors = <String>[];
    busy = 'Preparazione…';
    notifyListeners();
    for (final f in files) {
      try {
        final tmp = storage.tmpPath('${newId()}${p.extension(f.name)}');
        await File(tmp).writeAsBytes(await f.readAsBytes(), flush: true);
        copies.add((tmp, f.name, null));
      } catch (e) {
        errors.add('${f.name}: $e');
      }
    }
    busy = null;
    return [...errors, ...await _importCopies(copies, source: DocSource.file)];
  }

  /// Prepara un file di qualsiasi formato supportato: PDF e immagini sul
  /// telefono; Word, Excel, PowerPoint e simili convertiti in PDF da Google
  /// Drive; email (.eml) col testo in PDF e gli allegati come documenti.
  Future<List<StagedInput>> _stage(
    String name,
    Uint8List? bytes, {
    DocSource source = DocSource.file,
    InboxFile? remote,
  }) async {
    switch (fileKind(name, mimeType: remote?.mimeType)) {
      case FileKind.office:
        if (!settings.driveEnabled) {
          throw Exception('Word, Excel e PowerPoint vengono convertiti in PDF da Google Drive: '
              'collega Drive dalle Impostazioni');
        }
        final pdf = await drive.convertToPdf(
          name: name,
          fileId: remote?.id,
          mimeType: remote?.mimeType,
          bytes: bytes,
          folderId: _folder,
        );
        final original = isGoogleNative(remote?.mimeType) ? '$name.pdf' : name;
        return [await ingestor.stagePdfBytes(pdf, original, source: source)];
      case FileKind.mail:
        final msg = MimeMessage.parseFromData(bytes!);
        final info = MailImporter.infoOf(msg);
        final out = <StagedInput>[
          await ingestor.textToPdf(
            name: name,
            title: info.subject,
            header: [
              ('Da', info.fromName.isEmpty ? info.from : '${info.fromName} <${info.from}>'),
              if (info.to.isNotEmpty) ('A', info.to),
              if (info.date != null) ('Data', info.date!.toLocal().toString().substring(0, 16)),
            ],
            body: info.body,
            source: source,
          ),
        ];
        final seen = <String>{};
        for (final ci in msg.findContentInfo(disposition: ContentDisposition.attachment)) {
          final fname = ci.fileName;
          if (fname == null || !seen.add(ci.fetchId) || !importableFile(fname)) continue;
          final data = msg.getPart(ci.fetchId)?.decodeContentBinary();
          if (data == null || data.isEmpty) continue;
          try {
            out.addAll(await _stage(fname, data, source: source));
          } catch (_) {
            // Un allegato illeggibile non blocca l'email.
          }
        }
        return out;
      case FileKind.unsupported:
        throw Exception('formato non supportato');
      default:
        return [await ingestor.stageFile(name, bytes!, source: source)];
    }
  }

  /// Divide con i codici a barre (se attivo) e importa ogni parte.
  Future<List<IngestResult>> _ingestSplitting(
    StagedInput input, {
    String prefix = '',
    MailItem? mailItem,
    List<String>? folders,
    bool resumed = false,
  }) async {
    final c = archive.config;
    var parts = <(StagedInput, int?)>[(input, null)];
    try {
      parts = await ingestor.splitByBarcodes(
        input,
        split: c.barcodeSplit,
        separator: c.separatorBarcode,
        readAsn: c.asnBarcode,
        asnPrefix: c.asnPrefix,
        status: (s) {
          busy = '$prefix$s';
          notifyListeners();
        },
      );
    } catch (_) {
      // Senza codici a barre si importa il file intero.
    }
    final out = <IngestResult>[];
    for (final (part, asn) in parts) {
      out.add(await _ingestOne(part, prefix: prefix, mailItem: mailItem, asn: asn, folders: folders, resumed: resumed));
    }
    return out;
  }

  /// Importa i file preparati. Con [light] si salvano e basta (niente OCR né
  /// AI): serve quando la lettura completa non riesce.
  Future<List<IngestResult>> _ingestAll(
    List<StagedInput> inputs, {
    bool light = false,
    bool resumed = false,
  }) async {
    final results = <IngestResult>[];
    // Prima di classificare, il classificatore deve conoscere le ultime correzioni.
    busy = 'Preparazione…';
    notifyListeners();
    if (!light) await retrain();
    try {
      for (var i = 0; i < inputs.length; i++) {
        final prefix = inputs.length > 1 ? '(${i + 1}/${inputs.length}) ' : '';
        if (light) {
          results.add(await _ingestOne(inputs[i], prefix: prefix, light: true, resumed: resumed));
        } else {
          results.addAll(await _ingestSplitting(inputs[i], prefix: prefix, resumed: resumed));
        }
      }
    } finally {
      busy = null;
      notifyListeners();
      unawaited(storage.clearTmp());
      unawaited(_exclusive(ai.release));
    }
    return results;
  }

  /// Un documento alla volta: coda, posta e "Da importare" possono partire
  /// insieme, ma l'AI e il classificatore sono uno solo.
  Future<void> _turn = Future.value();
  Future<T> _exclusive<T>(Future<T> Function() f) {
    final r = _turn.then((_) => f());
    _turn = r.then((_) {}, onError: (_) {});
    return r;
  }

  Future<IngestResult> _ingestOne(
    StagedInput input, {
    String prefix = '',
    MailItem? mailItem,
    int? asn,
    bool checkDuplicates = true,
    List<String>? folders,
    bool light = false,
    bool resumed = false,
  }) =>
      _exclusive(() => _ingestNow(input,
          prefix: prefix,
          mailItem: mailItem,
          asn: asn,
          checkDuplicates: checkDuplicates,
          folders: folders,
          light: light,
          resumed: resumed));

  Future<IngestResult> _ingestNow(
    StagedInput input, {
    String prefix = '',
    MailItem? mailItem,
    int? asn,
    bool checkDuplicates = true,
    List<String>? folders,
    bool light = false,
    bool resumed = false,
  }) async {
    busy = '$prefix${input.originalName}: analisi…';
    notifyListeners();
    try {
      final analysis = await ingestor.analyze(
        input,
        ocr: settings.ocrEnabled && !light,
        status: (s) {
          busy = '$prefix$s';
          notifyListeners();
        },
      );
      final doc = analysis.doc;
      final dup = archive.duplicateOf(doc.checksum);
      // Un file ripreso dopo una chiusura può essere già in archivio: mai due volte.
      if (checkDuplicates && dup != null && (settings.skipDuplicates || resumed)) {
        return IngestResult('${input.originalName}: già presente come "${dup.title}"');
      }
      AiResult? aiResult;
      final model = aiModel;
      if (!light && model != null && doc.content.trim().length >= 20 && !_sureWithoutAi(doc)) {
        busy = '$prefix${input.originalName}: l\'AI sta leggendo il documento…';
        notifyListeners();
        aiResult = await ai.analyze(model, buildAiPrompt(archive, doc));
      }
      Float32List? meaning;
      if (!light && settings.meaningEnabled && doc.content.trim().length >= 20) {
        meaning = await meaningNet.embed(meaningText(doc));
        if (meaning != null) {
          meanings.put(doc, meaning);
          _saveMeaningsSoon();
        }
      }
      _prepare(doc, mailItem: mailItem, asn: asn, ai: aiResult, folders: folders, meaning: meaning);
      if (light) doc.log('Salvato senza leggere il testo (la lettura non riusciva)');
      if (analysis.ocrPages.isNotEmpty && settings.makeArchive) {
        busy = '${prefix}Creazione della versione PDF/A…';
        notifyListeners();
      }
      await ingestor.commit(input, analysis, makeArchive: settings.makeArchive);
      archive.documents[doc.id] = doc;
      changed(entities: true);
      final type = archive.type(doc.typeId)?.name;
      return IngestResult(
        'Archiviato: ${doc.title}${type == null ? '' : ' → $type/${doc.created.year}'}',
        doc: doc,
      );
    } catch (e) {
      return IngestResult('${input.originalName}: errore ($e)', ok: false);
    }
  }

  /// Se nessuna regola ha scelto il corrispondente, prova a riconoscere
  /// l'ente o l'azienda dal testo (banche, gestori, enti pubblici…).
  void _guessCorrespondent(Document doc) {
    if (archive.correspondent(doc.correspondentId) != null) return;
    final issuer = detectIssuer(doc.content);
    if (issuer != null) doc.correspondentId = correspondentNamed(issuer).id;
  }

  /// Corrispondente con questo nome (senza maiuscole/accenti), o uno nuovo.
  NamedEntity correspondentNamed(String name) {
    final n = normalize(name.trim());
    for (final c in archive.activeCorrespondents) {
      if (normalize(c.name) == n) return c;
    }
    final c = NamedEntity(name: name.trim(), algorithm: MatchAlgorithm.auto);
    archive.correspondents[c.id] = c;
    return c;
  }

  /// Si può archiviare senza chiedere: categoria e mittente imparati con
  /// sicurezza e coincidenti con quelli scelti, persona trovata (se servono
  /// persone), nessun dubbio sulla cartella.
  bool _sureToFile(Document doc, Float32List? meaning) {
    final c = classifier;
    if (c == null || c.trainedOn < Learner.minTraining) return false;
    if (doc.suggestedPathId != null || doc.typeId == null) return false;
    final text = matchText(doc);
    final type = c.type(text, meaning: meaning);
    if (type == null || type.confidence < 0.65 || type.label != doc.typeId) return false;
    final sender = c.correspondent(text);
    if (sender == null || sender.confidence < 0.6 || sender.label != doc.correspondentId) return false;
    final shared = archive.config.sharedTypeIds.contains(doc.typeId);
    if (archive.config.people.isNotEmpty && !shared && (doc.customFields[personFieldId] ?? '').isEmpty) return false;
    return true;
  }

  /// I documenti che hai già sistemato bastano a decidere (categoria,
  /// mittente e persona sicuri): l'AI non serve, e si risparmiano secondi.
  bool _sureWithoutAi(Document doc) {
    final c = classifier;
    if (c == null || c.trainedOn < Learner.minTraining) return false;
    final text = matchText(doc);
    final type = c.type(text);
    final sender = c.correspondent(text);
    if (type == null || type.confidence < 0.65 || sender == null || sender.confidence < 0.65) return false;
    if (archive.config.people.isNotEmpty &&
        detectPerson(archive.config.people, doc.content) == null &&
        personFromTaxCode(archive, doc) == null) {
      return false;
    }
    return true;
  }

  void _prepare(Document doc, {MailItem? mailItem, int? asn, AiResult? ai, List<String>? folders, Float32List? meaning}) {
    if (doc.source == DocSource.scan) {
      doc.title = suggestTitle(doc.content) ?? doc.originalName;
    }
    final date = detectDate(doc.content);
    if (date != null) doc.created = date;
    // Anche i file di "Da importare" si esaminano come gli altri: le cartelle
    // in cui stavano (es. l'ordine di Dropbox) non contano, vale l'ordine
    // dell'archivio di adesso.
    for (final t in archive.inboxTags) {
      doc.tagIds.add(t.id);
    }
    if (mailItem != null) {
      final rule = mailItem.rule;
      if (rule.title == MailTitle.subject || mailItem.attachmentName == null) {
        doc.title = mailItem.info.subject;
      }
      if (mailItem.info.date != null && date == null) doc.created = mailItem.info.date!;
      for (final t in rule.tagIds) {
        if (archive.tag(t) != null) doc.tagIds.add(t);
      }
      if (rule.typeId != null && archive.type(rule.typeId) != null) doc.typeId = rule.typeId;
      switch (rule.correspondent) {
        case MailCorrespondent.none:
          break;
        case MailCorrespondent.sender:
          doc.correspondentId = correspondentNamed(senderName(mailItem.info)).id;
        case MailCorrespondent.fixed:
          if (archive.correspondent(rule.correspondentId) != null) {
            doc.correspondentId = rule.correspondentId;
          }
      }
      doc.notes.add(Note(
        text: 'Da email: "${mailItem.info.subject}" di '
            '${mailItem.info.fromName.isEmpty ? mailItem.info.from : mailItem.info.fromName}',
      ));
    }
    applyMatches(archive, doc, classifier: classifier, meaning: meaning);
    // Se i documenti che hai già sistemato dicono chiaramente la categoria
    // (es. gli scontrini della farmacia nella tua "730"), quella resta: né
    // il tipo di documento riconosciuto né l'AI la cambiano.
    final learned = classifier?.type(matchText(doc), meaning: meaning);
    final trustLearned = learned != null && learned.confidence >= 0.45 && doc.typeId == learned.label;
    if (!trustLearned) applyKindCategory(archive, doc);
    _guessCorrespondent(doc);
    if (ai != null) {
      applyAiResult(archive, doc, ai,
          retitle: false,
          keepType: trustLearned,
          // Nuove categorie dall'AI solo all'inizio, quando l'archivio non ha
          // ancora abbastanza esempi: poi si usano le tue.
          newCategories: (classifier?.trainedOn ?? 0) < Learner.minTraining,
          useTags: (classifier?.trainedOn ?? 0) < Learner.minTraining);
    }
    fillAmount(doc, ai: ai?.amount);
    final title = autoTitle(archive, doc);
    if (title != null) doc.title = title;
    if (ai?.title != null && aiMayRetitle(archive, doc)) {
      doc.title = completeTitle(archive, doc, ai!.title!, correct: true);
    }
    applyPeople(archive, doc, aiPerson: ai?.person, aiSpecialty: ai?.specialty, aiHealthKind: ai?.healthKind);
    applySubfolder(archive, doc,
        ask: !settings.neverAsk,
        aiHint: ai?.subfolder,
        meaning: meaning,
        meaningOf: settings.meaningEnabled ? meanings.of : null);
    dropUnfitPath(archive, doc);
    if (asn != null) {
      doc.asn = asn;
    } else if (settings.autoAsn) {
      doc.asn = archive.nextAsn();
    }
    // Sicura di tutto grazie ai tuoi documenti: niente "ok" finale.
    var autoFiled = false;
    if (settings.autoFile && _sureToFile(doc, meaning)) {
      doc.tagIds.removeAll(archive.inboxTags.map((t) => t.id));
      autoFiled = true;
    }
    final flows = applyWorkflows(archive, doc, WorkflowTrigger.added, source: doc.source);
    doc.log('Aggiunto (${folders != null ? 'cartella "$inboxFolderName"${folders.isEmpty ? '' : ' / ${folders.join(' / ')}'}' : doc.source.label})'
        '${ai != null ? ', letto dall\'AI' : ''}'
        '${autoFiled ? ', archiviato da solo (come i documenti simili)' : ''}'
        '${flows.isEmpty ? '' : ', flussi: ${flows.join(', ')}'}');
    doc.touch();
  }

  /// Rilegge il testo del documento con l'OCR e rifà la versione archiviata.
  Future<void> reprocess(Document d, {bool updateText = true}) async {
    final f = await ensureFile(d);
    if (f == null) throw Exception('File non disponibile');
    busy = 'Lettura del testo…';
    notifyListeners();
    try {
      final pages = await ingestor.ocrPdf(f.path, progress: (i, n) {
        busy = 'Lettura del testo: pagina $i di $n';
        notifyListeners();
      });
      if (updateText) {
        d.content = Ingestor.joinText(pages);
        d.log('Testo riletto con l\'OCR');
      }
      if (settings.makeArchive || !updateText) {
        busy = 'Creazione della versione PDF/A…';
        notifyListeners();
        await ingestor.saveArchive(d, pages);
        d.log('Versione PDF/A creata');
      }
      d.touch();
      changed();
    } finally {
      busy = null;
      notifyListeners();
      unawaited(storage.clearTmp());
    }
  }

  // ---------------------------------------------------------------------
  // Posta

  Future<String> checkMail({bool silent = false}) async {
    if (checkingMail) return 'Controllo della posta già in corso';
    if (readOnly) return 'Archivio in sola lettura';
    checkingMail = true;
    notifyListeners();
    var added = 0;
    try {
      final log = await mailImporter.run(
        mail,
        (item) async {
          final r = await _ingestOne(item.input, mailItem: item);
          if (r.doc != null) {
            added++;
            // Salvato prima di segnare l'email come importata.
            await storage.saveArchive(archive);
          }
          return r.ok;
        },
        onProcessed: () => storage.saveMail(mail),
        status: (s) {
          busy = s;
          notifyListeners();
        },
      );
      final summary = added == 0
          ? 'Nessun nuovo documento dalla posta'
          : 'Dalla posta: $added nuovi documenti';
      mail
        ..lastCheck = nowMs()
        ..lastResult = [summary, ...log].join('\n');
      await storage.saveMail(mail);
      return summary;
    } catch (e) {
      mail.lastResult = 'Errore: $e';
      await storage.saveMail(mail);
      if (silent) return 'Errore: $e';
      rethrow;
    } finally {
      checkingMail = false;
      busy = null;
      notifyListeners();
      unawaited(storage.clearTmp());
    }
  }

  // ---------------------------------------------------------------------
  // Documenti

  File fileOf(Document d) => storage.docFile(d.fileName);
  File? archiveFileOf(Document d) => d.hasArchive ? storage.docFile(d.archiveFileName) : null;
  File thumbOf(Document d) => storage.thumbFile(d.id);

  Future<File?> _ensure(String name, {String? thumbFor}) async {
    final f = storage.docFile(name);
    if (await f.exists()) {
      // Aperto ora: resta sul telefono ancora qualche giorno.
      try {
        await f.setLastModified(DateTime.now());
      } catch (_) {}
      return f;
    }
    if (!settings.driveEnabled) return null;
    final ok = await drive.fetchFile(name, folderId: _folder);
    if (!ok) return null;
    if (thumbFor != null) {
      try {
        await ingestor.makeThumbnail(f.path, thumbFor);
      } catch (_) {}
    }
    notifyListeners();
    return f;
  }

  /// Il PDF del documento: l'originale se è sul telefono, altrimenti quello
  /// su Drive (la versione PDF/A, se c'è), scaricato.
  /// Le cartelle che esistono su Drive (anche vuote o create a mano lì):
  /// l'archivio e la scelta della cartella le mostrano tutte.
  List<List<String>> driveFolders = const [];

  Future<void> _refreshDriveFolders() async {
    try {
      // Prima si riprova a togliere le cartelle eliminate nell'app.
      for (final key in [...settings.pendingFolderDeletes]) {
        try {
          if (await drive.trashFolderIfEmpty(folderId: _folder, path: key.split('/'), attempts: 1)) {
            settings.pendingFolderDeletes.remove(key);
          }
        } catch (_) {}
      }
      await saveSettings();
      final hidden = [for (final k in settings.pendingFolderDeletes) k.split('/')];
      driveFolders = [
        for (final f in await drive.listFolderTree(folderId: _folder))
          if (!hidden.any((h) => _under(f, h))) f,
      ];
      await storage.saveDriveFolders(driveFolders);
      notifyListeners();
    } catch (_) {
      // Si riprova alla prossima sincronizzazione.
    }
  }

  /// File aperti di recente (si tengono un giorno, per non riscaricarli).
  final Map<String, DateTime> _opened = {};

  Future<File?> ensureFile(Document d) async {
    _opened[d.fileName] = DateTime.now();
    _opened[d.primaryFile] = DateTime.now();
    final local = storage.docFile(d.fileName);
    if (await local.exists()) return _ensure(d.fileName, thumbFor: d.id);
    return _ensure(d.primaryFile, thumbFor: d.id);
  }

  /// La versione archiviata (PDF/A), se esiste.
  Future<File?> ensureArchive(Document d) async {
    if (!d.hasArchive) return null;
    _opened[d.archiveFileName] = DateTime.now();
    return _ensure(d.archiveFileName);
  }

  /// Importo scritto a mano (null = nessun importo).
  void setAmount(Document d, double? v) {
    final before = d.toJson();
    d
      ..amount = v
      ..amountEdited = true;
    logChanges(archive, before, d, via: 'Importo scritto a mano');
    saveDocument(d);
  }

  void saveDocument(Document d) {
    d.touch();
    changed();
  }

  /// Fine della modifica di un documento: registra la cronologia ed esegue
  /// i flussi "modificato".
  void documentEdited(Document d, Map<String, dynamic> before) {
    // Cambiata la categoria o la persona nell'app: la cartella scelta a mano
    // non vale più, il documento va nella cartella della nuova categoria.
    if (before['type'] != d.typeId || (before['cf'] as Map?)?['cf-persona'] != d.customFields['cf-persona']) {
      d.pinnedFolder = null;
    }
    if (logChanges(archive, before, d)) d.userEdited = true;
    _runUpdatedFlows(d);
    changed();
  }

  void _runUpdatedFlows(Document d) {
    final snap = d.toJson();
    final flows = applyWorkflows(archive, d, WorkflowTrigger.updated);
    if (flows.isNotEmpty) logChanges(archive, snap, d, via: 'Flusso ${flows.join(', ')}');
  }

  /// Esegue una modifica su più documenti, con cronologia e flussi.
  void _bulk(Iterable<Document> docs, void Function(Document) change) {
    for (final d in docs) {
      final before = d.toJson();
      change(d);
      if (logChanges(archive, before, d)) {
        d.userEdited = true;
        d.touch();
        _runUpdatedFlows(d);
      }
    }
    changed();
  }

  void moveToTrash(Iterable<Document> docs) {
    for (final d in docs) {
      d
        ..inTrash = true
        ..trashedAt = nowMs()
        ..log('Spostato nel cestino')
        ..touch();
    }
    changed();
  }

  /// I documenti che stanno nella cartella [path] (anche nelle sottocartelle).
  List<Document> docsInFolder(List<String> path) => [
        for (final d in archive.activeDocuments)
          if (_under(foldersOf(d), path)) d,
      ];

  static bool _under(List<String> f, List<String> path) {
    if (f.length < path.length) return false;
    for (var i = 0; i < path.length; i++) {
      if (folderKey(f[i]) != folderKey(path[i])) return false;
    }
    return true;
  }

  /// Sposta tutta la cartella [from] dentro [to] (le sottocartelle restano
  /// com'erano dentro). Vale come correzione: l'app impara. Poi la cartella
  /// vecchia, se resta vuota, va nel cestino di Drive.
  Future<int> moveFolder(List<String> from, String to) async {
    var n = 0;
    for (final d in docsInFolder(from)) {
      final rest = drivePath(archive, d).$1.sublist(from.length);
      if (setFolder(d, [to, from.last, ...rest].join('/')).isNotEmpty) n++;
    }
    _hideFolder(from);
    await _dropDriveFolder(from);
    return n;
  }

  /// Elimina la cartella: i suoi documenti vanno nel cestino dell'app
  /// (recuperabili) e la cartella su Drive, rimasta vuota, nel cestino di Drive.
  /// Restituisce quanti documenti sono andati nel cestino e se la cartella
  /// è stata tolta anche da Drive (resta se contiene file non dell'archivio).
  Future<(int, bool)> deleteFolder(List<String> path) async {
    final docs = docsInFolder(path);
    moveToTrash(docs);
    _hideFolder(path);
    final removed = await _dropDriveFolder(path);
    return (docs.length, removed);
  }

  /// La cartella sparisce subito dall'app (anche prima che Drive aggiorni).
  void _hideFolder(List<String> path) {
    driveFolders = [
      for (final f in driveFolders)
        if (!_under(f, path)) f,
    ];
    notifyListeners();
  }

  /// Crea una cartella nell'archivio (anche vuota) e su Drive. Se c'è già
  /// una cartella uguale (a parte maiuscole/accenti) restituisce quella, così
  /// non nascono doppioni. Restituisce il percorso da aprire.
  Future<List<String>> createFolder(List<String> parent, String name) async {
    final n = name.trim().replaceAll('/', '-');
    if (n.isEmpty) return parent;
    final existing = <List<String>>[
      ...driveFolders,
      for (final d in archive.activeDocuments) foldersOf(d),
    ];
    for (final f in existing) {
      if (f.length > parent.length && _under(f, parent) && folderKey(f[parent.length]) == folderKey(n)) {
        return [...parent, f[parent.length]];
      }
    }
    final path = [...parent, n];
    settings.pendingFolderDeletes.removeWhere((k) => _under(path, k.split('/')));
    driveFolders = [...driveFolders, path];
    await storage.saveDriveFolders(driveFolders);
    notifyListeners();
    if (settings.driveEnabled && !readOnly) {
      try {
        await drive.createFolder(folderId: _folder, path: path);
      } catch (_) {
        // Si crea comunque alla prima sincronizzazione che ci mette un documento.
      }
      await saveSettings();
    }
    return path;
  }

  Future<bool> _dropDriveFolder(List<String> path) async {
    if (!settings.driveEnabled || readOnly) return false;
    try {
      // Prima i file si spostano (sincronizzazione), poi la cartella vuota si toglie.
      await syncNow(silent: true);
      while (syncing) {
        await Future<void>.delayed(const Duration(seconds: 1));
      }
      final ok = await drive.trashFolderIfEmpty(folderId: _folder, path: path);
      final key = path.join('/');
      if (!ok && !settings.pendingFolderDeletes.contains(key)) settings.pendingFolderDeletes.add(key);
      await saveSettings();
      await _refreshDriveFolders();
      return ok;
    } catch (_) {
      // Riprova il riordino settimanale.
      return false;
    }
  }

  void restore(Iterable<Document> docs) {
    for (final d in docs) {
      d
        ..inTrash = false
        ..trashedAt = null
        ..log('Ripristinato dal cestino')
        ..touch();
    }
    changed();
  }

  Future<void> deleteForever(Iterable<Document> docs) async {
    for (final d in docs.toList()) {
      for (final name in d.fileNames) {
        final f = storage.docFile(name);
        if (await f.exists()) await f.delete();
      }
      final t = thumbOf(d);
      if (await t.exists()) await t.delete();
      archive.purge(d);
    }
    changed();
  }

  void bulkAddTag(Iterable<Document> docs, String tagId) =>
      _bulk(docs, (d) => d.tagIds.add(tagId));

  void bulkRemoveTag(Iterable<Document> docs, String tagId) =>
      _bulk(docs, (d) => d.tagIds.remove(tagId));

  void bulkSetCorrespondent(Iterable<Document> docs, String? id) =>
      _bulk(docs, (d) => d.correspondentId = id);

  void bulkSetType(Iterable<Document> docs, String? id) => _bulk(docs, (d) => d.typeId = id);

  void bulkSetStoragePath(Iterable<Document> docs, String? id) =>
      _bulk(docs, (d) => d.storagePathId = id);

  /// Toglie i tag "inbox": il documento è stato esaminato.
  void markReviewed(Iterable<Document> docs) {
    final inbox = archive.inboxTags.map((t) => t.id).toSet();
    _bulk(docs, (d) => d.tagIds.removeAll(inbox));
  }

  /// Applica di nuovo le regole automatiche (e rifà il titolo automatico).
  /// Restituisce quanti documenti cambiano.
  int reapplyRules(Iterable<Document> docs, {bool overwrite = false, bool retitle = false}) {
    var n = 0;
    for (final d in docs) {
      final before = d.toJson();
      applyMatches(archive, d, overwrite: overwrite, classifier: classifier, meaning: meanings.of(d));
      applyKindCategory(archive, d);
      applyPeople(archive, d);
      applyLearnedFolder(archive, d);
      dropUnfitPath(archive, d);
      if (retitle) _guessCorrespondent(d);
      if (retitle) {
        final t = autoTitle(archive, d);
        if (t != null) d.title = t;
      }
      if (logChanges(archive, before, d, via: 'Regole automatiche')) {
        d.touch();
        n++;
      }
    }
    if (n > 0) changed();
    return n;
  }

  /// File in attesa nella cartella "Da importare" (la crea se manca).
  Future<List<InboxFile>> driveInbox() => drive.listInbox(folderId: _folder);

  void stopImport() {
    _stopImport = true;
    notifyListeners();
  }

  /// Importa tutti i file della cartella "Da importare" su Drive. Ogni file si
  /// legge, si rinomina e si mette nei percorsi dell'archivio come un file
  /// aggiunto dal telefono (le sue vecchie cartelle non contano); se l'app
  /// non è sicura lo chiede. I file importati vanno nel cestino di Drive.
  Future<String> importDriveInbox() async {
    if (!settings.driveEnabled) return 'Collega prima Google Drive';
    if (readOnly) return 'Archivio in sola lettura';
    if (importing || busy != null) return 'C\'è già un\'importazione in corso';
    importing = true;
    _stopImport = false;
    busy = 'Cerco i file in "$inboxFolderName"…';
    notifyListeners();
    var done = 0, dup = 0, failed = 0, skipped = 0, total = 0;
    try {
      await WakelockPlus.enable();
    } catch (_) {}
    try {
      final files = await drive.listInbox(folderId: _folder);
      total = files.length;
      if (files.isEmpty) return 'La cartella "$inboxFolderName" è vuota';
      await retrain();
      for (var i = 0; i < files.length && !_stopImport; i++) {
        final f = files[i];
        final prefix = '(${i + 1}/${files.length}) ';
        final kind = fileKind(f.name, mimeType: f.mimeType);
        if (kind == FileKind.unsupported) {
          skipped++;
          continue;
        }
        busy = '$prefix${f.name}: ${kind == FileKind.office ? 'conversione in PDF' : 'download'}…';
        notifyListeners();
        try {
          final bytes = kind == FileKind.office ? null : await drive.downloadInboxFile(f.id);
          final results = <IngestResult>[];
          for (final staged in await _stage(f.name, bytes, remote: f)) {
            results.addAll(await _ingestSplitting(staged, prefix: prefix, folders: f.folders));
          }
          if (results.every((r) => r.ok)) {
            // Salvato prima di togliere il file da Drive.
            await storage.saveArchive(archive);
            await drive.trashInboxFile(f.id);
            if (results.any((r) => r.doc != null)) {
              done++;
            } else {
              dup++;
            }
          } else {
            failed++;
          }
        } catch (_) {
          failed++;
        } finally {
          await storage.clearTmp();
        }
      }
      if (!_stopImport) {
        try {
          await drive.cleanInbox(folderId: _folder);
        } catch (_) {}
      }
    } on DriveAuthRequired {
      return 'Accesso a Drive scaduto: ricollega da Impostazioni';
    } catch (e) {
      return 'Errore: $e';
    } finally {
      importing = false;
      busy = null;
      try {
        await WakelockPlus.disable();
      } catch (_) {}
      unawaited(_exclusive(ai.release));
      notifyListeners();
    }
    final parts = <String>[
      '$done importati',
      if (dup > 0) '$dup già presenti',
      if (skipped > 0) '$skipped saltati (formato non supportato)',
      if (failed > 0) '$failed non riusciti (restano nella cartella)',
      if (_stopImport) 'interrotto: ${total - done - dup - skipped - failed} ancora da importare',
    ];
    return parts.join(' · ');
  }

  /// Fa rileggere il documento all'AI e applica categoria, mittente, data e
  /// titolo. Restituisce i campi cambiati, o null se l'AI non ha risposto.
  Future<List<String>?> aiReread(Document d) async {
    final model = aiModelById(settings.aiModel);
    if (model == null || d.content.trim().isEmpty) return null;
    busy = 'L\'AI sta leggendo il documento…';
    notifyListeners();
    try {
      final r = await _exclusive(() => ai.analyze(model, buildAiPrompt(archive, d)));
      if (r == null) return null;
      final before = d.toJson();
      final fields = applyAiResult(archive, d, r, retitle: false);
      if (fillAmount(d, ai: r.amount)) fields.add('importo');
      if (applyPeople(archive, d, aiPerson: r.person, aiSpecialty: r.specialty, aiHealthKind: r.healthKind)) {
        fields.add('persona');
      }
      // Chiesto esplicitamente: il titolo dell'AI, se non l'hai scritto tu.
      if (r.title != null && !d.titleEdited && r.title != d.title) {
        d.title = completeTitle(archive, d, r.title!, correct: true);
        fields.add('titolo');
      }
      if (logChanges(archive, before, d, via: 'AI')) {
        d.touch();
        changed(entities: true);
      }
      return fields;
    } finally {
      busy = null;
      notifyListeners();
      unawaited(_exclusive(ai.release));
    }
  }

  /// Nomi delle cartelle che crea l'app (si tolgono se restano vuote).
  Set<String> _generatedFolderNames() => {
        for (final t in archive.activeTypes) t.name,
        for (final p in archive.config.people) p.name,
        for (final (s, _) in specialties) s,
        'Referti', 'Prescrizioni', 'Altro', 'Senza categoria', 'Sanità', 'PDF-A',
      };

  /// Ripara subito le cartelle su Drive (doppie o vuote).
  Future<int> repairDriveFolders() async {
    // Non durante una sincronizzazione: potrebbe togliere una cartella in
    // cui si sta caricando un file.
    while (syncing) {
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    syncStatus = 'Riordino delle cartelle su Drive…';
    notifyListeners();
    try {
      final n = await drive.repairFolders(folderId: _folder, generated: _generatedFolderNames());
      settings.lastRepair = nowMs();
      await storage.saveSettings(settings);
      return n;
    } finally {
      syncStatus = null;
      notifyListeners();
    }
  }

  /// Toglie dal telefono i PDF già su Drive e non aperti negli ultimi
  /// giorni (resta l'elenco con anteprime e testo).
  /// Toglie dal telefono i PDF che sono già su Drive: appena caricati,
  /// tranne quelli che hai aperto nelle ultime 24 ore.
  Future<int> _freeSpace({Duration keep = Duration.zero, bool force = false}) async {
    // I file servono al backup in corso.
    if (backingUp) return 0;
    var n = 0;
    final limit = DateTime.now().subtract(keep);
    final recent = DateTime.now().subtract(const Duration(days: 1));
    final primaries = <String, String>{
      for (final d in archive.documents.values) d.fileName: d.primaryFile,
    };
    // I documenti da pagare restano sul telefono.
    final payKeep = {for (final d in archive.documents.values) if (d.toPay) ...d.fileNames};
    for (final name in await storage.localFileNames()) {
      // Si toglie se è su Drive, o se su Drive c'è la sua versione PDF/A.
      final onCloud = onDrive.contains(name) || onDrive.contains(primaries[name] ?? '');
      if (!onCloud || payKeep.contains(name)) continue; // non ancora caricato: si tiene
      final opened = _opened[name];
      if (!force && opened != null && opened.isAfter(recent)) continue;
      final f = storage.docFile(name);
      try {
        if ((await f.lastModified()).isBefore(limit)) {
          await f.delete();
          n++;
        }
      } catch (_) {}
    }
    return n;
  }

  /// Libera subito lo spazio (tutti i file già su Drive).
  Future<int> freeSpaceNow() => _freeSpace(force: true);

  /// Assistente "Chiedi": capisce la domanda (regole + AI sul telefono, se
  /// scaricata), cerca e prepara la risposta.
  Future<(AskQuery, List<AskHit>, String)> ask(String question, {bool useAi = true}) async {
    var q = parseQuestion(archive, question);
    final model = aiModelById(settings.aiModel);
    if (useAi && model != null) {
      final raw = await _exclusive(() => ai.generate(model, buildAskPrompt(archive, question), maxOutputTokens: 160));
      if (raw != null) q = mergeAskResponse(archive, q, raw);
    }
    final hits = runAsk(archive, q, searchIndex);
    return (q, hits, answerText(archive, q, hits));
  }

  /// Cambia la cartella del documento scrivendola (es. "Casa/Box via
  /// Roma/2026"): categoria, persona e sottocartelle vengono capite e
  /// imparate per i documenti simili.
  List<String> setFolder(Document d, String path) {
    final segs = path.split('/').map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (segs.isEmpty) return const [];
    final before = d.toJson();
    final changes = applyFolderCorrection(archive, d, folders: segs);
    if (changes.isNotEmpty && logChanges(archive, before, d, via: 'Cartella scelta a mano')) {
      d.touch();
      changed(entities: true);
    }
    return changes;
  }

  /// Da sistemare: documenti nuovi ancora "da esaminare" (con l'eventuale
  /// domanda), dal più recente.
  List<(Document, DocQuestion?)> get toReview {
    final inbox = archive.inboxTags.map((t) => t.id).toSet();
    final qs = {for (final q in questions) q.doc.id: q};
    final out = [
      for (final d in archive.activeDocuments)
        if (!d.toPay && (d.tagIds.any(inbox.contains) || qs.containsKey(d.id))) (d, qs[d.id]),
    ];
    out.sort((x, y) => y.$1.added.compareTo(x.$1.added));
    return out;
  }

  /// Da pagare: scaduti e prossime scadenze prima, senza scadenza in fondo.
  List<Document> get toPay {
    final out = [for (final d in archive.activeDocuments) if (d.toPay) d];
    out.sort((x, y) {
      final a = x.dueDate, b = y.dueDate;
      if (a == null && b == null) return y.added.compareTo(x.added);
      if (a == null) return 1;
      if (b == null) return -1;
      return a.compareTo(b);
    });
    return out;
  }

  void setToPay(Document d, bool value) {
    if (value) {
      markToPay(d);
    } else {
      markPaid(d);
    }
    changed();
    if (!value && settings.driveEnabled) unawaited(syncNow(silent: true));
  }

  /// Domande aperte: documenti su cui l'app ha un dubbio.
  List<DocQuestion> get questions => settings.neverAsk ? const [] : openQuestions(archive);

  /// Risponde a una domanda: la scelta vale come correzione a mano, così
  /// l'app impara.
  void answerQuestion(DocQuestion q, String value) {
    final d = q.doc;
    final before = d.toJson();
    switch (q.kind) {
      case QuestionKind.person:
        if (value.isEmpty) {
          // Documento di tutta la casa: la sua categoria diventa comune.
          if (d.typeId != null) archive.config.sharedTypeIds.add(d.typeId!);
          archive.config.modified = nowMs();
        } else {
          d.customFields[personFieldId] = value;
        }
      case QuestionKind.folder:
        if (value.isNotEmpty) d.storagePathId = value;
        d
          ..suggestedPathId = null
          ..suggestedPaths = null;
      case QuestionKind.category:
        d.typeId = value;
        applyPeople(archive, d);
        final t = autoTitle(archive, d);
        if (t != null && !d.titleEdited) d.title = t;
    }
    if (logChanges(archive, before, d, via: 'Risposta')) d.userEdited = true;
    d.touch();
    changed(entities: true);
  }

  /// Riassegna persona, specialità e tipo sanitario a tutti i documenti
  /// (dopo aver cambiato l'elenco delle persone). Non tocca i valori messi a
  /// mano. Restituisce quanti documenti cambiano.
  int reapplyPeople() {
    var n = 0;
    for (final d in archive.activeDocuments) {
      final before = d.toJson();
      if (applyPeople(archive, d) && logChanges(archive, before, d, via: 'Persone')) {
        d.touch();
        n++;
      }
    }
    changed(entities: true);
    return n;
  }

  /// Aggiunge le categorie predefinite che mancano.
  int addStarterCategories() {
    final n = addStarterEntities(archive);
    if (n > 0) changed(entities: true);
    return n;
  }

  void saveConfig() {
    archive.config.modified = nowMs();
    changed();
  }

  void saveStoragePath(StoragePath p) {
    // Salvato da te nell'app: non è un percorso imparato.
    p.learned = false;
    p.modified = nowMs();
    archive.storagePaths[p.id] = p;
    changed(entities: true);
  }

  void deleteStoragePath(StoragePath p) {
    p
      ..deleted = true
      ..modified = nowMs();
    archive.detachStoragePath(p.id);
    changed(entities: true);
  }

  // ---------------------------------------------------------------------
  // Pagine: modifica, unione, divisione

  /// Riscrive il PDF con le pagine nell'ordine dato (indice, quarti di giro).
  Future<void> editPages(Document d, List<(int, int)> pages) async {
    final f = await ensureFile(d);
    if (f == null) throw Exception('File non disponibile');
    if (pages.isEmpty) throw Exception('Il documento deve avere almeno una pagina');
    busy = 'Modifica delle pagine…';
    notifyListeners();
    void Function()? rollback;
    try {
      final before = d.toJson();
      final newPath = await ingestor.extractPages(
        f.path,
        [for (final (i, _) in pages) i],
        rotations: {for (final (i, r) in pages) i: r},
      );
      final oldFile = fileOf(d);
      final oldRev = d.fileRev;
      final oldArchiveRev = d.archiveRev;
      // Prima il file completo, poi la nuova revisione: una sincronizzazione
      // in corso non può caricare un file a metà.
      final target = storage.docFile('${d.id}.v${oldRev + 1}.pdf');
      final part = File('${target.path}.part');
      await File(newPath).copy(part.path);
      await part.rename(target.path);
      d.fileRev = oldRev + 1;
      // Se qualcosa va storto più avanti si torna alla versione di prima
      // (il file vecchio non è ancora stato tolto).
      rollback = () {
        final b = Document.fromJson(before);
        d
          ..fileRev = oldRev
          ..archiveRev = oldArchiveRev
          ..checksum = b.checksum
          ..fileSize = b.fileSize
          ..pageCount = b.pageCount;
      };
      final bytes = await fileOf(d).readAsBytes();
      d
        ..checksum = Ingestor.checksumOf(bytes)
        ..fileSize = bytes.length
        ..pageCount = pages.length;
      var (text, _) = await ingestor.pdfText(fileOf(d).path);
      final needsOcr = text.replaceAll(RegExp(r'\s'), '').length < 30;
      if ((needsOcr && settings.ocrEnabled) || d.hasArchive) {
        busy = 'Lettura del testo…';
        notifyListeners();
        final ocr = await ingestor.ocrPdf(fileOf(d).path);
        if (needsOcr) text = Ingestor.joinText(ocr);
        if (settings.makeArchive || d.hasArchive) await ingestor.saveArchive(d, ocr);
      }
      d.content = text;
      // Tutto riuscito: ora si può togliere il file vecchio.
      if (await oldFile.exists()) await oldFile.delete();
      try {
        await ingestor.makeThumbnail(fileOf(d).path, d.id);
      } catch (_) {}
      logChanges(archive, before, d, via: 'Pagine');
      d.touch();
      changed();
    } catch (_) {
      rollback?.call();
      rethrow;
    } finally {
      busy = null;
      notifyListeners();
      unawaited(storage.clearTmp());
    }
  }

  /// Unisce più documenti in uno nuovo (con i dati del primo).
  Future<Document?> mergeDocuments(List<Document> docs, {required bool trashOriginals}) async {
    if (docs.length < 2) return null;
    busy = 'Unione di ${docs.length} documenti…';
    notifyListeners();
    try {
      final paths = <String>[];
      for (final d in docs) {
        final f = await ensureFile(d);
        if (f == null) throw Exception('"${d.title}" non è disponibile');
        paths.add(f.path);
      }
      final merged = await ingestor.mergePdfs(paths);
      final first = docs.first;
      final r = await _ingestOne(
        StagedInput(pdfPath: merged, originalName: '${first.title}.pdf', source: DocSource.file),
        checkDuplicates: false,
      );
      final nd = r.doc;
      if (nd == null) throw Exception(r.message);
      _copyMetadata(first, nd);
      nd.tagIds.addAll(docs.expand((d) => d.tagIds));
      for (final d in docs.skip(1)) {
        if (d.content.isNotEmpty && !nd.content.contains(d.content)) {
          nd.content = '${nd.content}\n\n${d.content}'.trim();
        }
      }
      nd.log('Creato unendo: ${docs.map((d) => '"${d.title}"').join(', ')}');
      if (trashOriginals) moveToTrash(docs);
      nd.touch();
      changed();
      return nd;
    } finally {
      busy = null;
      notifyListeners();
      unawaited(storage.clearTmp());
    }
  }

  /// Divide un documento: ogni gruppo di pagine diventa un nuovo documento.
  Future<int> splitDocument(Document d, List<List<int>> groups, {required bool trashOriginal}) async {
    final f = await ensureFile(d);
    if (f == null) throw Exception('File non disponibile');
    var n = 0;
    try {
      for (var k = 0; k < groups.length; k++) {
        if (groups[k].isEmpty) continue;
        busy = 'Divisione: parte ${k + 1} di ${groups.length}…';
        notifyListeners();
        final path = await ingestor.extractPages(f.path, groups[k]);
        final r = await _ingestOne(
          StagedInput(pdfPath: path, originalName: '${d.title} (parte ${k + 1}).pdf', source: d.source),
          checkDuplicates: false,
        );
        final nd = r.doc;
        if (nd == null) continue;
        _copyMetadata(d, nd);
        nd.title = '${d.title} (parte ${k + 1})';
        nd.log('Creato dividendo "${d.title}"');
        nd.touch();
        n++;
      }
      // Se una parte non è riuscita, l'originale resta.
      if (trashOriginal && n > 0 && n == groups.where((g) => g.isNotEmpty).length) moveToTrash([d]);
      changed();
      return n;
    } finally {
      busy = null;
      notifyListeners();
      unawaited(storage.clearTmp());
    }
  }

  void _copyMetadata(Document from, Document to) {
    to
      ..title = from.title
      ..created = from.created
      ..correspondentId = from.correspondentId ?? to.correspondentId
      ..typeId = from.typeId ?? to.typeId
      ..storagePathId = from.storagePathId ?? to.storagePathId
      ..tagIds = {...from.tagIds}
      ..customFields = {...from.customFields};
  }

  // ---------------------------------------------------------------------
  // Condividi verso l'app

  /// File ricevuti da "Condividi" o "Apri con": li archivia subito.
  Future<void> importShared(List<(String, String, String?)> files) async {
    if (files.isEmpty) return;
    if (readOnly) {
      for (final (path, _, _) in files) {
        try {
          await File(path).delete();
        } catch (_) {}
      }
      final msg = ['Archivio in sola lettura: file non importati'];
      shareResults.value = msg;
      return;
    }
    // Si aspetta solo che i file siano al sicuro nella coda: così quelli
    // condivisi durante una lettura non restano in memoria.
    final errors = await _enqueue(files, source: DocSource.share);
    if (errors.isNotEmpty) shareResults.value = errors;
    _processInBackground();
  }

  /// Importa file copiati nella cache (dal selettore o da "Condividi"), uno
  /// alla volta, e ricorda da quale originale viene ogni documento: se
  /// attivato, l'originale si elimina quando il documento è su Drive.
  Future<List<String>> _importCopies(List<(String, String, String?)> files, {required DocSource source}) async {
    final errors = await _enqueue(files, source: source);
    return [...errors, ...await processQueue()];
  }

  /// Mette i file al sicuro nella coda sul telefono. Restituisce gli errori.
  Future<List<String>> _enqueue(List<(String, String, String?)> files, {required DocSource source}) async {
    final errors = <String>[];
    for (final (path, name, uri) in files) {
      try {
        await storage.queue.add(path: path, name: name, source: source.name, uri: uri);
      } catch (e) {
        errors.add('$name: $e');
      }
    }
    notifyListeners();
    return errors;
  }

  /// Documenti in coda, non ancora letti e archiviati.
  int get queued => storage.queue.waiting;

  /// File che non si riesce a importare: restano sul telefono finché non
  /// decidi tu.
  List<QueueItem> get failedImports => storage.queue.failed;

  Future<List<String>> retryImport(QueueItem item) async {
    await storage.queue.retry(item);
    return processQueue();
  }

  Future<void> discardImport(QueueItem item) async {
    await storage.queue.remove(item);
    notifyListeners();
  }

  Future<List<String>>? _queueRun;

  /// Archivia i file in coda, uno alla volta (anche quelli rimasti da una
  /// volta in cui l'app è stata chiusa a metà).
  Future<List<String>> processQueue() => _queueRun ??= _runQueue();

  Future<List<String>> _runQueue() async {
    final messages = <String>[];
    try {
      await storage.queue.load();
      while (true) {
        notifyListeners();
        final item = storage.queue.next;
        if (item == null || readOnly) break;
        item.attempts++;
        try {
          await storage.queue.save();
          messages.addAll(await _importQueued(item));
          await storage.queue.remove(item);
        } catch (e) {
          // Il file resta in coda, da parte: non si butta mai.
          item.error = '$e'.replaceFirst('Exception: ', '');
          messages.add('${item.name}: ${item.error}. Il file resta in "Da sistemare"');
          try {
            await storage.queue.save();
          } catch (_) {}
        }
      }
    } finally {
      // Subito dopo l'ultimo controllo della coda, senza attese in mezzo: un
      // file aggiunto adesso fa partire una nuova lettura.
      _queueRun = null;
    }
    notifyListeners();
    return messages;
  }

  /// Importa un file della coda. Se torna senza errori il documento è
  /// salvato in archivio (o c'era già).
  Future<List<String>> _importQueued(QueueItem item) async {
    if (!await File(item.path).exists()) {
      // Già archiviato la volta scorsa, un attimo prima della chiusura.
      return [if (item.attempts <= 1) '${item.name}: file non più disponibile'];
    }
    if (item.attempts > 5) throw Exception('non riesco a leggerlo');
    // L'app è già stata chiusa due volte mentre lo leggeva: lo si salva
    // senza leggere il testo, che si può rifare dal documento.
    var light = item.attempts > 2;
    final resumed = item.attempts > 1;
    final source = DocSource.values.where((s) => s.name == item.source).firstOrNull ?? DocSource.share;
    final bytes = await File(item.path).readAsBytes();
    Future<List<StagedInput>> stage() async {
      if (source != DocSource.scan) return _stage(item.name, bytes, source: source);
      final pdf = await ingestor.stagePdfBytes(bytes, item.name, source: source);
      return [
        StagedInput(pdfPath: pdf.pdfPath, originalName: item.name, source: source, ocrImages: item.images),
      ];
    }

    var results = await _ingestAll(await stage(), light: light, resumed: resumed);
    if (!light && results.isNotEmpty && results.every((r) => !r.ok)) {
      light = true;
      results = await _ingestAll(await stage(), light: true, resumed: resumed);
    }
    final docs = [
      for (final r in results)
        if (r.doc != null) r.doc!,
    ];
    if (item.toPay && docs.isNotEmpty) {
      docs.forEach(markToPay);
      changed();
    }
    // Salvato subito: da qui il documento non si perde più.
    await storage.saveArchive(archive);
    final bad = results.where((r) => !r.ok).toList();
    if (bad.isNotEmpty) throw Exception(bad.map((r) => r.message).join('; '));
    if (item.uri != null && settings.deleteOriginals) {
      final ids = [for (final d in docs) d.id];
      // Già in archivio (duplicato): conta il documento che c'era.
      if (ids.isEmpty) {
        final dup = archive.duplicateOf(Ingestor.checksumOf(bytes));
        if (dup != null) ids.add(dup.id);
      }
      if (ids.isNotEmpty) {
        final originals = await storage.loadOriginals();
        originals[item.uri!] = ids;
        await storage.saveOriginals(originals);
      }
    }
    return [
      for (final r in results) r.message,
      if (light && docs.isNotEmpty) 'Testo non letto: puoi rileggerlo dal menu del documento',
    ];
  }

  /// Elimina gli originali dei documenti già arrivati su Drive. Restituisce
  /// quanti ne ha eliminati.
  Future<int> _deleteOriginals() async {
    if (!settings.deleteOriginals) return 0;
    final originals = await storage.loadOriginals();
    if (originals.isEmpty) return 0;
    var n = 0;
    final done = <String>[];
    for (final e in originals.entries) {
      final docs = [for (final id in e.value) archive.documents[id]];
      // Documento non più in archivio: l'originale è forse l'unica copia.
      if (docs.any((d) => d == null || d.deleted)) {
        done.add(e.key);
        continue;
      }
      // Tutti i documenti di quel file devono essere su Drive.
      if (!docs.every((d) => onDrive.contains(d!.primaryFile))) continue;
      if (await Originals.delete(e.key)) n++;
      done.add(e.key);
    }
    for (final k in done) {
      originals.remove(k);
    }
    await storage.saveOriginals(originals);
    return n;
  }

  /// Esegue un flusso su documenti già in archivio. Restituisce quanti cambiano.
  int runWorkflowOn(Workflow w, Iterable<Document> docs) {
    var n = 0;
    for (final d in docs) {
      final ok = w.enabled &&
          workflowMatches(
            Workflow.fromJson(w.toJson())
              ..triggers = {WorkflowTrigger.updated}
              ..sources = {},
            d,
            WorkflowTrigger.updated,
          );
      final before = d.toJson();
      if (ok && runActions(w, archive, d)) {
        logChanges(archive, before, d, via: 'Flusso ${w.name}');
        d.touch();
        n++;
      }
    }
    if (n > 0) changed();
    return n;
  }

  List<Document> query(DocumentFilter f) => runFilter(archive, f, searchIndex);

  // ---------------------------------------------------------------------
  // Tag, corrispondenti, tipi, campi, viste, flussi

  void saveTag(Tag t) {
    t.modified = nowMs();
    archive.tags[t.id] = t;
    changed(entities: true);
  }

  void deleteTag(Tag t) {
    t
      ..deleted = true
      ..modified = nowMs();
    archive.detachTag(t.id);
    changed(entities: true);
  }

  void saveCorrespondent(NamedEntity e) {
    e.modified = nowMs();
    archive.correspondents[e.id] = e;
    changed(entities: true);
  }

  void deleteCorrespondent(NamedEntity e) {
    e
      ..deleted = true
      ..modified = nowMs();
    archive.detachCorrespondent(e.id);
    changed(entities: true);
  }

  void saveType(NamedEntity e) {
    e.modified = nowMs();
    archive.types[e.id] = e;
    changed(entities: true);
  }

  void deleteType(NamedEntity e) {
    e
      ..deleted = true
      ..modified = nowMs();
    archive.detachType(e.id);
    changed(entities: true);
  }

  void saveField(CustomField f) {
    f.modified = nowMs();
    archive.fields[f.id] = f;
    changed(entities: true);
  }

  void deleteField(CustomField f) {
    f
      ..deleted = true
      ..modified = nowMs();
    for (final d in archive.documents.values) {
      if (d.customFields.remove(f.id) != null) d.touch();
    }
    changed(entities: true);
  }

  void saveView(SavedView v) {
    v.modified = nowMs();
    archive.views[v.id] = v;
    changed();
  }

  void deleteView(SavedView v) {
    v
      ..deleted = true
      ..modified = nowMs();
    changed();
  }

  void saveWorkflow(Workflow w) {
    w.modified = nowMs();
    archive.workflows[w.id] = w;
    changed();
  }

  void deleteWorkflow(Workflow w) {
    w
      ..deleted = true
      ..modified = nowMs();
    changed();
  }

  // ---------------------------------------------------------------------
  // Google Drive

  Future<void> connectDrive() async {
    final account = await drive.connect();
    settings
      ..driveEnabled = true
      ..driveAccount = account
      ..lastSyncError = null;
    Session.user = account;
    await saveSettings();
    await syncNow();
  }

  Future<void> disconnectDrive() async {
    try {
      await drive.disconnect();
    } catch (_) {}
    settings
      ..driveEnabled = false
      ..driveAccount = null;
    Session.user = null;
    await saveSettings();
  }

  /// Sincronizza con Drive. Restituisce un riepilogo o lancia un errore.
  Future<String> syncNow({bool silent = false}) async {
    if (!settings.driveEnabled) return 'Google Drive non collegato';
    if (syncing) {
      _syncAgain = true;
      return 'Sincronizzazione già in corso';
    }
    _syncTimer?.cancel();
    syncing = true;
    syncStatus = 'Sincronizzazione…';
    notifyListeners();
    try {
      await storage.saveArchive(archive);
      final out = await drive.sync(
        archive,
        folderId: _folder,
        downloadMissing: settings.keepFilesLocal,
        status: (s) {
          syncStatus = s;
          notifyListeners();
        },
      );
      // Le modifiche fatte durante la sincronizzazione non si perdono.
      final (merged, _) = mergeArchives(archive, out.archive);
      archive = merged;
      for (final name in out.downloadedNames) {
        if (name.contains('.archive')) continue;
        if (archive.documents[docIdOfFile(name)]?.fileName != name) continue;
        try {
          await ingestor.makeThumbnail(storage.docFile(name).path, docIdOfFile(name));
        } catch (_) {}
      }
      searchIndex.clear();
      if (out.learned > 0) {
        _scheduleTraining();
        // Cartelle spostate su Drive: i percorsi vecchi rimasti vuoti si tolgono.
        if (retireEmptyLearnedPaths(archive) > 0) changed(entities: true);
      }
      onDrive = out.remoteNames;
      await storage.saveOnDrive(onDrive);
      unawaited(_refreshDriveFolders());
      // Originali sul telefono (es. Download) dei documenti ormai su Drive.
      try {
        await _deleteOriginals();
      } catch (_) {}
      // Una volta alla settimana (e subito dopo l'aggiornamento): unisce le
      // cartelle doppie e toglie quelle vuote.
      if (out.canEdit &&
          (settings.lastRepair == null || nowMs() - settings.lastRepair! > const Duration(days: 7).inMilliseconds)) {
        try {
          syncStatus = 'Riordino delle cartelle su Drive…';
          notifyListeners();
          await drive.repairFolders(folderId: _folder, generated: _generatedFolderNames());
          settings.lastRepair = nowMs();
        } catch (_) {}
      }
      if (!settings.keepFilesLocal) await _freeSpace();
      await storage.saveArchive(archive);
      settings
        ..driveFolderId = out.folderId
        ..driveCanEdit = out.canEdit
        ..driveFolderOwner = out.ownerEmail
        ..lastSync = nowMs()
        ..lastSyncError = null;
      await storage.saveSettings(settings);
      final parts = <String>[
        if (out.learned > 0) '${out.learned} corretti su Drive (imparato)',
        if (out.organized > 0) '${out.organized} archiviati in cartelle',
        if (out.uploaded > 0) '${out.uploaded} caricati',
        if (out.downloaded > 0) '${out.downloaded} scaricati',
        if (out.removed > 0) '${out.removed} eliminati',
      ];
      return parts.isEmpty ? 'Tutto già sincronizzato' : 'Sincronizzato: ${parts.join(', ')}';
    } catch (e) {
      settings.lastSyncError = '$e';
      await storage.saveSettings(settings);
      if (silent) return 'Errore: $e';
      rethrow;
    } finally {
      syncing = false;
      syncStatus = null;
      notifyListeners();
      if (_syncAgain) {
        _syncAgain = false;
        unawaited(syncNow(silent: true));
      }
    }
  }

  // ---------------------------------------------------------------------
  // Archivio condiviso

  Future<List<DriveMember>> members() => drive.members(_folder);

  Future<void> invite(String email, {required bool canEdit, String? message}) =>
      drive.invite(_folder, email, canEdit: canEdit, message: message);

  Future<void> setMemberRole(DriveMember m, {required bool canEdit}) =>
      drive.setRole(_folder, m.permissionId, canEdit: canEdit);

  Future<void> removeMember(DriveMember m) => drive.removeMember(_folder, m.permissionId);

  Future<List<SharedFolder>> sharedFolders() => drive.sharedFolders();

  /// Usa l'archivio condiviso da un'altra persona. I miei documenti locali
  /// vengono uniti a quell'archivio (se ho il permesso di modifica).
  Future<void> joinShared(SharedFolder f, {required bool keepMine}) async {
    if (!keepMine) await _clearLocal();
    settings
      ..driveFolderId = f.id
      ..driveFolderOwner = f.owner
      ..driveShared = true
      ..driveCanEdit = true;
    await saveSettings();
    await syncNow();
  }

  /// Torna al mio archivio personale.
  Future<void> leaveShared({required bool keepCopy}) async {
    if (!keepCopy) await _clearLocal();
    settings
      ..driveFolderId = null
      ..driveFolderOwner = null
      ..driveShared = false
      ..driveCanEdit = true;
    await saveSettings();
    await syncNow();
  }

  Future<void> _clearLocal() async {
    // Prima si carica tutto su Drive; ciò che esiste solo qui non si tocca.
    await syncNow(silent: true);
    while (syncing) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    final here = archive.activeDocuments.where((d) => !onDrive.contains(d.primaryFile)).length;
    if (here > 0 || storage.queue.waiting > 0 || storage.queue.failed.isNotEmpty) {
      throw Exception('Alcuni documenti sono solo su questo telefono (da pagare o non ancora su Drive): '
          'si perderebbero. Tienili, oppure archiviali prima.');
    }
    for (final name in await storage.localFileNames()) {
      try {
        await storage.docFile(name).delete();
      } catch (_) {}
    }
    for (final d in archive.documents.values) {
      try {
        final t = thumbOf(d);
        if (await t.exists()) await t.delete();
      } catch (_) {}
    }
    archive = Archive.starter();
    searchIndex.clear();
    await storage.saveArchive(archive);
    notifyListeners();
  }

  // ---------------------------------------------------------------------
  // Backup

  bool backingUp = false;

  /// Per email: un file più grande viene spesso rifiutato.
  static const int mailPartSize = 17 * 1024 * 1024;

  /// Documenti da mettere nel backup.
  List<Document> backupDocs({required bool onlyNew}) {
    final since = settings.lastBackup ?? 0;
    return [
      for (final d in archive.documents.values)
        if (!d.deleted && (!onlyNew || d.added > since || d.modified > since)) d,
    ];
  }

  /// Prepara il backup (uno zip, o più di uno se [split]). I PDF che stanno
  /// solo su Drive si scaricano apposta.
  Future<BackupResult> createBackup({required bool onlyNew, required bool split, String? password}) async {
    if (backingUp) throw Exception('C\'è già un backup in corso');
    backingUp = true;
    void say(String s) {
      busy = s;
      notifyListeners();
    }

    say('Preparo il backup…');
    try {
      await WakelockPlus.enable();
    } catch (_) {}
    try {
      final dir = await storage.freshBackupDir();
      final now = DateTime.now();
      final docs = backupDocs(onlyNew: onlyNew);
      final indexJson = jsonEncode(archive.toJson());
      final paths = <String, (String, String)>{}; // documento → (nome, percorso)
      final toFetch = <String, Document>{};
      for (final d in docs) {
        for (final name in {d.primaryFile, d.fileName}) {
          final f = storage.docFile(name);
          if (await f.exists() && await f.length() > 0) {
            paths[d.id] = (name, f.path);
            break;
          }
        }
        if (!paths.containsKey(d.id)) toFetch[d.primaryFile] = d;
      }
      if (toFetch.isNotEmpty && settings.driveEnabled) {
        final down = await Directory(p.join(dir.path, 'pdf')).create();
        say('Scarico da Drive i PDF che mancano sul telefono: 0 di ${toFetch.length}');
        final ok = await drive.fetchFiles(
          toFetch.keys.toList(),
          folderId: _folder,
          dir: down.path,
          progress: (n) => say('Scarico da Drive i PDF che mancano sul telefono: $n di ${toFetch.length}'),
        );
        for (final name in ok) {
          paths[toFetch[name]!.id] = (name, p.join(down.path, name));
        }
      }
      final missing = [for (final d in docs) if (!paths.containsKey(d.id)) d.title];
      final present = [for (final d in docs) if (paths.containsKey(d.id)) d];
      final sizes = {for (final d in present) d.id: await File(paths[d.id]!.$2).length()};
      // Con la password anche i nomi dei documenti restano nascosti: stanno
      // solo nell'elenco cifrato.
      final names = backupEntryNames(archive, present);
      if (password != null) {
        var n = 0;
        for (final d in present) {
          names[d.id] = 'Documenti/${(++n).toString().padLeft(5, '0')}.pdf';
        }
      }
      // L'elenco va in ogni parte, così ognuna si può ripristinare da sola.
      final overhead = indexJson.length ~/ 2;
      final parts = splitBySize(
        present,
        (d) => sizes[d.id]! + 512,
        split ? math.max(mailPartSize - overhead, 2 * 1024 * 1024) : null,
      );
      final mailJson = jsonEncode(mail.withoutPasswords());
      final day = formatDate(now).replaceAll('/', '-');
      final out = <File>[];
      for (var i = 0; i < parts.length; i++) {
        final label = parts.length == 1 ? '' : ' parte ${i + 1} di ${parts.length}';
        final path = p.join(dir.path, 'PaperLink backup $day$label.zip');
        say('Scrivo il backup$label…');
        await writeBackup(
          out: path,
          indexJson: indexJson,
          mailJson: mailJson,
          manifest: {
            'app': 'paperdrive',
            'format': 1,
            'created': now.millisecondsSinceEpoch,
            'part': i + 1,
            'parts': parts.length,
            'documents': docs.length,
            'onlyNew': onlyNew,
          },
          files: [
            for (final d in parts[i]) (path: paths[d.id]!.$2, entry: names[d.id]!, name: paths[d.id]!.$1),
          ],
          password: password,
          progress: (v) => say('Scrivo il backup$label: ${(v * 100).round()}%'),
        );
        out.add(File(path));
      }
      try {
        await Directory(p.join(dir.path, 'pdf')).delete(recursive: true);
      } catch (_) {}
      var bytes = 0;
      for (final f in out) {
        bytes += await f.length();
      }
      return BackupResult(
        files: out,
        documents: present.length,
        missing: missing,
        waiting: storage.queue.waiting + storage.queue.failed.length,
        bytes: bytes,
        created: now,
      );
    } finally {
      backingUp = false;
      busy = null;
      try {
        await WakelockPlus.disable();
      } catch (_) {}
      notifyListeners();
    }
  }

  /// Il backup è stato mandato o salvato da qualche parte.
  Future<void> backupDone(BackupResult r) async {
    // Se mancano dei PDF, "solo i nuovi" deve ripartire da prima.
    if (r.missing.isNotEmpty) return;
    settings.lastBackup = r.created.millisecondsSinceEpoch;
    await saveSettings();
  }

  /// Rimette i documenti di uno o più file di backup (anche parti diverse).
  /// Quello che c'è già resta: vale la versione più recente.
  Future<String> restoreBackup(List<String> paths, {String? password}) async {
    if (readOnly) throw Exception('Archivio in sola lettura');
    if (backingUp) throw Exception('C\'è un backup in corso');
    backingUp = true;
    busy = 'Apro il backup…';
    notifyListeners();
    try {
      final dir = await storage.freshBackupDir();
      final contents = <BackupContent>[];
      for (var i = 0; i < paths.length; i++) {
        busy = 'Leggo il backup${paths.length > 1 ? ' (${i + 1} di ${paths.length})' : ''}…';
        notifyListeners();
        contents.add(await readBackup(paths[i], dir: p.join(dir.path, 'r$i'), password: password));
      }
      if (contents.isEmpty) return 'Nessun file scelto';
      var backup = Archive.fromJson(contents.first.index);
      for (final c in contents.skip(1)) {
        backup = mergeArchives(backup, Archive.fromJson(c.index)).$1;
      }
      while (syncing) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      // Da qui a "archive = …" niente attese: nel frattempo non può cambiare.
      final (restored, back, renamed) = restoreArchive(archive, backup);
      archive = restored;
      var files = 0;
      final thumbs = <(Document, File)>[];
      for (final c in contents) {
        for (final e in c.files.entries) {
          final old = docIdOfFile(e.key);
          final d = archive.documents[renamed[old] ?? old];
          if (d == null || d.deleted) continue;
          final name = '${d.id}${e.key.substring(old.length)}';
          final target = storage.docFile(name);
          if (!d.fileNames.contains(name) || await target.exists()) continue;
          await File(e.value).rename(target.path);
          files++;
          thumbs.add((d, target));
        }
      }
      if (mail.accounts.isEmpty) {
        final m = contents.map((c) => c.mail).whereType<Map<String, dynamic>>().firstOrNull;
        if (m != null) {
          mail = MailConfig.fromJson(m);
          await storage.saveMail(mail);
        }
      }
      searchIndex.clear();
      await storage.saveArchive(archive);
      changed(entities: true);
      var lost = 0;
      for (final d in archive.activeDocuments) {
        if (onDrive.contains(d.primaryFile)) continue;
        if (!await storage.docFile(d.primaryFile).exists() && !await storage.docFile(d.fileName).exists()) lost++;
      }
      for (var i = 0; i < thumbs.length; i++) {
        busy = 'Anteprime: ${i + 1} di ${thumbs.length}';
        notifyListeners();
        try {
          final (d, file) = thumbs[i];
          if (!await thumbOf(d).exists()) await ingestor.makeThumbnail(file.path, d.id);
        } catch (_) {}
      }
      return [
        back == 0 ? 'I documenti del backup c\'erano già tutti' : back == 1 ? '1 documento ripristinato' : '$back documenti ripristinati',
        if (files > 0) '$files PDF rimessi sul telefono',
        if (lost > 0) '${lost == 1 ? '1 documento' : '$lost documenti'} senza PDF: scegli anche le altre parti del backup, o collega Drive',
      ].join(' · ');
    } finally {
      await storage.freshBackupDir();
      backingUp = false;
      busy = null;
      notifyListeners();
    }
  }

  /// Crea un link pubblico al PDF (originale o archiviato).
  Future<String> createPublicLink(Document d, {bool archived = false}) async {
    if (!settings.driveEnabled) {
      throw Exception('Serve Google Drive collegato');
    }
    await syncNow(silent: true);
    final name = archived && d.hasArchive ? d.archiveFileName : d.fileName;
    final url = await drive.createPublicLink(_folder, name);
    d.shareLink = url;
    saveDocument(d);
    return url;
  }

  Future<void> revokePublicLink(Document d) async {
    for (final name in d.fileNames) {
      await drive.revokePublicLink(_folder, name);
    }
    d.shareLink = null;
    saveDocument(d);
  }
}

/// Un backup pronto da condividere o salvare.
class BackupResult {
  BackupResult({
    required this.files,
    required this.documents,
    required this.missing,
    required this.waiting,
    required this.bytes,
    required this.created,
  });

  final List<File> files;
  final int documents;

  /// Titoli dei documenti il cui PDF non si è trovato.
  final List<String> missing;

  /// File ancora in coda, non ancora documenti: non sono nel backup.
  final int waiting;
  final int bytes;
  final DateTime created;
}

/// Rende [AppState] disponibile alle schermate.
class AppScope extends InheritedNotifier<AppState> {
  const AppScope({super.key, required AppState state, required super.child})
      : super(notifier: state);

  static AppState of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppScope>()!.notifier!;

  static AppState read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<AppScope>()!.notifier!;
}
