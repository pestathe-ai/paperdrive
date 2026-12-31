import 'package:flutter_test/flutter_test.dart';
import 'package:paperdrive/core/archive.dart';
import 'package:paperdrive/core/extract.dart';
import 'package:paperdrive/core/installments.dart';
import 'package:paperdrive/core/models.dart';
import 'package:paperdrive/core/organize.dart';

String? rata(String s) => detectInstallment(s)?.label;

String avviso(String voce, String n, {String anno = '2025/2026'}) =>
    'Condominio Via Roma 12\nAVVISO DI PAGAMENTO\nGestione $voce $anno\n$n\nCondomino ROSSI Mario\nImporto 260,44';

void main() {
  test('la rata si capisce comunque sia scritta', () {
    for (final s in ['Prima rata', '1ª rata', '1° RATA', '1^ rata', '1a rata', 'I rata', 'RATA N. 1 ordinaria', 'rata 1/4', 'Rata n° 1 di 4', 'l° rata', 'rata prima']) {
      expect(rata(s), 'prima rata', reason: s);
    }
    expect(rata('SECONDA RATA'), 'seconda rata');
    expect(rata('rata 3 di 4'), 'terza rata');
    expect(rata('IV rata'), 'quarta rata');
    expect(rata('prima e seconda rata'), 'prima e seconda rata');
    expect(rata('Pagamento in unica soluzione'), 'rata unica');
    expect(rata('Causale: spese condominiali saldo gestione 2025'), 'saldo');
  });

  test('importi, date e numero di rate non sono la rata', () {
    for (final s in ['rata 260,44', 'rata 50 euro', 'rata 10/01/2026', 'rata 10 gennaio', 'in 4 rate', 'n. 4 rate', 'rata del mutuo', '30/09 rata', 'rata 2026', 'la rata scade', 'prima convocazione']) {
      expect(rata(s), isNull, reason: s);
    }
  });

  test('se ne elenca diverse vale quella della causale o della scadenza', () {
    const piano = '1ª rata 10/10/2025 260,44\n2ª rata 10/01/2026 260,44\n3ª rata 10/04/2026 250,00';
    expect(rata(piano), isNull);
    expect(rata('Causale\nspese condominiali 2 rata\n$piano'), 'seconda rata');
    expect(rata('Da pagare entro il 10/04/2026\n$piano'), 'terza rata');
    expect(installmentSchedule(piano).map((e) => e.cents), [26044, 26044, 25000]);
  });

  test('di quale spesa si tratta', () {
    expect(detectExpenseItem(avviso('riscaldamento', '2ª rata')), 'riscaldamento');
    expect(detectExpenseItem(avviso('ordinaria', '2ª rata')), 'ordinaria');
    expect(detectExpenseItem(avviso('straordinaria', '2ª rata')), 'straordinaria');
    expect(detectExpenseItem('Causale: rata lavori ascensore\nriscaldamento acqua box'), 'ascensore');
    expect(detectExpenseItem('riscaldamento 10\nacqua 20\nbox 30'), isNull);
  });

  test('avviso di una rata: nome completo', () {
    final a = Archive.starter();
    String titolo(String c) => autoTitle(a, Document(title: 'x', content: c, typeId: 'st-casa'))!;
    expect(detectKind(avviso('ordinaria', '1ª rata')), 'Spese condominiali');
    expect(titolo(avviso('riscaldamento', '1ª rata')), 'Spese condominiali riscaldamento 2025/2026 prima rata 260,44 €');
    expect(titolo(avviso('ordinaria', 'Rata n. 2')), 'Spese condominiali ordinaria 2025/2026 seconda rata 260,44 €');
  });

  test('imparando da un tuo nome non copia la rata, la spesa e l\'anno di quello', () {
    final a = Archive.starter();
    a.documents['m'] = Document(
      id: 'm',
      title: 'Condominio Roma riscaldamento 2025/2026 Prima rata',
      titleEdited: true,
      content: avviso('riscaldamento', '1ª rata'),
      typeId: 'st-casa',
      created: DateTime(2025, 10, 10),
    );
    String titolo(String c) =>
        autoTitle(a, Document(title: 'x', content: c, typeId: 'st-casa', created: DateTime(2026, 1, 10)))!;
    expect(titolo(avviso('riscaldamento', '2ª rata')), 'Condominio Roma riscaldamento 2025/2026 Seconda rata');
    expect(titolo(avviso('ordinaria', '3ª rata', anno: '2026/2027')), 'Condominio Roma ordinaria 2026/2027 Terza rata');
    // Senza rata scritta: meglio niente che quella sbagliata.
    expect(titolo(avviso('riscaldamento', '')), 'Condominio Roma riscaldamento 2025/2026');
    // Il tuo stile resta: "1ª rata" diventa "2ª rata".
    a.documents['m']!.title = 'Box 1ª rata';
    expect(titolo(avviso('riscaldamento', 'seconda rata')), 'Box 2ª rata');
    // Se il tuo nome non la dice, si aggiunge.
    a.documents['m']!.title = 'Condominio Roma';
    expect(titolo(avviso('riscaldamento', 'seconda rata')), 'Condominio Roma seconda rata');
  });

  test('la ricevuta senza numero si abbina al piano delle rate', () {
    final a = Archive.starter();
    a.documents['p'] = Document(
      id: 'p',
      title: 'Piano',
      content: 'Condominio Via Roma 12\nGestione ordinaria 2025/2026\n'
          '1ª rata 10/10/2025 260,44\n2ª rata 10/01/2026 260,44\n3ª rata 10/04/2026 260,44',
    );
    Document bonifico(DateTime t, String importo) => Document(
          title: 'x',
          content: 'Bonifico SEPA\nBeneficiario Condominio Via Roma 12\nImporto $importo\nCausale: spese condominiali',
          created: t,
        );
    expect(autoTitle(a, bonifico(DateTime(2026, 1, 8), '260,44')), contains('seconda rata'));
    expect(autoTitle(a, bonifico(DateTime(2026, 1, 8), '99,00')), isNot(contains('rata')));
    expect(autoTitle(a, bonifico(DateTime(2027, 1, 8), '260,44')), isNot(contains('rata')));
  });

  test('titolo dell\'AI: la rata si aggiunge o si corregge', () {
    final a = Archive.starter();
    final d = Document(title: 'x', content: avviso('ordinaria', '2ª rata'));
    expect(completeTitle(a, d, 'Spese condominio Via Roma', correct: true), 'Spese condominio Via Roma seconda rata');
    expect(completeTitle(a, d, 'Spese condominio prima rata', correct: true), 'Spese condominio seconda rata');
  });

  test('verbali, mutui ed estratti conto della banca non prendono la rata', () {
    final a = Archive.starter();
    for (final c in [
      'Verbale di assemblea\nCondominio Via Roma\nl\'assemblea delibera la prima rata al 10/10/2025',
      'Contratto di mutuo\nPiano di ammortamento\nrata n. 3',
    ]) {
      expect(completeTitle(a, Document(title: 'x', content: c), 'Titolo'), 'Titolo', reason: c);
    }
  });
}
