import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../core/models.dart' show newId;

/// Un file in attesa di essere letto e archiviato.
class QueueItem {
  QueueItem({
    required this.path,
    required this.name,
    required this.source,
    this.uri,
    this.images = const [],
    this.toPay = false,
    this.attempts = 0,
    this.error,
  });

  final String path;
  final String name;

  /// Nome di DocSource (scan, share, file…).
  final String source;

  /// Indirizzo dell'originale sul telefono, se c'è.
  final String? uri;

  /// Foto delle pagine (dalla scansione): l'OCR legge queste.
  final List<String> images;
  final bool toPay;

  /// Quante volte si è iniziato a leggerlo: più di una vuol dire che l'app
  /// è stata chiusa a metà.
  int attempts;

  /// Non si riesce a importarlo: resta qui finché l'utente non decide.
  String? error;

  Map<String, dynamic> toJson() => {
        'p': path,
        'n': name,
        'u': uri,
        's': source,
        'a': attempts,
        if (images.isNotEmpty) 'i': images,
        if (toPay) 'y': true,
        if (error != null) 'x': error,
      };

  static QueueItem fromJson(Map<String, dynamic> j) => QueueItem(
        path: '${j['p']}',
        name: '${j['n']}',
        uri: j['u'] as String?,
        source: '${j['s']}',
        attempts: (j['a'] as num?)?.toInt() ?? 0,
        images: [for (final e in (j['i'] as List? ?? const [])) '$e'],
        toPay: j['y'] as bool? ?? false,
        error: j['x'] as String?,
      );
}

/// Coda dei file da importare, salvata sul telefono. Ogni foto, file o
/// condivisione passa da qui PRIMA di essere letta: se Android chiude l'app
/// a metà, si riprende alla riapertura. Un file esce dalla coda solo quando il
/// documento è salvato in archivio, o quando lo elimina l'utente.
class ImportQueue {
  ImportQueue(this.file, this.dir);

  final File file;
  final String dir;

  final List<QueueItem> _items = [];
  Future<void>? _loading;
  Future<void> _writing = Future.value();

  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    await Directory(dir).create(recursive: true);
    try {
      if (await file.exists()) {
        for (final e in jsonDecode(await file.readAsString()) as List) {
          _items.add(QueueItem.fromJson((e as Map).cast<String, dynamic>()));
        }
      }
    } catch (_) {
      // Elenco illeggibile: i file si ritrovano qui sotto.
    }
    // File già al sicuro nella cartella ma non ancora scritti nell'elenco
    // (app chiusa proprio in quell'istante): si riprendono.
    final known = {
      for (final i in _items) ...[i.path, ...i.images],
    };
    final files = [
      await for (final e in Directory(dir).list())
        if (e is File && !known.contains(e.path)) e.path,
    ]..sort();
    for (final f in files) {
      final base = p.basenameWithoutExtension(f);
      if (base.contains('_') || f.endsWith('.part')) continue;
      final images = [
        for (final i in files)
          if (p.basename(i).startsWith('${base}_') && !i.endsWith('.part')) i,
      ];
      _items.add(QueueItem(
        path: f,
        name: images.isEmpty ? 'Documento recuperato${p.extension(f)}' : 'Scansione recuperata',
        source: images.isEmpty ? 'file' : 'scan',
        images: images,
      ));
    }
  }

  /// Il prossimo file da leggere.
  QueueItem? get next => _items.where((i) => i.error == null).firstOrNull;

  int get waiting => _items.where((i) => i.error == null).length;

  /// File che non si riesce a importare: restano finché non decide l'utente.
  List<QueueItem> get failed => [..._items.where((i) => i.error != null)];

  /// Mette al sicuro un file (e le foto delle pagine) nella coda. Quando
  /// finisce, il file non si perde più. Lancia un errore se non ci riesce.
  Future<QueueItem> add({
    required String path,
    required String name,
    required String source,
    String? uri,
    List<String> images = const [],
    bool toPay = false,
  }) async {
    await load();
    final id = newId();
    final saved = <String>[];
    for (final img in images) {
      final dest = p.join(dir, '${id}_${saved.length.toString().padLeft(3, '0')}${p.extension(img)}');
      try {
        await _move(img, dest);
        saved.add(dest);
      } catch (_) {
        // Senza foto si legge il PDF: tutte o nessuna, per non saltare pagine.
        for (final s in saved) {
          await _delete(s);
        }
        saved.clear();
        break;
      }
    }
    final dest = p.join(dir, '$id${p.extension(path)}');
    await _move(path, dest);
    final item = QueueItem(path: dest, name: name, source: source, uri: uri, images: saved, toPay: toPay);
    _items.add(item);
    await save();
    return item;
  }

  /// Toglie un file dalla coda: il documento è in archivio (o l'ha
  /// eliminato l'utente).
  Future<void> remove(QueueItem item) async {
    _items.remove(item);
    // Prima i file, poi l'elenco: così un file già archiviato non sembra
    // uno da recuperare.
    for (final i in item.images) {
      await _delete(i);
    }
    await _delete(item.path);
    await save();
  }

  /// Riprova da capo un file che non si riusciva a importare.
  Future<void> retry(QueueItem item) async {
    item
      ..error = null
      ..attempts = 0;
    await save();
  }

  /// Scrive l'elenco sul telefono, una scrittura alla volta.
  Future<void> save() {
    final next = _writing.catchError((Object _) {}).then((_) async {
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsString(jsonEncode([for (final i in _items) i.toJson()]), flush: true);
      await tmp.rename(file.path);
    });
    _writing = next;
    return next;
  }

  static Future<void> _move(String from, String to) async {
    try {
      await File(from).rename(to);
    } catch (_) {
      final part = File('$to.part');
      await File(from).copy(part.path);
      await part.rename(to);
      await _delete(from);
    }
  }

  static Future<void> _delete(String path) async {
    try {
      await File(path).delete();
    } catch (_) {}
  }
}
