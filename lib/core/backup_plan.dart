/// Backup: come si chiamano i file nello zip, come si dividono in parti e
/// come si riunisce un backup con l'archivio di adesso.
library;

import 'archive.dart';
import 'models.dart';
import 'organize.dart' show drivePath;
import 'sync_merge.dart';
import 'text_utils.dart' show folderKey;

/// Nomi leggibili nello zip per ogni documento, con le stesse cartelle di
/// Drive: il backup si consulta anche senza l'app. Mai due uguali.
Map<String, String> backupEntryNames(Archive a, Iterable<Document> docs) {
  final used = <String>{};
  final out = <String, String>{};
  for (final d in docs) {
    final (folders, name) = drivePath(a, d);
    final base = ['Documenti', ...folders, name].join('/');
    var path = '$base.pdf';
    for (var n = 2; !used.add(folderKey(path)); n++) {
      path = '$base ($n).pdf';
    }
    out[d.id] = path;
  }
  return out;
}

/// Divide i file in gruppi di al massimo [max] byte (un file più grande sta
/// da solo). Senza [max] un gruppo unico.
List<List<T>> splitBySize<T>(List<T> items, int Function(T) sizeOf, int? max) {
  if (max == null || items.isEmpty) return [items];
  final out = <List<T>>[];
  var current = <T>[];
  var size = 0;
  for (final i in items) {
    final s = sizeOf(i);
    if (current.isNotEmpty && size + s > max) {
      out.add(current);
      current = <T>[];
      size = 0;
    }
    current.add(i);
    size += s;
  }
  out.add(current);
  return out;
}

/// Riunisce il backup con l'archivio di adesso: per ogni documento vale la
/// versione più recente, e tornano anche quelli eliminati dopo il backup.
/// Quelli eliminati tornano come documenti nuovi: con l'identità di prima
/// la sincronizzazione li crederebbe ancora cancellati su Drive.
/// Restituisce l'archivio, quanti documenti sono tornati e l'identità nuova
/// di quelli che l'hanno cambiata (per ritrovare i loro file).
(Archive, int, Map<String, String>) restoreArchive(Archive current, Archive backup) {
  // Telefono nuovo: l'archivio vuoto appena creato non deve prevalere sulle
  // tue impostazioni solo perché è più recente.
  if (current.documents.isEmpty) return (backup, backup.activeDocuments.length, const {});
  final before = {for (final d in current.documents.values) if (!d.deleted) d.id};
  final (merged, _) = mergeArchives(current, backup);
  var back = 0;
  final renamed = <String, String>{};
  for (final b in backup.documents.values) {
    if (b.deleted) continue;
    if (merged.documents[b.id]?.deleted ?? false) {
      // Già ripristinato un'altra volta: niente doppioni.
      if (merged.duplicateOf(b.checksum) != null) continue;
      final id = newId();
      merged.documents[id] = Document.fromJson({...b.toJson(), 'id': id})
        ..log('Ripristinato dal backup')
        ..touch();
      renamed[b.id] = id;
      // Le voci che usa, se nel frattempo sono state eliminate.
      _revive(merged.types, backup.types, b.typeId);
      _revive(merged.correspondents, backup.correspondents, b.correspondentId);
      _revive(merged.storagePaths, backup.storagePaths, b.storagePathId);
      for (final t in b.tagIds) {
        _revive(merged.tags, backup.tags, t);
      }
    }
    if (!before.contains(b.id)) back++;
  }
  return (merged, back, renamed);
}

void _revive<T extends Syncable>(Map<String, T> into, Map<String, T> from, String? id) {
  if (id == null || !(into[id]?.deleted ?? false)) return;
  final old = from[id];
  if (old == null || old.deleted) return;
  (old as dynamic).modified = nowMs();
  into[id] = old;
}
