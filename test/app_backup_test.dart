import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:paperdrive/core/archive.dart';
import 'package:paperdrive/core/learner.dart';
import 'package:paperdrive/core/mail_rules.dart';
import 'package:paperdrive/core/models.dart';
import 'package:paperdrive/services/ingest.dart';
import 'package:paperdrive/services/storage.dart';
import 'package:paperdrive/state/app_state.dart';
import 'package:paperdrive/ui/backup_screen.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  final open = <AppState>[];

  // Un telefono: AppState vero, con i file in una cartella temporanea.
  Future<AppState> phone(String name) async {
    final dir = Directory('${tmp.path}/$name')..createSync();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => dir.path,
    );
    final app = AppState();
    open.add(app);
    app.storage = await Storage.open();
    app
      ..archive = Archive.starter()
      ..settings = Settings()
      ..mail = MailConfig()
      ..ingestor = Ingestor(app.storage);
    return app;
  }

  void addDoc(AppState app, String id, {bool toPay = false, int size = 1000}) {
    final bytes = Uint8List.fromList(List.generate(size, (i) => (i + id.hashCode) % 256));
    app.storage.docFile('$id.pdf').writeAsBytesSync(bytes);
    app.archive.documents[id] = Document(
      id: id,
      title: 'Documento $id',
      content: 'testo $id',
      checksum: Ingestor.checksumOf(bytes),
      fileSize: size,
      toPay: toPay,
      typeId: 'st-casa',
    );
  }

  setUp(() => tmp = Directory.systemTemp.createTempSync('app'));
  tearDown(() async {
    for (final a in open) {
      a.dispose();
    }
    open.clear();
    tmp.deleteSync(recursive: true);
  });

  test('backup su un telefono, ripristino su un altro', () async {
    final a = await phone('vecchio');
    addDoc(a, 'uno');
    addDoc(a, 'due', toPay: true);
    final r = await a.createBackup(onlyNew: false, split: false, password: 'pw');
    expect(r.documents, 2);
    expect(r.missing, isEmpty);
    final file = r.files.single.copySync('${tmp.path}/b.zip');

    final b = await phone('nuovo');
    expect(await b.restoreBackup([file.path], password: 'pw'), contains('2 documenti ripristinati'));
    expect(b.archive.documents['due']!.toPay, isTrue);
    expect(b.storage.docFile('uno.pdf').readAsBytesSync(), a.storage.docFile('uno.pdf').readAsBytesSync());
    expect(b.busy, isNull);
  });

  test('torna un documento eliminato per sempre, una volta sola', () async {
    final a = await phone('tel');
    addDoc(a, 'uno');
    final before = a.storage.docFile('uno.pdf').readAsBytesSync();
    final r = await a.createBackup(onlyNew: false, split: false);
    final file = r.files.single.copySync('${tmp.path}/b.zip');
    await a.deleteForever([a.archive.documents['uno']!]);
    await a.restoreBackup([file.path]);
    await a.restoreBackup([file.path]);
    final d = a.archive.activeDocuments.single;
    expect(d.title, 'Documento uno');
    expect(a.storage.docFile(d.fileName).readAsBytesSync(), before);
  });

  test('a parti per email: ognuna sotto il limite, insieme c\'è tutto', () async {
    final a = await phone('vecchio');
    for (var i = 0; i < 5; i++) {
      addDoc(a, 'd$i', size: 6 * 1024 * 1024);
    }
    final r = await a.createBackup(onlyNew: false, split: true);
    expect(r.files.length, 3);
    for (final f in r.files) {
      expect(f.lengthSync(), lessThanOrEqualTo(AppState.mailPartSize));
    }
    final copies = [for (var i = 0; i < 3; i++) r.files[i].copySync('${tmp.path}/p$i.zip').path];
    final b = await phone('nuovo');
    expect(await b.restoreBackup([copies[1]]), contains('3 documenti senza PDF'));
    expect(await b.restoreBackup([copies[2], copies[0]]), contains('3 PDF rimessi'));
    expect((await b.storage.localFileNames()).length, 5);
  });

  test('un PDF che manca si dice, e il prossimo "solo i nuovi" lo riprende', () async {
    final a = await phone('tel');
    addDoc(a, 'uno');
    a.archive.documents['perso'] = Document(id: 'perso', title: 'Perso');
    final r = await a.createBackup(onlyNew: false, split: false);
    expect(r.missing, ['Perso']);
    await a.backupDone(r);
    expect(a.settings.lastBackup, isNull);
  });

  test('un file condiviso appena si apre l\'app aspetta che abbia imparato', () async {
    final a = await phone('tel');
    for (var i = 0; i < Learner.minTraining + 2; i++) {
      addDoc(a, 'd$i');
    }
    final first = a.retrain();
    await a.retrain();
    expect(a.classifier, isNotNull);
    await first;
  });

  testWidgets('schermata del backup', (t) async {
    t.view.physicalSize = const Size(1080, 2400);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final app = (await t.runAsync(() => phone('tel')))!;
    addDoc(app, 'uno');
    app.settings.lastBackup = DateTime(2026, 12, 1).millisecondsSinceEpoch;
    await t.pumpWidget(AppScope(state: app, child: const MaterialApp(home: BackupScreen())));
    expect(find.text('Solo i nuovi'), findsOneWidget);
    final list = find.byType(Scrollable).first;
    await t.scrollUntilVisible(find.textContaining('1 documento, circa'), 200, scrollable: list);
    await t.scrollUntilVisible(find.text('Ripristina da un backup'), 200, scrollable: list);
    expect(t.takeException(), isNull);
  });
}
