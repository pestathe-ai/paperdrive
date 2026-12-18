/// Documenti da pagare: restano solo sul telefono, nella sezione "Da
/// pagare", finché non li segni come pagati; poi vengono archiviati su
/// Drive nella cartella giusta come gli altri.
library;

import 'dates.dart' show findDates;
import 'models.dart';

final RegExp _dueLabel = RegExp(
  r'(scadenza|scade il|scade|entro il|entro|da pagare entro|pagare entro|data limite|termine di pagamento)',
  caseSensitive: false,
);

/// La data di scadenza scritta nel documento ("da pagare entro il …",
/// "scadenza …"), se c'è.
DateTime? dueDateOf(String text) {
  for (final m in _dueLabel.allMatches(text)) {
    final end = (m.end + 40).clamp(0, text.length);
    final dates = findDates(text.substring(m.end, end));
    if (dates.isNotEmpty) return dates.first;
  }
  return null;
}

/// Segna il documento da pagare (con la scadenza, se si legge).
void markToPay(Document d) {
  d
    ..toPay = true
    ..paidAt = null
    ..dueDate ??= dueDateOf(d.content)
    ..log('Da pagare${d.dueDate == null ? '' : ' (scadenza ${d.dueDate!.day}/${d.dueDate!.month}/${d.dueDate!.year})'}')
    ..touch();
}

/// Pagato: esce dalla sezione e viene archiviato come gli altri.
void markPaid(Document d) {
  d
    ..toPay = false
    ..paidAt = nowMs()
    ..log('Pagato')
    ..touch();
}
