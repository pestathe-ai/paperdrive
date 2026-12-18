import 'package:flutter_test/flutter_test.dart';
import 'package:paperdrive/core/ai.dart';
import 'package:paperdrive/core/amounts.dart';
import 'package:paperdrive/core/archive.dart';
import 'package:paperdrive/core/drive_learning.dart';
import 'package:paperdrive/core/import_hint.dart';
import 'package:paperdrive/core/models.dart';
import 'package:paperdrive/core/organize.dart';
import 'package:paperdrive/core/payments.dart';
import 'package:paperdrive/core/people.dart';
import 'package:paperdrive/core/sync_merge.dart';
import 'package:paperdrive/core/workflows.dart';

void main() {
  group('la sincronizzazione non toglie mai l\'ultima copia', () {
    test('nuova revisione segnata ma il file non c\'è da nessuna parte: resta l\'originale', () {
      final a = Archive();
      final d = Document(id: 'abc', title: 'x', fileRev: 1);
      a.documents[d.id] = d;
      final plan = planFiles(a, localFiles: {'abc.pdf'}, remoteFiles: {'abc.pdf'});
      expect(plan.deleteRemote, isEmpty);
      expect(plan.deleteLocal, isEmpty);
    });

    test('PDF/A segnato ma mancante (solo elenco sul telefono): l\'originale resta su Drive', () {
      final a = Archive();
      a.documents['abc'] = Document(id: 'abc', title: 'x', archiveRev: 1);
      final plan = planFiles(a, localFiles: <String>{}, remoteFiles: {'abc.pdf'}, downloadMissing: false);
      expect(plan.deleteRemote, isEmpty);
    });

    test('quando la nuova versione è su Drive, la vecchia si toglie', () {
      final a = Archive();
      a.documents['abc'] = Document(id: 'abc', title: 'x', fileRev: 1);
      final plan = planFiles(a, localFiles: {'abc.v1.pdf'}, remoteFiles: {'abc.pdf', 'abc.v1.pdf'});
      expect(plan.deleteRemote, ['abc.pdf']);
      expect(plan.deleteLocal, isEmpty);
      expect(plan.upload, isEmpty);
    });

    test('un telefono con l\'indice vecchio non riporta indietro il file', () {
      final phoneA = Archive()..documents['d'] = Document(id: 'd', title: 'Vecchio', fileRev: 1, modified: 100);
      final phoneB = Archive()..documents['d'] = Document(id: 'd', title: 'Rinominato', fileRev: 0, modified: 200);
      final (merged, _) = mergeArchives(phoneB, phoneA);
      expect(merged.documents['d']!.title, 'Rinominato');
      expect(merged.documents['d']!.fileRev, 1);
    });
  });

  group('stessa data di modifica su due telefoni', () {
    Document version(String title) => Document(id: 'd1', title: title, modified: 500);

    test('vince la stessa versione in tutte e due le direzioni', () {
      final phone = Archive()..documents['d1'] = version('Bolletta luce');
      final drive = Archive()..documents['d1'] = version('Bolletta gas');
      final (onPhone, report) = mergeArchives(phone, drive);
      final (onOther, _) = mergeArchives(drive, phone);
      expect(onPhone.documents['d1']!.title, onOther.documents['d1']!.title);
      if (onPhone.documents['d1']!.title == 'Bolletta luce') expect(report.remoteChanged, isTrue);
    });

    test('a pari data vince la cancellazione', () {
      final alive = Archive()..documents['d1'] = version('x');
      final gone = Archive()..documents['d1'] = (version('')..deleted = true);
      expect(mergeArchives(alive, gone).$1.documents['d1']!.deleted, isTrue);
      expect(mergeArchives(gone, alive).$1.documents['d1']!.deleted, isTrue);
    });
  });

  test('un percorso creato da te con una cartella scritta per esteso viene rispettato', () {
    final a = Archive.starter();
    final p = StoragePath(name: 'Lavoro', template: 'Lavoro/{created_year}/{title} {data}', learned: false);
    a.storagePaths[p.id] = p;
    final d = Document(title: 'Fattura consulenza', typeId: 'st-fattura', created: DateTime(2024, 3, 5), storagePathId: p.id);
    a.documents[d.id] = d;
    final (folders, name) = drivePath(a, d);
    expect(folders, ['Lavoro', '2024']);
    expect(name, 'Fattura consulenza 05-03-2024');
    expect(dropUnfitPath(a, d), isFalse);
    expect(d.storagePathId, p.id);
  });

  test('un modello che finisce con "/" non trasforma una cartella nel nome del file', () {
    final a = Archive.starter();
    final p = StoragePath(name: 'Solo cartelle', template: '{document_type}/{created_year}/');
    a.storagePaths[p.id] = p;
    final d = Document(title: 'Bolletta Enel', typeId: 'st-bolletta', created: DateTime(2024, 3, 5), storagePathId: p.id);
    final (folders, name) = drivePath(a, d);
    expect(folders, ['Bolletta', '2024']);
    expect(name, 'Bolletta Enel');
  });

  group('cartelle "mese anno"', () {
    test('spostare in Bollette/Marzo 2026 non crea una sottocartella imparata', () {
      final a = Archive.starter();
      ensurePeopleEntities(a);
      final before = a.storagePaths.length;
      final d = Document(title: 'Luce', content: 'bolletta luce', typeId: 'st-bolletta', created: DateTime(2026, 3, 5));
      a.documents[d.id] = d;
      applyFolderCorrection(a, d, folders: ['Bollette', 'Marzo 2026']);
      expect(d.typeId, 'st-bolletta');
      expect(a.storagePaths.length, before);
    });

    test('importazione: "Marzo 2023" non è né categoria né tag', () {
      expect(meaningfulFolders(['Bollette', 'Marzo 2023']), ['Bollette']);
      expect(folderYear(['Bollette', 'Marzo 2023']), 2023);
    });
  });

  test('importi: negativi esclusi, migliaia nel titolo', () {
    expect(parseEuro('-50,00'), isNull);
    expect(readAmount(Document(title: 'Rata mutuo 1.234,56', content: '')), 1234.56);
    expect(readAmount(Document(title: 'Ticket 18.94', content: '')), 18.94);
  });

  test('la data nel titolo si riconosce solo intera', () {
    expect(titleHasDate('Verbale 15-3-2024', DateTime(2024, 3, 5)), isFalse);
    expect(titleHasDate('Verbale 05-03-2024', DateTime(2024, 3, 5)), isTrue);
  });

  test('una data rovinata nell\'indice non blocca tutto', () {
    final d = Document.fromJson({'id': 'x', 'title': 't', 'created': '2024-xx-01'});
    expect(d.id, 'x');
  });

  test('un id pericoloso arrivato da un indice condiviso viene reso innocuo', () {
    final d = Document.fromJson({'id': '../../evil', 'title': 't'});
    expect(d.id.contains('/'), isFalse);
    expect(safeDocId(d.id), isTrue);
  });

  group('sottocartelle di palazzi diversi', () {
    Archive casa() {
      final a = Archive.starter();
      ensurePeopleEntities(a);
      final box = StoragePath(
          name: 'Via alessandrina / Lavori condominiali / Box',
          template: 'Casa/Via alessandrina/{created_year}/Lavori condominiali/Box/{title} {data}',
          learned: true);
      final roma = StoragePath(name: 'Via Roma', template: 'Casa/Via Roma/{created_year}/{title} {data}', learned: true);
      a.storagePaths[box.id] = box;
      a.storagePaths[roma.id] = roma;
      void add(String id, String text, StoragePath p) {
        a.documents[id] = Document(id: id, title: id, content: text, typeId: 'st-casa', storagePathId: p.id, userEdited: true);
      }

      add('b1', 'preventivo sostituzione saracinesca box autorimessa condominio alessandrina', box);
      add('b2', 'lavori box autorimessa impermeabilizzazione saracinesca ripartizione spese', box);
      add('r1', 'condominio via roma riscaldamento centralizzato caldaia conguaglio', roma);
      add('r2', 'via roma riscaldamento caldaia manutenzione assemblea condominio', roma);
      return a;
    }

    test('un documento sui lavori del box va nella cartella del box', () {
      final a = casa();
      final d = Document(title: 'x', content: 'fattura lavori saracinesca box autorimessa impermeabilizzazione preventivo', typeId: 'st-casa');
      a.documents[d.id] = d;
      expect(applySubfolder(a, d), SubfolderDecision.assigned);
      expect(a.storagePath(d.storagePathId)!.name, contains('Box'));
    });

    test('un documento dell\'altro palazzo va nell\'altra cartella', () {
      final a = casa();
      final d = Document(title: 'x', content: 'riscaldamento caldaia via roma conguaglio', typeId: 'st-casa');
      a.documents[d.id] = d;
      expect(applySubfolder(a, d), SubfolderDecision.assigned);
      expect(a.storagePath(d.storagePathId)!.name, 'Via Roma');
    });

    test('se non è chiaro chiede, proponendo le cartelle possibili', () {
      final a = casa();
      final d = Document(title: 'x', content: 'convocazione assemblea condominio ordine del giorno', typeId: 'st-casa');
      a.documents[d.id] = d;
      final r = applySubfolder(a, d);
      expect(r, isNot(SubfolderDecision.assigned));
    });

    test('l\'AI che indica la cartella aiuta a decidere', () {
      final a = casa();
      final d = Document(title: 'x', content: 'convocazione assemblea condominio ordine del giorno', typeId: 'st-casa');
      a.documents[d.id] = d;
      final ranked = rankSubfolders(a, d, aiHint: 'Casa: Via alessandrina / Lavori condominiali / Box');
      expect(ranked.first.$1.name, contains('Box'));
    });
  });

  test('una cartella spostata su Drive: il percorso vecchio rimasto vuoto si toglie', () {
    final a = Archive.starter();
    final old = StoragePath(name: 'Lavori condominiali / Box', template: 'Casa/Lavori condominiali/{created_year}/Box/{title} {data}', learned: true);
    final mine = StoragePath(name: 'Mio', template: 'Casa/Mio/{title} {data}', learned: false);
    a.storagePaths[old.id] = old;
    a.storagePaths[mine.id] = mine;
    final d = Document(title: 'x', content: 'box', typeId: 'st-casa', created: DateTime(2026), userEdited: true);
    a.documents[d.id] = d;
    applyFolderCorrection(a, d, folders: ['Casa', 'Via alessandrina', '2026', 'Lavori condominiali', 'Box']);
    expect(retireEmptyLearnedPaths(a), 1);
    expect(old.deleted, isTrue);
    expect(mine.deleted, isFalse);
    expect(a.storagePath(d.storagePathId)!.template, 'Casa/Via alessandrina/{created_year}/Lavori condominiali/Box/{title} {data}');
  });

  group('"Via Alessandrina" tra le persone', () {
    Archive archive() {
      final a = Archive.starter();
      a.config.people.add(Person(name: 'Via Alessandrina'));
      ensurePeopleEntities(a);
      return a;
    }

    test('spostando in Casa/Via alessandrina/… la cartella resta nel percorso', () {
      final a = archive();
      final d = Document(title: 'Ripartizione spese', content: 'ripartizione spese box', typeId: 'st-casa', created: DateTime(2026, 7, 29));
      a.documents[d.id] = d;
      applyFolderCorrection(a, d, folders: ['Casa', 'Via alessandrina', 'Lavori condominiali', '2026', 'Box']);
      final other = Document(title: 'Altro', content: 'x', typeId: 'st-casa', created: DateTime(2026, 8, 1))
        ..storagePathId = d.storagePathId
        ..customFields[personFieldId] = 'Via Alessandrina';
      expect(drivePath(a, other).$1, ['Casa', 'Via alessandrina', 'Lavori condominiali', '2026', 'Box']);
    });

    test('i percorsi vecchi con {persona} si correggono', () {
      final a = archive();
      final p = StoragePath(name: 'Lavori condominiali / Box', template: 'Casa/{persona}/Lavori condominiali/{created_year}/Box/{title} {data}', learned: true);
      a.storagePaths[p.id] = p;
      final d = Document(title: 'Ripartizione', typeId: 'st-casa', created: DateTime(2026, 7, 29))
        ..storagePathId = p.id
        ..customFields[personFieldId] = 'Via Alessandrina';
      a.documents[d.id] = d;
      expect(drivePath(a, d).$1, ['Casa', 'Lavori condominiali', '2026', 'Box']);
      expect(fixPersonInPaths(a), 1);
      expect(drivePath(a, d).$1, ['Casa', 'Via Alessandrina', 'Lavori condominiali', '2026', 'Box']);
    });
  });

  test('l\'AI non cambia una categoria imparata e non ne crea di nuove quando ci sono già esempi', () {
    final a = Archive.starter();
    final t730 = NamedEntity(name: '730', algorithm: MatchAlgorithm.none);
    a.types[t730.id] = t730;
    final d = Document(title: 'Scontrino', content: 'farmacia ticket farmaco', typeId: t730.id);
    a.documents[d.id] = d;
    final before = a.types.length;
    applyAiResult(a, d, AiResult(category: 'Farmacia'), retitle: false, keepType: true, newCategories: false);
    expect(d.typeId, t730.id);
    applyAiResult(a, d, AiResult(category: 'Farmacia'), retitle: false, newCategories: false);
    expect(a.types.length, before);
  });

  test('la persona si riconosce dal codice fiscale imparato dai documenti precedenti', () {
    final a = Archive.starter();
    a.config.people.add(Person(name: 'Domenico'));
    ensurePeopleEntities(a);
    final old = Document(title: 'Scontrino 1', content: 'FARMACIA ESEMPIO C.F. Cliente RSSMRA80A01H501U totale 10,00')
      ..customFields[personFieldId] = 'Domenico';
    a.documents[old.id] = old;
    final d = Document(title: 'Scontrino 2', content: 'ALTRA FARMACIA C.F. Cliente RSSMRA80A01H501U totale 5,00');
    a.documents[d.id] = d;
    applyPeople(a, d);
    expect(d.customFields[personFieldId], 'Domenico');
  });

  test('scadenza letta dal documento da pagare', () {
    expect(dueDateOf('Avviso di pagamento. Da pagare entro il 15/01/2027 importo 80,00'), DateTime(2027, 1, 15));
    expect(dueDateOf('Bolletta luce scadenza 31-12-2026'), DateTime(2026, 12, 31));
    expect(dueDateOf('nessuna data qui'), isNull);
  });

  test('un documento da pagare non va su Drive finché non è pagato', () {
    final a = Archive();
    final d = Document(id: 'abc', title: 'Bolletta', content: 'scadenza 31/12/2026');
    a.documents[d.id] = d;
    markToPay(d);
    expect(d.dueDate, DateTime(2026, 12, 31));
    var plan = planFiles(a, localFiles: {'abc.pdf'}, remoteFiles: <String>{});
    expect(plan.upload, isEmpty);
    expect(plan.deleteLocal, isEmpty);
    markPaid(d);
    plan = planFiles(a, localFiles: {'abc.pdf'}, remoteFiles: <String>{});
    expect(plan.upload, ['abc.pdf']);
  });

  test('il codice fiscale conosciuto vince sul nome scritto nel documento', () {
    final a = Archive.starter();
    a.config.people
      ..add(Person(name: 'Domenico'))
      ..add(Person(name: 'Nina'));
    ensurePeopleEntities(a);
    a.documents['o'] = Document(id: 'o', title: 'x', content: 'Assistito RSSNNI20A41H501X visita')
      ..customFields[personFieldId] = 'Nina';
    // Il nome del genitore compare, ma il codice fiscale è di Nina.
    final d = Document(title: 'Ricetta', content: 'Domenico (genitore) Assistito RSSNNI20A41H501X');
    a.documents[d.id] = d;
    applyPeople(a, d);
    expect(d.customFields[personFieldId], 'Nina');
  });

  test('con più codici conosciuti vale quello accanto a "Cliente"', () {
    final a = Archive.starter();
    a.config.people
      ..add(Person(name: 'Domenico', aliases: ['RSSMRA80A01H501U']))
      ..add(Person(name: 'Nina', aliases: ['RSSNNI20A41H501X']));
    final d = Document(title: 'x', content: 'Medico RSSMRA80A01H501U\nC.F. Cliente RSSNNI20A41H501X');
    a.documents[d.id] = d;
    expect(personFromTaxCode(a, d), 'Nina');
  });
}
