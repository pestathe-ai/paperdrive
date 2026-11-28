/// Ricostruisce l'ordine di lettura del testo letto dall'OCR.
///
/// L'OCR restituisce blocchi di testo, spesso a colonne: su scontrini e
/// fatture le scritte ("TOTALE COMPLESSIVO") e le cifre ("18,94") finiscono
/// lontane. Qui le righe che stanno alla stessa altezza vengono rimesse
/// insieme, da sinistra a destra, come le leggerebbe una persona.
library;

/// Una riga letta: testo e riquadro (in pixel dell'immagine).
typedef OcrBox = ({String text, double left, double top, double width, double height});

String orderedText(List<OcrBox> boxes) {
  final items = boxes.where((b) => b.text.trim().isNotEmpty && b.height > 0).toList()
    ..sort((a, b) => (a.top + a.height / 2).compareTo(b.top + b.height / 2));
  if (items.isEmpty) return '';
  final rows = <List<OcrBox>>[];
  final centers = <double>[];
  final heights = <double>[];
  for (final b in items) {
    final cy = b.top + b.height / 2;
    var placed = false;
    // Stessa riga se i centri distano meno di metà dell'altezza del testo.
    for (var i = rows.length - 1; i >= 0 && i >= rows.length - 3; i--) {
      final h = b.height < heights[i] ? b.height : heights[i];
      if ((cy - centers[i]).abs() <= h * 0.5) {
        rows[i].add(b);
        final n = rows[i].length;
        centers[i] = (centers[i] * (n - 1) + cy) / n;
        heights[i] = (heights[i] * (n - 1) + b.height) / n;
        placed = true;
        break;
      }
    }
    if (!placed) {
      rows.add([b]);
      centers.add(cy);
      heights.add(b.height);
    }
  }
  final out = StringBuffer();
  for (final r in rows) {
    r.sort((a, b) => a.left.compareTo(b.left));
    final line = StringBuffer(r.first.text.trim());
    for (var i = 1; i < r.length; i++) {
      final gap = r[i].left - (r[i - 1].left + r[i - 1].width);
      // Molto spazio in mezzo (colonne): due spazi, per tenerle distinte.
      line.write(gap > r[i].height * 2 ? '  ' : ' ');
      line.write(r[i].text.trim());
    }
    out.writeln(line.toString());
  }
  return out.toString().trimRight();
}
