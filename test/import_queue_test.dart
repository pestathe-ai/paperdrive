import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:paperdrive/services/import_queue.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tmp;
  // Una nuova coda sugli stessi file: come l'app riaperta dopo una chiusura.
  ImportQueue reopen() => ImportQueue(File(p.join(tmp.path, 'queue.json')), p.join(tmp.path, 'queue'));
  String make(String name, [String text = 'x']) => (File(p.join(tmp.path, name))..writeAsStringSync(text)).path;

  setUp(() => tmp = Directory.systemTemp.createTempSync('coda'));
  tearDown(() => tmp.deleteSync(recursive: true));

  test('una foto non ancora letta si ritrova dopo la chiusura dell\'app', () async {
    await reopen().add(
      path: make('scan.pdf', 'pdf'),
      name: 'Scansione 31/12/2026 16.18',
      source: 'scan',
      images: [make('a.jpg', 'uno'), make('b.jpg', 'due')],
      toPay: true,
    );
    // Lo scanner svuota la sua cache: la copia nella coda non ne dipende.
    final q = reopen();
    await q.load();
    final item = q.next!;
    expect(item.name, 'Scansione 31/12/2026 16.18');
    expect(item.source, 'scan');
    expect(item.toPay, isTrue);
    expect(File(item.path).readAsStringSync(), 'pdf');
    expect([for (final i in item.images) File(i).readAsStringSync()], ['uno', 'due']);
  });

  test('un file aggiunto mentre se ne legge un altro non sparisce', () async {
    final q = reopen();
    final first = await q.add(path: make('1.pdf'), name: '1.pdf', source: 'share');
    first.attempts++;
    await Future.wait([
      q.save(),
      q.add(path: make('2.pdf'), name: '2.pdf', source: 'share'),
      q.remove(first),
      q.add(path: make('3.pdf'), name: '3.pdf', source: 'share'),
    ]);
    final again = reopen();
    await again.load();
    expect(again.waiting, 2);
    expect(again.failed, isEmpty);
  });

  test('un file che non si riesce a leggere resta, e si può riprovare', () async {
    final q = reopen();
    final item = await q.add(path: make('1.pdf'), name: '1.pdf', source: 'scan');
    item
      ..attempts = 6
      ..error = 'non leggibile';
    await q.save();
    final again = reopen();
    await again.load();
    expect(again.next, isNull);
    expect(File(again.failed.single.path).existsSync(), isTrue);
    await again.retry(again.failed.single);
    expect(again.next!.attempts, 0);
  });

  test('file copiato ma non ancora scritto nell\'elenco: si recupera', () async {
    Directory(p.join(tmp.path, 'queue')).createSync();
    make('queue/abc.pdf');
    make('queue/abc_000.jpg');
    make('queue/def.pdf.part');
    final q = reopen();
    await q.load();
    expect(q.waiting, 1);
    expect(q.next!.source, 'scan');
    expect(q.next!.images, hasLength(1));
  });

  test('archiviato: file e foto spariscono dalla coda', () async {
    final q = reopen();
    final item = await q.add(path: make('1.pdf'), name: 'x', source: 'scan', images: [make('1.jpg')]);
    await q.remove(item);
    expect(Directory(q.dir).listSync(), isEmpty);
    final again = reopen();
    await again.load();
    expect(again.waiting, 0);
  });
}
