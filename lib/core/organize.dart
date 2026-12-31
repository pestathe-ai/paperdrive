/// Organizzazione automatica: titolo, cartelle su Drive, cronologia,
/// documenti simili e divisione delle scansioni con codici a barre.
library;

import 'amounts.dart' show parseEuro;
import 'archive.dart';
import 'drive_learning.dart' show learnedPathFits;
import 'extract.dart';
import 'installments.dart';
import 'matching.dart' show Idf, cosine, matchText, weightedVector;
import 'models.dart';
import 'text_utils.dart' show normalize;
import 'workflows.dart';

// ---------------------------------------------------------------------------
// Titolo automatico

/// Titolo automatico: il nome del file se è già descrittivo, altrimenti
/// costruito dal modello (tipo specifico, dettagli, importo, ente). Per le
/// spese a rate dice sempre di quale rata si tratta.
String? autoTitle(Archive a, Document d) {
  final t = _autoTitle(a, d);
  return t == null ? null : completeTitle(a, d, t);
}

String? _autoTitle(Archive a, Document d) {
  if (!a.config.autoTitle) return null;
  // Prima di tutto: come hai rinominato tu documenti simili.
  final learned = learnedTitle(a, d);
  if (learned != null) return learned;
  if (a.config.keepFileName) {
    final name = meaningfulFileName(d.originalName);
    if (name != null) return name;
  }
  if (a.type(d.typeId) == null &&
      a.correspondent(d.correspondentId) == null &&
      detectKind(d.content) == null &&
      detectHeading(d.content) == null) {
    return null;
  }
  final t = renderTitle(a.config.titleTemplate, a, d);
  return t.isEmpty ? null : t;
}

/// Aggiunge al titolo la rata (es. "prima rata") se il documento riguarda
/// una rata e il titolo non la dice. Con [correct] corregge anche una rata
/// sbagliata (es. scritta dall'AI).
String completeTitle(Archive a, Document d, String title, {bool correct = false}) {
  final kind = detectKind(d.content);
  final i = installmentFor(kind, d.content) ?? installmentFromSchedule(a, d, kind: kind);
  if (i == null) return title;
  if (titleHasInstallment(title)) {
    return correct && i.numbers.isNotEmpty ? replaceInstallment(title, i) : title;
  }
  if (normalize(title).contains(i.label)) return title;
  // Prima dell'ente o della data in fondo.
  final tail = RegExp(r'\s+(?:- \D.*|\d{1,2}[-/.]\d{1,2}[-/.]\d{2,4})$').firstMatch(title);
  return tail == null
      ? '$title ${i.label}'
      : '${title.substring(0, tail.start)} ${i.label}${title.substring(tail.start)}';
}

/// La ricevuta non dice quale rata è? Si cerca in archivio il piano delle
/// rate dello stesso condominio: stesso importo e scadenza vicina.
Installment? installmentFromSchedule(Archive a, Document d, {String? kind}) {
  if (!isCondominium(d.content) || !installmentsMatter(kind ?? detectKind(d.content), d.content)) return null;
  // Ne nomina più d'una: è un piano, non un pagamento.
  if (installmentMentions(d.content).isNotEmpty) return null;
  final amount = d.amount ?? parseEuro(detectAmount(d.content));
  if (amount == null) return null;
  final cents = (amount * 100).round();
  final item = detectExpenseItem(d.content);
  Installment? best;
  var bestDays = 46;
  for (final o in a.activeDocuments) {
    // Prima il controllo veloce: si passano tutti i documenti.
    if (o.id == d.id || !RegExp('rata', caseSensitive: false).hasMatch(o.content) || !isCondominium(o.content)) continue;
    final schedule = installmentSchedule(o.content);
    if (schedule.length < 2) continue;
    final other = detectExpenseItem(o.content);
    if (item != null && other != null && item != other) continue;
    for (final s in schedule) {
      final days = s.date.difference(d.created).inDays.abs();
      if (s.cents == cents && days < bestDays) {
        bestDays = days;
        best = s.installment;
      }
    }
  }
  return best;
}

/// Se il tipo specifico del documento ha una categoria (es. Visura catastale
/// → Casa), la usa. Le categorie scelte da regole dell'utente hanno la
/// precedenza; quelle predefinite (`st-…`) vengono corrette.
bool applyKindCategory(Archive a, Document d) {
  final k = detectKindEntry(d.content);
  final cat = k?.category;
  if (cat == null || a.type(cat) == null) return false;
  final current = d.typeId;
  if (current != null && a.type(current) != null && !current.startsWith('st-')) return false;
  if (current == cat) return false;
  d.typeId = cat;
  return true;
}

// ---------------------------------------------------------------------------
// Titoli imparati dalle correzioni

String _two(int v) => v.toString().padLeft(2, '0');

const List<String> _months = [
  'gennaio', 'febbraio', 'marzo', 'aprile', 'maggio', 'giugno',
  'luglio', 'agosto', 'settembre', 'ottobre', 'novembre', 'dicembre',
];

/// Trasforma il titolo scelto dall'utente in un modello: le parti che
/// cambiano da un documento all'altro (date, mittente, tipo, importo,
/// numero) diventano segnaposti, il resto resta uguale.
/// Es. "Etichetta Vinted 11-10-2026" → "Etichetta Vinted {created_day}-{created_month}-{created_year}".
String titleToTemplate(Archive a, Document d) {
  var t = d.title;
  String esc(String s) => RegExp.escape(s);
  void sub(String pattern, String placeholder, {bool ci = false}) {
    if (pattern.isEmpty) return;
    t = t.replaceAll(RegExp('(?<![\\p{L}\\p{N}])$pattern(?![\\p{L}\\p{N}])', caseSensitive: !ci, unicode: true), placeholder);
  }

  final c = d.created;
  final y = '${c.year}', yy = _two(c.year % 100), m = _two(c.month), dd = _two(c.day);
  final mi = '${c.month}', di = '${c.day}';
  // "2025/2026" è l'esercizio, non l'anno della data.
  if (detectExercise(d.content) case final e?) {
    final y1 = e.substring(0, 4), y2 = e.substring(5);
    sub('$y1\\s?[/-]\\s?(?:$y2|${y2.substring(2)})', '{esercizio}');
  }
  // Date complete, dalle più lunghe.
  for (final sep in ['-', '/', '.', '_', ' ']) {
    final s = esc(sep);
    sub('$y$s$m$s$dd', '{created_year}$sep{created_month}$sep{created_day}');
    sub('($dd|$di)$s($m|$mi)$s$y', '{created_day}$sep{created_month}$sep{created_year}');
    sub('($dd|$di)$s($m|$mi)$s$yy', '{created_day}$sep{created_month}$sep{created_year_short}');
    sub('($m|$mi)$s$y', '{created_month}$sep{created_year}');
    sub('$y$s$m', '{created_year}$sep{created_month}');
  }
  final month = _months[c.month - 1];
  sub('${esc(month)} $y', '{created_month_name} {created_year}', ci: true);
  sub('${esc(month.substring(0, 3))}\\.? $y', '{created_month_name_short} {created_year}', ci: true);
  sub(esc(month), '{created_month_name}', ci: true);
  sub(y, '{created_year}');

  final corr = a.correspondent(d.correspondentId)?.name;
  if (corr != null && corr.length >= 3) sub(esc(corr), '{correspondent}', ci: true);
  final type = a.type(d.typeId)?.name;
  if (type != null && type.length >= 3) sub(esc(type), '{document_type}', ci: true);

  final f = extractFacts(d.content);
  final amount = f.amount;
  if (amount != null) {
    final value = amount.replaceAll(' €', '');
    sub('${esc(value)}(\\s?(€|eur|euro))?', '{importo}', ci: true);
  }
  final number = f.number;
  if (number != null && number.length >= 2) sub(esc(number), '{numero}');
  return t;
}

/// Il documento rinominato a mano più simile a [d] (somiglianza ≥ [min]).
Document? similarRenamed(Archive a, Document d, {double min = 0.5}) {
  final idf = Idf.of(a);
  final v = weightedVector(d.content, idf);
  if (v.isEmpty) return null;
  Document? best;
  var bestScore = min;
  for (final o in a.activeDocuments) {
    if (o.id == d.id || !o.titleEdited || o.content.isEmpty) continue;
    var s = cosine(v, weightedVector(o.content, idf));
    // Stesso mittente o stessa categoria: indizio in più.
    if (d.correspondentId != null && o.correspondentId == d.correspondentId) s += 0.1;
    if (d.typeId != null && o.typeId == d.typeId) s += 0.05;
    if (s > bestScore) {
      bestScore = s;
      best = o;
    }
  }
  return best;
}

/// Titolo imparato: si rinomina [d] come l'utente ha rinominato il
/// documento più simile. Null se non c'è un esempio abbastanza simile.
String? learnedTitle(Archive a, Document d) {
  final example = similarRenamed(a, d);
  if (example == null) return null;
  var template = titleToTemplate(a, example);
  // Quale rata e quale spesa cambiano da un documento all'altro: non si
  // copiano dall'esempio ("Box prima rata" → "Box seconda rata").
  final kind = detectKind(d.content);
  if (titleHasInstallment(template)) {
    template = replaceInstallment(
        template, installmentFor(kind, d.content) ?? installmentFromSchedule(a, d, kind: kind));
  }
  if (isCondominium(d.content)) {
    final from = detectExpenseItem(example.content), to = detectExpenseItem(d.content);
    if (from != null && to != null) template = replaceExpenseItem(template, from, to);
  }
  final t = renderTitle(template, a, d);
  return t.isEmpty ? null : t;
}

// ---------------------------------------------------------------------------
// Percorso su Drive

const Map<String, String> _emptyNames = {
  '{document_type}': 'Senza categoria',
  '{correspondent}': 'Senza corrispondente',
  '{asn}': 'Senza ASN',
  '{owner}': 'Sconosciuto',
};

/// Toglie i caratteri non ammessi nei nomi di file e cartelle.
String safeName(String s, {int max = 100}) {
  var out = s
      .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  out = out.replaceAll(RegExp(r'^[.\s]+|[.\s]+$'), '');
  if (out.length > max) out = out.substring(0, max).trim();
  return out;
}

/// Modello di percorso usato per il documento.
String pathTemplateFor(Archive a, Document d) {
  var p = a.storagePath(d.storagePathId);
  if (p != null && !learnedPathFits(a, p, d)) p = null;
  final t = (p?.template ?? a.config.pathTemplate).trim();
  return t.isEmpty ? ArchiveConfig.defaultPathTemplate : t;
}

/// Cartelle e nome del file (senza .pdf) del documento su Drive.
/// I documenti nel cestino vanno nella cartella "Cestino".
(List<String>, String) drivePath(Archive a, Document d) {
  final rendered = fillPlaceholders(
    pathTemplateFor(a, d),
    a,
    d,
    empty: (k) => _emptyNames[k] ?? '',
    clean: (v) => v.replaceAll(RegExp(r'[/\\]'), '-'),
  );
  // L'ultima parte è sempre il nome del file, anche se viene vuota (allora
  // vale il titolo): una cartella non deve diventare il nome.
  final raw = rendered.split('/');
  var name = safeName(raw.last);
  final parts = raw
      .sublist(0, raw.length - 1)
      .map((p) => safeName(p))
      .where((p) => p.isNotEmpty)
      .toList();
  if (name.isEmpty) name = safeName(d.title.isEmpty ? d.id : d.title);
  var folders = parts.take(6).toList();
  // Cartella scelta a mano: si rispetta esattamente.
  final pinned = d.pinnedFolder;
  if (pinned != null && pinned.isNotEmpty) {
    folders = pinned.map((p) => safeName(p)).where((p) => p.isNotEmpty).take(8).toList();
  }
  if (d.inTrash) folders.insert(0, 'Cestino');
  return (folders, name);
}

/// Nome completo su Drive per un file del documento (originale o PDF/A).
String driveFileName(Archive a, Document d, {required bool archived}) {
  final (_, name) = drivePath(a, d);
  return '$name.pdf';
}

/// Cartella delle copie PDF/A della v0.13 (ora tolta: su Drive c'è un solo
/// file per documento).
const String pdfaFolderName = 'PDF-A';

// ---------------------------------------------------------------------------
// Cronologia

String _tagNames(Archive a, Iterable<String> ids) =>
    ids.map((t) => a.tag(t)?.name ?? '?').join(', ');

/// Descrive cosa è cambiato tra [before] (JSON del documento) e [after].
List<String> describeChanges(Archive a, Map<String, dynamic> before, Document after) {
  final b = Document.fromJson(before);
  final out = <String>[];
  if (b.title != after.title) out.add('Titolo: "${b.title}" → "${after.title}"');
  if (dateOnly(b.created) != dateOnly(after.created)) {
    out.add('Data: ${formatDate(b.created)} → ${formatDate(after.created)}');
  }
  if (b.correspondentId != after.correspondentId) {
    out.add('Corrispondente: ${a.correspondent(b.correspondentId)?.name ?? '—'} → '
        '${a.correspondent(after.correspondentId)?.name ?? '—'}');
  }
  if (b.typeId != after.typeId) {
    out.add('Tipo: ${a.type(b.typeId)?.name ?? '—'} → ${a.type(after.typeId)?.name ?? '—'}');
  }
  if (b.storagePathId != after.storagePathId) {
    out.add('Percorso: ${a.storagePath(b.storagePathId)?.name ?? 'predefinito'} → '
        '${a.storagePath(after.storagePathId)?.name ?? 'predefinito'}');
  }
  final added = after.tagIds.difference(b.tagIds);
  final removed = b.tagIds.difference(after.tagIds);
  if (added.isNotEmpty) out.add('Tag aggiunti: ${_tagNames(a, added)}');
  if (removed.isNotEmpty) out.add('Tag tolti: ${_tagNames(a, removed)}');
  if (b.asn != after.asn) out.add('ASN: ${b.asn ?? '—'} → ${after.asn ?? '—'}');
  for (final f in a.activeFields) {
    final x = b.customFields[f.id], y = after.customFields[f.id];
    if (x != y) out.add('${f.name}: ${x ?? '—'} → ${y ?? '—'}');
  }
  if (b.notes.length != after.notes.length) {
    out.add(after.notes.length > b.notes.length ? 'Nota aggiunta' : 'Nota eliminata');
  }
  if (b.content != after.content) out.add('Testo modificato');
  if (b.pageCount != after.pageCount || b.checksum != after.checksum) {
    out.add('Pagine modificate (${b.pageCount} → ${after.pageCount})');
  }
  if (b.inTrash != after.inTrash) out.add(after.inTrash ? 'Spostato nel cestino' : 'Ripristinato');
  return out;
}

/// Registra nella cronologia le differenze rispetto a [before].
bool logChanges(Archive a, Map<String, dynamic> before, Document after, {String? via}) {
  final changes = describeChanges(a, before, after);
  if (changes.isEmpty) return false;
  after.log('${via == null ? '' : '$via: '}${changes.join('; ')}');
  return true;
}

// ---------------------------------------------------------------------------
// Documenti simili

/// I documenti più simili a [d] per contenuto (somiglianza 0..1).
List<(Document, double)> similarDocuments(Archive a, Document d, {int limit = 6}) {
  final idf = Idf.of(a);
  final v = weightedVector(matchText(d), idf);
  if (v.isEmpty) return const [];
  final out = <(Document, double)>[];
  for (final o in a.activeDocuments) {
    if (o.id == d.id) continue;
    final s = cosine(v, weightedVector(matchText(o), idf));
    if (s >= 0.15) out.add((o, s));
  }
  out.sort((x, y) => y.$2.compareTo(x.$2));
  return out.take(limit).toList();
}

// ---------------------------------------------------------------------------
// Codici a barre

/// Parte di una scansione divisa: pagine (indici da 0) ed eventuale ASN.
class SplitPart {
  SplitPart(this.pages, this.asn);
  final List<int> pages;
  final int? asn;
}

String _norm(String s) => s.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');

/// Numero ASN da un codice (es. `ASN00123` → 123), o null.
int? asnFromBarcode(String value, String prefix) {
  final v = _norm(value);
  final p = _norm(prefix);
  if (p.isEmpty || !v.startsWith(p)) return null;
  return int.tryParse(v.substring(p.length));
}

/// Divide le pagine dove trova il codice separatore (la pagina separatrice
/// viene scartata) e legge l'ASN da ogni parte.
List<SplitPart> planBarcodeSplit(
  List<List<String>> barcodesPerPage, {
  required bool split,
  required String separator,
  required bool readAsn,
  required String asnPrefix,
}) {
  final sep = _norm(separator);
  final parts = <SplitPart>[];
  var current = <int>[];
  int? asn;
  void close() {
    if (current.isNotEmpty) parts.add(SplitPart(current, asn));
    current = <int>[];
    asn = null;
  }

  for (var i = 0; i < barcodesPerPage.length; i++) {
    final codes = barcodesPerPage[i];
    if (split && sep.isNotEmpty && codes.any((c) => _norm(c) == sep)) {
      close();
      continue;
    }
    if (readAsn && asn == null) {
      for (final c in codes) {
        final n = asnFromBarcode(c, asnPrefix);
        if (n != null) {
          asn = n;
          break;
        }
      }
    }
    current.add(i);
  }
  close();
  return parts;
}
