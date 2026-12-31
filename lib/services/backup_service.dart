import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';

/// Un file da mettere nel backup: dove sta, e come si chiama nello zip.
typedef BackupFile = ({String path, String entry, String name});

const String manifestEntry = 'backup.json';
const String indexEntry = 'archivio.json';
const String mailEntry = 'posta.json';

/// Un file che non è un backup dell'app, o la password è sbagliata.
class BackupException implements Exception {
  BackupException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Scrive lo zip [out] in un processo separato (l'app resta fluida). Con
/// [password] i file sono cifrati (AES). [progress] va da 0 a 1.
Future<void> writeBackup({
  required String out,
  required String indexJson,
  String? mailJson,
  required Map<String, dynamic> manifest,
  required List<BackupFile> files,
  String? password,
  void Function(double)? progress,
}) async {
  final port = ReceivePort();
  final sub = port.listen((v) => progress?.call(v as double));
  try {
    await _writeInIsolate(out, indexJson, mailJson, manifest, files, password, port.sendPort);
  } finally {
    await sub.cancel();
    port.close();
  }
}

// Funzione a parte: al processo separato arrivano solo questi valori.
Future<void> _writeInIsolate(
  String out,
  String indexJson,
  String? mailJson,
  Map<String, dynamic> manifest,
  List<BackupFile> files,
  String? password,
  SendPort send,
) =>
    Isolate.run(() async {
      final part = '$out.part';
      final zip = ZipFileEncoder(password: password)..create(part);
      var closed = false;
      try {
        void json(String name, String s) {
          final bytes = utf8.encode(s);
          zip.addArchiveFile(ArchiveFile(name, bytes.length, bytes));
        }

        json(
          manifestEntry,
          jsonEncode({
            ...manifest,
            'files': {for (final f in files) f.entry: f.name},
          }),
        );
        json(indexEntry, indexJson);
        if (mailJson != null) json(mailEntry, mailJson);
        var i = 0;
        for (final f in files) {
          // I PDF sono già compressi: si copiano e basta.
          await zip.addFile(File(f.path), f.entry, ZipFileEncoder.store);
          send.send(++i / files.length);
        }
        closed = true;
        await zip.close();
        await File(part).rename(out);
      } catch (_) {
        if (!closed) {
          try {
            await zip.close();
          } catch (_) {}
        }
        try {
          await File(part).delete();
        } catch (_) {}
        rethrow;
      }
    });

/// Quello che c'è in un backup aperto.
typedef BackupContent = ({
  Map<String, dynamic> manifest,
  Map<String, dynamic> index,
  Map<String, dynamic>? mail,

  /// Nome del file nell'archivio → dove è stato estratto.
  Map<String, String> files,
});

/// Apre un backup: controlla che sia integro ed estrae i PDF in [dir].
Future<BackupContent> readBackup(String path, {required String dir, String? password}) => Isolate.run(() async {
      final input = InputFileStream(path);
      try {
        final Archive zip;
        try {
          zip = ZipDecoder().decodeStream(input, password: password);
        } on ArchivePasswordException {
          throw BackupException(password == null ? 'password richiesta' : 'password sbagliata');
        } catch (_) {
          throw BackupException('Il file non è un backup, oppure è rovinato');
        }
        Map<String, dynamic>? json(String name) {
          final f = zip.findFile(name);
          final bytes = f?.readBytes();
          return bytes == null ? null : (jsonDecode(utf8.decode(bytes)) as Map).cast<String, dynamic>();
        }

        final Map<String, dynamic>? manifest, index, mail;
        try {
          manifest = json(manifestEntry);
          index = json(indexEntry);
          mail = json(mailEntry);
        } on ArchivePasswordException {
          throw BackupException(password == null ? 'password richiesta' : 'password sbagliata');
        } catch (_) {
          throw BackupException('Il backup è rovinato: non riesco a leggere l\'archivio');
        }
        if (manifest == null || index == null || manifest['app'] != 'paperdrive') {
          throw BackupException('Questo file non è un backup di D. PaperLink Lab');
        }
        await Directory(dir).create(recursive: true);
        final names = (manifest['files'] as Map? ?? const {}).cast<String, dynamic>();
        final files = <String, String>{};
        var n = 0;
        for (final e in names.entries) {
          final f = zip.findFile(e.key);
          if (f == null) throw BackupException('Il backup non è completo: manca "${e.key}"');
          // Nome nostro, non quello dello zip: niente file fuori dalla cartella.
          final to = '$dir/${n++}.pdf';
          final out = OutputFileStream(to);
          try {
            f.writeContent(out);
          } catch (_) {
            throw BackupException('Il backup è rovinato: non riesco a leggere "${e.key}"');
          } finally {
            await out.close();
          }
          if (await File(to).length() != f.size) {
            throw BackupException('Il backup è rovinato: "${e.key}" non è completo');
          }
          files['${e.value}'] = to;
        }
        return (manifest: manifest, index: index, mail: mail, files: files);
      } finally {
        await input.close();
      }
    });
