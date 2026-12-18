/// Unione di due archivi (telefono e Google Drive): per ogni elemento vince
/// la versione modificata più di recente. Le cancellazioni sono segnaposti,
/// quindi si propagano anch'esse.
library;

import 'dart:convert';

import 'archive.dart';
import 'models.dart';

class MergeReport {
  int fromRemote = 0;
  int fromLocal = 0;

  /// Il risultato è diverso dall'archivio remoto (va ricaricato su Drive).
  bool get remoteChanged => fromLocal > 0;

  /// Il risultato è diverso dall'archivio locale.
  bool get localChanged => fromRemote > 0;
}

Map<String, T> _mergeMap<T extends Syncable>(
  Map<String, T> local,
  Map<String, T> remote,
  MergeReport r,
) {
  final out = <String, T>{};
  final ids = {...local.keys, ...remote.keys};
  for (final id in ids) {
    final l = local[id];
    final rm = remote[id];
    if (l == null) {
      out[id] = rm as T;
      r.fromRemote++;
    } else if (rm == null) {
      out[id] = l;
      r.fromLocal++;
    } else if (rm.modified > l.modified) {
      out[id] = rm;
      r.fromRemote++;
    } else if (l.modified > rm.modified) {
      out[id] = l;
      r.fromLocal++;
    } else if (l.deleted != rm.deleted) {
      // Stessa data: una cancellazione vince.
      out[id] = rm.deleted ? rm : l;
      if (l.deleted) r.fromLocal++;
      if (rm.deleted) r.fromRemote++;
    } else {
      // Stessa data ma contenuto diverso: vince la stessa versione su tutti
      // i telefoni (confronto del contenuto), così finiscono d'accordo.
      final lj = jsonEncode((l as dynamic).toJson());
      final rj = jsonEncode((rm as dynamic).toJson());
      if (lj != rj) {
        if (lj.compareTo(rj) >= 0) {
          out[id] = l;
          r.fromLocal++;
        } else {
          out[id] = rm;
          r.fromRemote++;
        }
      } else {
        out[id] = l;
      }
    }
  }
  return out;
}

/// Unisce [local] e [remote] in un nuovo archivio.
(Archive, MergeReport) mergeArchives(Archive local, Archive remote) {
  final r = MergeReport();
  final merged = Archive(
    documents: _mergeMap(local.documents, remote.documents, r),
    tags: _mergeMap(local.tags, remote.tags, r),
    correspondents: _mergeMap(local.correspondents, remote.correspondents, r),
    types: _mergeMap(local.types, remote.types, r),
    fields: _mergeMap(local.fields, remote.fields, r),
    views: _mergeMap(local.views, remote.views, r),
    workflows: _mergeMap(local.workflows, remote.workflows, r),
    storagePaths: _mergeMap(local.storagePaths, remote.storagePaths, r),
    config: remote.config.modified > local.config.modified ? remote.config : local.config,
  );
  if (remote.config.modified > local.config.modified) r.fromRemote++;
  if (local.config.modified > remote.config.modified) r.fromLocal++;
  _keepNewestFiles(merged, local, remote, r);
  return (merged, r);
}

/// Il file di un documento non torna mai indietro: se un altro telefono ha
/// già rifatto le pagine o il PDF/A (revisione più alta), quella revisione
/// resta anche se vince la versione con il titolo cambiato più di recente.
/// Altrimenti il file nuovo verrebbe tolto da Drive come "vecchio".
void _keepNewestFiles(Archive merged, Archive local, Archive remote, MergeReport r) {
  for (final e in merged.documents.entries) {
    final w = e.value;
    final l = local.documents[e.key];
    final rm = remote.documents[e.key];
    if (l == null || rm == null || w.deleted) continue;
    final other = identical(w, l) ? rm : l;
    var changed = false;
    if (other.fileRev > w.fileRev) {
      w
        ..fileRev = other.fileRev
        ..checksum = other.checksum
        ..fileSize = other.fileSize
        ..pageCount = other.pageCount
        ..content = other.content;
      changed = true;
    }
    if (other.archiveRev > w.archiveRev) {
      w
        ..archiveRev = other.archiveRev
        ..archiveSize = other.archiveSize;
      changed = true;
    }
    if (changed) {
      if (identical(w, l)) {
        r.fromRemote++;
      } else {
        r.fromLocal++;
      }
    }
  }
}

/// Piano dei file da spostare dopo l'unione (nomi di file).
class FilePlan {
  FilePlan({
    required this.upload,
    required this.download,
    required this.deleteRemote,
    required this.deleteLocal,
  });

  /// File presenti sul telefono ma non su Drive.
  final List<String> upload;

  /// File presenti su Drive ma non sul telefono.
  final List<String> download;

  /// File su Drive da eliminare (documenti eliminati o versioni superate).
  final List<String> deleteRemote;

  /// File sul telefono da eliminare.
  final List<String> deleteLocal;
}

/// Id del documento a cui appartiene un file (`<id>.pdf`, `<id>.archive3.pdf`).
String docIdOfFile(String name) {
  final dot = name.indexOf('.');
  return dot < 0 ? name : name.substring(0, dot);
}

/// Decide quali PDF caricare, scaricare o eliminare.
///
/// I file di documenti sconosciuti (non ancora nell'indice) restano intatti.
FilePlan planFiles(
  Archive merged, {
  required Set<String> localFiles,
  required Set<String> remoteFiles,
  bool canWrite = true,
  bool downloadMissing = true,
}) {
  final upload = <String>[];
  final download = <String>[];
  final deleteRemote = <String>[];
  final deleteLocal = <String>[];
  final expected = <String>{};
  final onDrive = <String>{};
  // Documenti il cui file principale esiste già su Drive / da qualche parte:
  // solo allora si possono togliere le copie vecchie (mai l'ultima copia).
  final primaryRemote = <String>{};
  final primaryAnywhere = <String>{};
  for (final d in merged.documents.values) {
    if (d.deleted) continue;
    expected.addAll(d.fileNames);
    // Da pagare: il file resta solo sul telefono finché non è pagato.
    if (d.toPay) continue;
    // Su Drive un solo file per documento (il PDF/A se c'è).
    final name = d.primaryFile;
    onDrive.add(name);
    final local = localFiles.contains(name);
    final remote = remoteFiles.contains(name);
    // Già su Drive, o caricato in questa stessa sincronizzazione (i
    // caricamenti avvengono prima delle eliminazioni, e un errore le ferma).
    if (remote || (local && canWrite)) primaryRemote.add(d.id);
    if (remote || local) primaryAnywhere.add(d.id);
    if (local && !remote && canWrite) upload.add(name);
    // Con "solo elenco sul telefono" i file restano su Drive finché non servono.
    if (remote && !local && downloadMissing) download.add(name);
  }
  bool known(String name) => merged.documents.containsKey(docIdOfFile(name));
  for (final name in remoteFiles) {
    final id = docIdOfFile(name);
    final gone = merged.documents[id]?.deleted ?? false;
    if (canWrite && known(name) && !onDrive.contains(name) && (gone || primaryRemote.contains(id))) {
      deleteRemote.add(name);
    }
  }
  for (final name in localFiles) {
    final id = docIdOfFile(name);
    final gone = merged.documents[id]?.deleted ?? false;
    if (known(name) && !expected.contains(name) && (gone || primaryAnywhere.contains(id))) deleteLocal.add(name);
  }
  upload.sort();
  download.sort();
  deleteRemote.sort();
  deleteLocal.sort();
  return FilePlan(
    upload: upload,
    download: download,
    deleteRemote: deleteRemote,
    deleteLocal: deleteLocal,
  );
}
