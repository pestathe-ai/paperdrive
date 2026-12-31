/// Rate: capisce quale rata riguarda un documento (prima, seconda, unica,
/// saldo…) e di quale spesa si tratta (riscaldamento, ascensore, lavori…).
/// Serve soprattutto alle spese condominiali, dove i documenti di rate
/// diverse sono altrimenti uguali.
library;

import 'dates.dart' show findDates;
import 'text_utils.dart';

const List<String> _ordinals = [
  'prima', 'seconda', 'terza', 'quarta', 'quinta', 'sesta',
  'settima', 'ottava', 'nona', 'decima', 'undicesima', 'dodicesima',
];
const List<String> _romans = ['i', 'ii', 'iii', 'iv', 'v', 'vi', 'vii', 'viii', 'ix', 'x', 'xi', 'xii'];

/// Oltre questo numero non sono rate di spese (mutui, finanziamenti).
const int _maxNumber = 24;

/// Di quale rata si parla.
class Installment {
  const Installment(this.numbers, {this.single = false, this.balance = false});

  /// Numeri delle rate (di solito una; due se si pagano insieme).
  final List<int> numbers;

  /// Rata unica.
  final bool single;

  /// Saldo o conguaglio.
  final bool balance;

  static String _name(int n) => n <= _ordinals.length ? _ordinals[n - 1] : '$nª';

  /// Come si scrive nel nome del documento: "prima rata".
  String get label {
    if (single) return 'rata unica';
    if (balance) return 'saldo';
    return '${numbers.map(_name).join(' e ')} rata';
  }

  @override
  bool operator ==(Object other) => other is Installment && other.label == label;

  @override
  int get hashCode => label.hashCode;

  @override
  String toString() => label;
}

final String _ord = _ordinals.join('|');
// Un numero di rata: parola, numero romano o cifra con ª/°/a.
final String _token = '(?:$_ord|[ivx]{1,4}(?:\\s?[ªº°^])?|\\d{1,2}(?:\\s?[ªº°^]|a(?![a-z]))?|l\\s?[ªº°^])';

/// "prima rata", "2ª rata", "II rata", "prima e seconda rata".
final RegExp _before = RegExp(
  '(?<![a-z0-9.,/\\-])($_token)(?:\\s*(?:e|\\+|/|-)\\s*($_token))?[ \\t]*(?:ed? ultima[ \\t]+)?(rat[ae])(?![a-z])',
);

const String _months =
    'gennaio|febbraio|marzo|aprile|maggio|giugno|luglio|agosto|settembre|ottobre|novembre|dicembre|'
    'gen|feb|mar|apr|mag|giu|lug|ago|set|ott|nov|dic';

/// "rata n. 2", "rata 2/4", "rata 2 di 4", "rata seconda".
final RegExp _after = RegExp(
  '(?<![a-z])rata[ \\t]*(?:(?:n|nr|num|numero)(?![a-z])[ \\t]*[.°º:]*[ \\t]*)?[:\\-]?[ \\t]*'
  '(?:($_ord)(?![a-z])|(\\d{1,2})[ªº°^]?(?:[ \\t]*(?:/|di|su)[ \\t]*(\\d{1,2}))?'
  '(?![0-9]|[.,/\\-][0-9]|[ \\t]*(?:€|euro|eur|mesi|$_months)(?![a-z])))',
);

final RegExp _single = RegExp(r'(?<![a-z])(?:rata unica|unica rata|unica soluzione|soluzione unica)(?![a-z])');
final RegExp _balance = RegExp(
    r'(?<![a-z])(?:(?:rata )?(?:a|di|in) saldo(?! precedente)|saldo (?:spese|gestione|esercizio|lavori|rate)|conguaglio)(?![a-z])');

int? _number(String token) {
  final t = token.replaceAll(RegExp(r'[\sªº°^]'), '');
  if (t == 'l') return 1; // "l° rata": l'OCR scambia 1 e l.
  final o = _ordinals.indexOf(t);
  if (o >= 0) return o + 1;
  final r = _romans.indexOf(t);
  if (r >= 0) return r + 1;
  final n = int.tryParse(t.replaceAll('a', ''));
  return n == null || n < 1 || n > _maxNumber ? null : n;
}

/// Tutte le rate nominate nel testo, nell'ordine in cui compaiono.
List<Installment> installmentMentions(String text) {
  final t = normalize(text);
  final found = <(int, Installment)>[];
  for (final m in _before.allMatches(t)) {
    final a = _number(m[1]!);
    final b = m[2] == null ? null : _number(m[2]!);
    if (a == null) continue;
    // "in 4 rate" è quante sono, non quale.
    if (m[3] == 'rate' && b == null) continue;
    // "1/4 rata": la prima di quattro, non la prima e la quarta.
    final two = b != null && b == a + 1 && !m[0]!.contains('/');
    found.add((m.start, Installment(two ? [a, b] : [a])));
  }
  for (final m in _after.allMatches(t)) {
    final n = m[1] != null ? _number(m[1]!) : _number(m[2]!);
    final total = m[3] == null ? null : int.parse(m[3]!);
    if (n == null || (total != null && (total < n || total > _maxNumber))) continue;
    found.add((m.start, Installment([n])));
  }
  for (final m in _single.allMatches(t)) {
    found.add((m.start, const Installment([], single: true)));
  }
  found.sort((x, y) => x.$1.compareTo(y.$1));
  return [for (final f in found) f.$2];
}

final RegExp _focusLine = RegExp(
  r'(?<![a-z])(?:oggetto|causale|descrizione operazione|descrizione|motivazione|motivo del pagamento)(?![a-z])',
);

/// Le righe che dicono per cosa è il pagamento (causale, oggetto), con quella
/// dopo: nei moduli l'etichetta sta spesso sopra il valore.
String _focus(String normalized) {
  final lines = normalized.split('\n');
  final out = <String>[];
  for (var i = 0; i < lines.length; i++) {
    if (!_focusLine.hasMatch(lines[i])) continue;
    out.add(lines[i]);
    if (i + 1 < lines.length) out.add(lines[i + 1]);
  }
  return out.join('\n');
}

/// La rata di cui parla il documento. Se ne elenca diverse (es. il piano
/// delle scadenze) vale quella della causale o quella che scade alla data
/// "da pagare entro"; altrimenti null.
Installment? detectInstallment(String raw) {
  final text = cleanContent(raw);
  final focus = _focus(normalize(text));
  final inFocus = installmentMentions(focus).toSet();
  if (inFocus.length == 1) return inFocus.first;
  final all = installmentMentions(text).toSet();
  if (all.length == 1) return all.first;
  if (all.isEmpty) return _balance.hasMatch(focus) ? const Installment([], balance: true) : null;
  final due = RegExp(r'(?:entro il|entro|scadenza)[ \t:]*([^\n]{6,24})').firstMatch(normalize(text));
  final dates = due == null ? const <DateTime>[] : findDates(due[1]!);
  if (dates.isEmpty) return null;
  final hits = {
    for (final s in installmentSchedule(text))
      if (s.date == dates.first) s.installment,
  };
  return hits.length == 1 ? hits.first : null;
}

/// Una riga del piano delle rate: "2ª rata 10/01/2026 260,44".
class ScheduleEntry {
  const ScheduleEntry(this.installment, this.date, this.cents);
  final Installment installment;
  final DateTime date;
  final int cents;
}

final RegExp _money = RegExp(r'(?<![\d.,])(\d{1,3}(?:\.\d{3})*|\d+),(\d{2})(?!\d)');

List<int> _amounts(String line) => [
      for (final m in _money.allMatches(line)) int.parse('${m[1]!.replaceAll('.', '')}${m[2]}'),
    ];

/// Le rate elencate nel documento, con scadenza e importo.
List<ScheduleEntry> installmentSchedule(String raw) {
  final out = <ScheduleEntry>[];
  for (final line in cleanContent(raw).split('\n')) {
    final m = installmentMentions(line);
    if (m.length != 1) continue;
    final dates = findDates(line);
    final amounts = _amounts(line);
    if (dates.length != 1 || amounts.length != 1) continue;
    out.add(ScheduleEntry(m.first, dates.first, amounts.first));
  }
  return out;
}

// ---------------------------------------------------------------------------
// Di quale spesa si tratta

final List<(String, RegExp)> _items = [
  ('riscaldamento', RegExp(r'(?<![a-z])(?:riscaldamento|teleriscaldamento|centrale termica)(?![a-z])')),
  ('ascensore', RegExp(r'(?<![a-z])ascensor[ei](?![a-z])')),
  ('box', RegExp(r'(?<![a-z])(?:box|autorimess[ae]|garage|posti? auto)(?![a-z])')),
  ('facciata', RegExp(r'(?<![a-z])facciat[ae](?![a-z])')),
  ('tetto', RegExp(r'(?<![a-z])tetto(?![a-z])')),
  ('acqua', RegExp(r'(?<![a-z])acqua(?![a-z])')),
  ('giardino', RegExp(r'(?<![a-z])giardino(?![a-z])')),
  ('portineria', RegExp(r'(?<![a-z])(?:portineria|portierato)(?![a-z])')),
  ('straordinaria', RegExp(r'(?<![a-z])straordinari[aeo](?![a-z])')),
  ('ordinaria', RegExp(r'(?<![a-z])ordinari[aeo](?![a-z])')),
];

final RegExp _itemLine = RegExp(r'(?<![a-z])(?:rat[ae]|gestione|esercizio|spese)(?![a-z])');

/// Per quale spesa è la rata (riscaldamento, ascensore, ordinaria…). Null se
/// il documento ne cita diverse senza dire quale.
String? detectExpenseItem(String raw) {
  final t = normalize(cleanContent(raw));
  String? only(String s) {
    final hits = [for (final (name, re) in _items) if (re.hasMatch(s)) name];
    final specific = hits.where((h) => h != 'ordinaria' && h != 'straordinaria').toList();
    if (specific.length == 1) return specific.first;
    if (specific.isEmpty && hits.length == 1) return hits.first;
    return null;
  }

  final lines = t.split('\n');
  return only(_focus(t)) ??
      only(lines.where((l) => installmentMentions(l).isNotEmpty).join('\n')) ??
      only(lines.where(_itemLine.hasMatch).join('\n')) ??
      only(t);
}

/// L'esercizio della gestione: "2025/2026".
String? detectExercise(String raw) {
  final m = RegExp(
    r'(?<![a-z])(?:ordinaria|straordinaria|riscaldamento|esercizio|gestione)\s+(?:anno\s+)?(20\d{2})\s*[/-]\s*((?:20)?\d{2})(?!\d|[/-]\d)',
  ).firstMatch(normalize(cleanContent(raw)));
  return m == null ? null : '${m[1]}/${m[2]!.length == 2 ? '20${m[2]}' : m[2]}';
}

/// Il testo parla di spese di condominio.
bool isCondominium(String raw) =>
    RegExp(r'(?<![a-z])(?:condomini[oa]?|condominial[ei]|condomin[oi])(?![a-z])').hasMatch(normalize(raw));

const Set<String> _paidInInstallments = {
  'TARI', 'IMU', 'Tasse universitarie', 'Retta scolastica', 'Bonifico', 'Ricevuta di pagamento',
  'Avviso di pagamento PagoPA', 'Addebito diretto', 'Spese condominiali', 'Quietanza assicurativa',
};

const Set<String> _notAPayment = {
  'Verbale di assemblea condominiale', 'Convocazione assemblea condominiale', 'Preventivo condominiale',
  'Contratto di locazione', 'Registrazione contratto di locazione', 'Atto di compravendita', 'Mutuo',
  'Finanziamento', 'Estratto conto', 'Estratto conto carta', 'Dichiarazione dei redditi', 'Verbale', 'Contratto',
};

/// La rata da scrivere nel nome, a seconda del tipo di documento.
Installment? installmentFor(String? kind, String text) {
  if (kind == 'Estratto conto condominiale') {
    // L'estratto conto elenca le rate emesse finora: conta l'ultima. Il
    // rendiconto di fine anno le ha tutte e non riguarda una rata.
    if (normalize(text).contains('rendiconto')) return null;
    final numbered = installmentMentions(cleanContent(text)).where((i) => i.numbers.isNotEmpty).toList();
    if (numbered.isEmpty) return null;
    return numbered.reduce((a, b) => b.numbers.last > a.numbers.last ? b : a);
  }
  if (!installmentsMatter(kind, text)) return null;
  return detectInstallment(text);
}

/// Per questo documento la rata conta (e va nel nome)?
bool installmentsMatter(String? kind, String text) =>
    _paidInInstallments.contains(kind) || (isCondominium(text) && !_notAPayment.contains(kind));

// ---------------------------------------------------------------------------
// Nomi

// La rata scritta in un titolo, in qualsiasi forma.
final RegExp _inTitle = RegExp(
  '(?<![\\p{L}\\p{N}.,/\\-])(?:'
  '($_token)(?:\\s*(?:e|\\+)\\s*$_token\\s*rat[ae]|\\s*rata)'
  '|rata\\s*(?:(?:n|nr|num|numero)\\.?\\s*)?($_ord|\\d{1,2}(?![\\d/.\\-]*\\d{4}))[ªº°^]?(?:\\s*(?:/|di|su)\\s*\\d{1,2})?'
  '|rata unica|unica rata|rata a saldo'
  ')(?![\\p{L}\\p{N}])',
  caseSensitive: false,
  unicode: true,
);

bool titleHasInstallment(String title) => _inTitle.hasMatch(title);

/// Mette [i] al posto della rata scritta in [title], con lo stesso stile
/// ("1ª rata" → "2ª rata", "Prima rata" → "Seconda rata"); la toglie se [i]
/// è null.
String replaceInstallment(String title, Installment? i) => title.replaceAllMapped(_inTitle, (m) {
      if (i == null) return '';
      final old = m[0]!;
      final token = m[1] ?? m[2];
      String styled = i.label;
      if (token != null && i.numbers.length == 1 && !RegExp(r'\se\s|\+').hasMatch(old)) {
        final t = token.toLowerCase().replaceAll(RegExp(r'[\sªº°^]'), '');
        final n = i.numbers.first;
        String? fresh;
        if (RegExp(r'^\d').hasMatch(t)) {
          fresh = token.replaceFirst(RegExp(r'\d+'), '$n');
        } else if (_romans.contains(t) && n <= _romans.length) {
          fresh = token.toLowerCase().replaceFirst(t, _romans[n - 1]).toUpperCase();
        } else if (_ordinals.contains(t) && n <= _ordinals.length) {
          fresh = _ordinals[n - 1];
        }
        if (fresh != null) styled = old.replaceFirst(token, fresh);
      }
      final upper = old[0] != old[0].toLowerCase();
      return upper ? '${styled[0].toUpperCase()}${styled.substring(1)}' : styled;
    });

/// Cambia la spesa scritta in [title] da [from] a [to].
String replaceExpenseItem(String title, String from, String to) {
  if (from == to) return title;
  return title.replaceAllMapped(
    RegExp('(?<![\\p{L}\\p{N}])$from(?![\\p{L}\\p{N}])', caseSensitive: false, unicode: true),
    (m) => m[0]![0] != m[0]![0].toLowerCase() ? '${to[0].toUpperCase()}${to.substring(1)}' : to,
  );
}
