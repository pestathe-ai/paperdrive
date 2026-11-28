import 'package:flutter_test/flutter_test.dart';
import 'package:paperdrive/core/extract.dart' show detectAmount;
import 'package:paperdrive/core/reading_order.dart';

OcrBox box(String t, double left, double top, {double w = 200, double h = 20}) =>
    (text: t, left: left, top: top, width: w, height: h);

void main() {
  test('scritte e cifre sulla stessa riga tornano insieme', () {
    // Come le restituisce l'OCR: prima la colonna delle scritte, poi quella delle cifre.
    final text = orderedText([
      box('TOTALE COMPLESSIVO', 10, 100),
      box('di cui IVA', 10, 130),
      box('18,94', 600, 102, w: 60),
      box('0,00', 600, 131, w: 50),
    ]);
    expect(text, 'TOTALE COMPLESSIVO  18,94\ndi cui IVA  0,00');
    expect(detectAmount(text), '18,94 €');
  });

  test('righe a altezze diverse restano separate e in ordine', () {
    final text = orderedText([
      box('seconda', 10, 60),
      box('prima', 10, 20),
      box('terza', 10, 100),
    ]);
    expect(text, 'prima\nseconda\nterza');
  });

  test('parole vicine si uniscono con uno spazio', () {
    expect(orderedText([box('Bolletta', 10, 10, w: 80), box('luce', 95, 11, w: 40)]), 'Bolletta luce');
  });
}
