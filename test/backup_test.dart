import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:paperdrive/core/archive.dart';
import 'package:paperdrive/core/backup_plan.dart';
import 'package:paperdrive/core/models.dart';
import 'package:paperdrive/services/backup_service.dart';

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('backup'));
  tearDown(() => tmp.deleteSync(recursive: true));

  Future<String> make({String? password, bool secret = false}) async {
    final a = Archive.starter();
    a.documents['d1'] = Document(id: 'd1', title: 'Città & perché', content: 'testo segreto');
    final pdf = File('${tmp.path}/d1.pdf')..writeAsBytesSync(List.generate(200000, (i) => i % 251));
    final out = '${tmp.path}/b.zip';
    var last = 0.0;
    await writeBackup(
      out: out,
      indexJson: jsonEncode(a.toJson()),
      manifest: {'app': 'paperdrive', 'v': 1},
      files: [(path: pdf.path, entry: 'Documenti/Casa/Città & perché.pdf', name: 'd1.pdf')],
      password: password,
      progress: (p) => last = p,
    );
    expect(last, 1.0);
    return out;
  }

  for (final password in [null, 'segreta è']) {
    test('andata e ritorno ${password == null ? 'senza' : 'con'} password', () async {
      final out = await make(password: password);
      final c = await readBackup(out, dir: '${tmp.path}/x', password: password);
      final a = Archive.fromJson(c.index);
      expect(a.documents['d1']!.title, 'Città & perché');
      expect(File(c.files['d1.pdf']!).readAsBytesSync(), File('${tmp.path}/d1.pdf').readAsBytesSync());
    });
  }

  test('con la password il contenuto non si legge, e quella sbagliata non apre', () async {
    final out = await make(password: 'segreta');
    for (final p in [null, 'altra']) {
      await expectLater(
        readBackup(out, dir: '${tmp.path}/x', password: p),
        throwsA(isA<BackupException>().having((e) => e.message, 'msg', contains('password'))),
      );
    }
    final raw = latin1.decode(File(out).readAsBytesSync());
    expect(raw.contains('testo segreto'), isFalse);
  });

  test('un file rovinato o diverso si riconosce', () async {
    final out = await make();
    final bytes = File(out).readAsBytesSync();
    final cut = File('${tmp.path}/cut.zip')..writeAsBytesSync(bytes.sublist(0, bytes.length ~/ 2));
    final other = File('${tmp.path}/other.zip')..writeAsStringSync('ciao');
    for (final f in [cut, other]) {
      await expectLater(readBackup(f.path, dir: '${tmp.path}/x'), throwsA(isA<BackupException>()));
    }
  });

  test('nomi uguali nello zip non si sovrascrivono', () {
    final a = Archive.starter();
    final docs = [
      for (var i = 0; i < 3; i++)
        Document(id: 'd$i', title: i == 2 ? 'BOLLETTA' : 'Bolletta', created: DateTime(2026, 1, 1)),
    ];
    expect(backupEntryNames(a, docs).values.map((s) => s.toLowerCase()).toSet(), hasLength(3));
  });

  test('parti per email: nessun file perso, nessuna parte troppo grande', () {
    final parts = splitBySize([5, 9, 3, 30, 2, 8], (i) => i, 10);
    expect(parts, [[5], [9], [3], [30], [2, 8]]);
    expect(splitBySize([5, 9], (i) => i, null), [[5, 9]]);
    expect(splitBySize(<int>[], (i) => i, 10), [<int>[]]);
  });

  group('ripristino', () {
    Archive copy(Archive a) => Archive.fromJson(jsonDecode(jsonEncode(a.toJson())) as Map<String, dynamic>);
    Archive base() {
      final a = Archive.starter();
      a.types['mio'] = NamedEntity(id: 'mio', name: 'Mia categoria');
      a.documents['d'] = Document(id: 'd', title: 'Vecchio', typeId: 'mio', checksum: 'abc', modified: 1000);
      a.config.modified = 1000;
      a.config.sharedTypeIds.add('mio');
      return a;
    }

    test('su un telefono nuovo torna tutto, impostazioni comprese', () {
      final (r, n, ids) = restoreArchive(Archive.starter(), base());
      expect(n, 1);
      expect(ids, isEmpty);
      expect(r.type('mio')?.name, 'Mia categoria');
      expect(r.config.sharedTypeIds, contains('mio'));
    });

    test('torna un documento eliminato dopo il backup, con la sua categoria', () {
      final backup = base();
      final now = copy(backup);
      now.purge(now.documents['d']!);
      now.types['mio']!
        ..deleted = true
        ..modified = nowMs() + 5000;
      final (r, n, ids) = restoreArchive(now, backup);
      expect(n, 1);
      // Con un'identità nuova: quella vecchia su Drive risulta cancellata.
      expect(r.documents['d']!.deleted, isTrue);
      expect(r.documents[ids['d']]!.title, 'Vecchio');
      expect(r.documents[ids['d']]!.typeId, 'mio');
      // Ripristinare due volte non crea doppioni.
      expect(restoreArchive(r, copy(backup)).$2, 0);
      expect(r.type('mio'), isNotNull);
    });

    test('le modifiche fatte dopo il backup non si perdono', () {
      final backup = base();
      final now = copy(backup);
      now.documents['d']!
        ..title = 'Nuovo'
        ..touch();
      now.documents['altro'] = Document(id: 'altro', title: 'Aggiunto dopo');
      final (r, n, ids) = restoreArchive(now, backup);
      expect(n, 0);
      expect(ids, isEmpty);
      expect(r.documents['d']!.title, 'Nuovo');
      expect(r.documents['altro']!.title, 'Aggiunto dopo');
    });
  });
}
