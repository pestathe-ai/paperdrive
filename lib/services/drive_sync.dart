import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show md5;
import 'package:extension_google_sign_in_as_googleapis_auth/extension_google_sign_in_as_googleapis_auth.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:googleapis/drive/v3.dart' as drive;

import '../core/archive.dart';
import '../core/drive_learning.dart' show applyFolderCorrection;
import '../core/formats.dart';
import '../core/import_hint.dart' show inboxFolderName;
import '../core/models.dart';
import '../core/organize.dart';
import '../core/sync_merge.dart';
import '../core/text_utils.dart' show normalize;
import 'storage.dart';

/// Serve l'accesso a Google (l'utente deve toccare "Collega").
class DriveAuthRequired implements Exception {
  @override
  String toString() =>
      'Serve l\'accesso a Google Drive: apri Impostazioni e tocca "Collega" (o "Ricollega").';
}

class SyncOutcome {
  SyncOutcome({
    required this.archive,
    required this.uploaded,
    required this.downloaded,
    required this.removed,
    required this.organized,
    this.learned = 0,
    required this.folderId,
    required this.canEdit,
    required this.ownerEmail,
    required this.downloadedNames,
    this.remoteNames = const {},
  });
  final Archive archive;
  final int uploaded;
  final int downloaded;
  final int removed;

  /// File rinominati o spostati nelle cartelle giuste.
  final int organized;

  /// Documenti corretti a mano su Drive (spostati o rinominati).
  final int learned;
  final String folderId;
  final bool canEdit;
  final String? ownerEmail;

  /// File appena scaricati (nomi interni, servono le anteprime).
  final List<String> downloadedNames;

  /// File (nomi interni) che dopo la sincronizzazione sono su Drive.
  final Set<String> remoteNames;
}

/// Persona con accesso all'archivio condiviso.
class DriveMember {
  DriveMember({
    required this.permissionId,
    required this.email,
    required this.name,
    required this.role,
    required this.type,
  });
  final String permissionId;
  final String email;
  final String name;

  /// owner, writer, commenter, reader.
  final String role;

  /// user, group, domain, anyone.
  final String type;

  String get roleLabel => switch (role) {
        'owner' => 'Proprietario',
        'organizer' || 'fileOrganizer' || 'writer' => 'Può modificare',
        'commenter' || 'reader' => 'Solo lettura',
        _ => role,
      };
}

/// Cartella condivisa da un'altra persona.
class SharedFolder {
  SharedFolder(this.id, this.name, this.owner);
  final String id;
  final String name;
  final String owner;
}

/// Un file dell'archivio su Drive.
class _Remote {
  _Remote(this.id, this.name, this.parents, this.version, this.tagged, [this.props = const {}]);
  final String id;

  /// Proprietà Paperdrive (pdName/pdParent: dove l'app l'ha messo l'ultima volta).
  final Map<String, String?> props;
  final String name;
  final List<String> parents;
  final String? version;

  /// Ha già le proprietà Paperdrive (altrimenti è un file della v0.1/v0.2).
  final bool tagged;
}

/// Sincronizza l'archivio con la cartella "Paperdrive" su Google Drive.
///
/// Sul telefono i file hanno nomi interni (`<id>.pdf`, `<id>.archive2.pdf`);
/// su Drive hanno nomi leggibili dentro cartelle come `Bolletta/2024/`.
/// Il legame è nelle proprietà del file su Drive (pdArchive, pdDoc, pdKind).
/// Un file da importare, con le cartelle (relative a "Da importare").
class InboxFile {
  InboxFile(this.id, this.name, this.folders, {this.mimeType});
  final String id;
  final String name;
  final List<String> folders;
  final String? mimeType;
}

class DriveSync {
  DriveSync(this.storage);

  final Storage storage;

  /// Accesso completo a Drive: serve per gli archivi condivisi da altri.
  static const List<String> scopes = [drive.DriveApi.driveScope];
  static const String folderName = 'Paperdrive';
  static const String indexName = 'paperdrive-index.json';
  static const String folderMime = 'application/vnd.google-apps.folder';
  static final RegExp _internalName = RegExp(r'^[A-Za-z0-9-]+(\.archive\d+)?\.pdf$');

  bool _initialized = false;
  String? _lastToken;

  Future<void> _init() async {
    if (_initialized) return;
    await GoogleSignIn.instance.initialize();
    _initialized = true;
  }

  Future<drive.DriveApi> _api({required bool interactive}) async {
    await _init();
    final client = GoogleSignIn.instance.authorizationClient;
    var auth = await client.authorizationForScopes(scopes);
    if (auth == null) {
      if (!interactive) throw DriveAuthRequired();
      auth = await client.authorizeScopes(scopes);
    }
    _lastToken = auth.accessToken;
    return drive.DriveApi(auth.authClient(scopes: scopes));
  }

  /// Ripete una volta se il token è scaduto.
  Future<T> _withApi<T>(Future<T> Function(drive.DriveApi) f, {bool interactive = false}) async {
    // Connessione caduta (cambio di rete, telefono in risparmio energetico):
    // si riprova fino a 3 volte prima di arrendersi.
    for (var attempt = 0;; attempt++) {
      try {
        return await _withApiOnce(f, interactive: interactive);
      } catch (e) {
        final s = '$e';
        final network = e is SocketException ||
            e is HttpException ||
            e is TimeoutException ||
            s.contains('ClientException') ||
            s.contains('Connection') ||
            s.contains('connection abort');
        if (!network || attempt >= 2) rethrow;
        await Future<void>.delayed(Duration(seconds: 3 * (attempt + 1)));
      }
    }
  }

  Future<T> _withApiOnce<T>(Future<T> Function(drive.DriveApi) f, {bool interactive = false}) async {
    try {
      return await f(await _api(interactive: interactive));
    } on drive.DetailedApiRequestError catch (e) {
      if (e.status == 401 && _lastToken != null) {
        await GoogleSignIn.instance.authorizationClient
            .clearAuthorizationToken(accessToken: _lastToken!);
        return f(await _api(interactive: interactive));
      }
      rethrow;
    }
  }

  /// Chiede l'accesso (mostra la scelta dell'account) e restituisce l'email.
  Future<String?> connect() => _withApi((api) async {
        final about = await api.about.get($fields: 'user(emailAddress,displayName)');
        return about.user?.emailAddress ?? about.user?.displayName;
      }, interactive: true);

  Future<void> disconnect() async {
    await _init();
    try {
      await GoogleSignIn.instance.disconnect();
    } catch (_) {
      await GoogleSignIn.instance.signOut();
    }
  }

  static String _q(String s) => s.replaceAll(r'\', r'\\').replaceAll("'", r"\'");

  /// La mia cartella dell'archivio (creata se manca).
  Future<String> _ownFolder(drive.DriveApi api) async {
    final res = await api.files.list(
      q: "name = '${_q(folderName)}' and mimeType = '$folderMime' "
          "and 'me' in owners and trashed = false",
      spaces: 'drive',
      $fields: 'files(id,name)',
    );
    final found = res.files ?? const <drive.File>[];
    if (found.isNotEmpty && found.first.id != null) return found.first.id!;
    final created = await api.files.create(
      drive.File()
        ..name = folderName
        ..mimeType = folderMime,
      $fields: 'id',
    );
    return created.id!;
  }

  Future<List<drive.File>> _listAll(drive.DriveApi api, String q) async {
    final out = <drive.File>[];
    String? token;
    do {
      final res = await api.files.list(
        q: q,
        spaces: 'drive',
        pageSize: 1000,
        pageToken: token,
        $fields: 'nextPageToken, files(id,name,parents,properties,version,mimeType,md5Checksum,explicitlyTrashed)',
      );
      out.addAll(res.files ?? const <drive.File>[]);
      token = res.nextPageToken;
    } while (token != null);
    return out;
  }

  static String? _logicalName(Map<String, String?>? props) {
    final doc = props?['pdDoc'];
    // Solo id validi: un id come "../x" scriverebbe fuori dalla cartella.
    if (doc == null || !safeDocId(doc)) return null;
    final rev = props?['pdRev'] ?? '0';
    if (!RegExp(r'^\d{1,6}$').hasMatch(rev)) return null;
    if (props?['pdKind'] == 'arch') return '$doc.archive$rev.pdf';
    return rev == '0' ? '$doc.pdf' : '$doc.v$rev.pdf';
  }

  /// Tutti i file dell'archivio, per nome interno; più l'indice.
  Future<(Map<String, _Remote>, _Remote?)> _remoteFiles(drive.DriveApi api, String root) async {
    final out = <String, _Remote>{};
    final tagged = await _listAll(
      api,
      "properties has { key='pdArchive' and value='${_q(root)}' } and trashed = false",
    );
    for (final f in tagged) {
      final name = _logicalName(f.properties);
      if (name == null || f.id == null) continue;
      out[name] = _Remote(f.id!, f.name ?? '', f.parents ?? const [], f.version, true, f.properties ?? const {});
    }
    _Remote? index;
    final top = await _listAll(api, "'${_q(root)}' in parents and trashed = false");
    for (final f in top) {
      final name = f.name ?? '';
      if (f.id == null) continue;
      if (name == indexName) {
        index = _Remote(f.id!, name, f.parents ?? const [], f.version, false);
      } else if (f.mimeType != folderMime &&
          _logicalName(f.properties) == null &&
          _internalName.hasMatch(name) &&
          !out.containsKey(name)) {
        // File delle versioni precedenti, ancora con il nome interno.
        out[name] = _Remote(f.id!, name, f.parents ?? const [], f.version, false);
      }
    }
    return (out, index);
  }

  /// Tutte le cartelle dentro l'archivio (come percorsi), comprese quelle
  /// vuote o create a mano su Drive. Non le cartelle di servizio
  /// ("Da importare", "Backup indice", "Cestino").
  Future<List<List<String>>> listFolderTree({required String? folderId}) => _withApi((api) async {
        final root = folderId ?? await _ownFolder(api);
        final skip = {folderKey(inboxFolderName), folderKey(backupFolderName), 'cestino', 'pdf-a'};
        final out = <List<String>>[];
        var level = <(String, List<String>)>[(root, const <String>[])];
        for (var depth = 0; depth < 10 && level.isNotEmpty && out.length < 3000; depth++) {
          final next = <(String, List<String>)>[];
          for (var i = 0; i < level.length; i += 25) {
            final chunk = level.sublist(i, i + 25 > level.length ? level.length : i + 25);
            final byId = {for (final (id, p) in chunk) id: p};
            final parents = chunk.map((e) => "'${_q(e.$1)}' in parents").join(' or ');
            for (final f in await _listAll(api, "($parents) and mimeType = '$folderMime' and trashed = false")) {
              final name = (f.name ?? '').trim();
              if (f.id == null || name.isEmpty) continue;
              final parent = (f.parents ?? const <String>[]).where(byId.containsKey).firstOrNull;
              if (parent == null) continue;
              if (depth == 0 && skip.contains(folderKey(name))) continue;
              final path = [...byId[parent]!, name];
              out.add(path);
              next.add((f.id!, path));
            }
          }
          level = next;
        }
        return out;
      });

  /// Cartella delle copie giornaliere dell'indice.
  static const String backupFolderName = 'Backup indice';

  static bool _validIndex(String raw) {
    if (raw.trim().isEmpty) return false;
    try {
      final j = jsonDecode(raw);
      return j is Map && j['documents'] is List;
    } catch (_) {
      return false;
    }
  }

  /// L'indice su Drive; se è vuoto o rovinato, l'ultima versione buona
  /// dalla cronologia delle versioni di Drive o dalle copie giornaliere.
  /// Null se non ce n'è nessuna (allora vale l'indice del telefono).
  Future<String?> _readIndex(drive.DriveApi api, String id, String root, void Function(String)? status) async {
    final raw = utf8.decode(await _download(api, id), allowMalformed: true);
    if (_validIndex(raw)) return raw;
    status?.call('Indice su Drive vuoto o rovinato: recupero dell\'ultima versione buona…');
    try {
      final revs = (await api.revisions.list(id, pageSize: 200, $fields: 'revisions(id,modifiedTime,size)')).revisions ??
          const <drive.Revision>[];
      final sorted = [...revs]..sort((a, b) => (b.modifiedTime ?? DateTime(0)).compareTo(a.modifiedTime ?? DateTime(0)));
      for (final r in sorted.take(40)) {
        if (r.id == null || (int.tryParse(r.size ?? '') ?? 1) == 0) continue;
        final media = await api.revisions.get(id, r.id!, downloadOptions: drive.DownloadOptions.fullMedia) as drive.Media;
        final bytes = <int>[];
        await for (final c in media.stream) {
          bytes.addAll(c);
        }
        final s = utf8.decode(bytes, allowMalformed: true);
        if (_validIndex(s)) return s;
      }
    } catch (_) {}
    try {
      final folder = await _findChildFolder(api, root, backupFolderName);
      if (folder != null) {
        final copies = await _listAll(api, "'${_q(folder)}' in parents and trashed = false");
        copies.sort((a, b) => (b.name ?? '').compareTo(a.name ?? ''));
        for (final c in copies) {
          if (c.id == null) continue;
          final s = utf8.decode(await _download(api, c.id!), allowMalformed: true);
          if (_validIndex(s)) return s;
        }
      }
    } catch (_) {}
    return null;
  }

  Future<String?> _findChildFolder(drive.DriveApi api, String parent, String name) async {
    final res = await api.files.list(
      q: "'${_q(parent)}' in parents and name = '${_q(name)}' and mimeType = '$folderMime' and trashed = false",
      spaces: 'drive',
      $fields: 'files(id)',
    );
    return (res.files ?? const <drive.File>[]).firstOrNull?.id;
  }

  /// Copia giornaliera dell'indice in "Backup indice" (copia fatta da Drive,
  /// niente da caricare). Si tengono le ultime 30.
  Future<void> _dailyBackup(drive.DriveApi api, String root, String indexId) async {
    final now = DateTime.now();
    final day = '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
    final name = 'paperdrive-index $day.json';
    var folder = await _findChildFolder(api, root, backupFolderName);
    folder ??= (await api.files.create(
      drive.File()
        ..name = backupFolderName
        ..mimeType = folderMime
        ..parents = [root],
      $fields: 'id',
    ))
        .id;
    if (folder == null) return;
    final copies = await _listAll(api, "'${_q(folder)}' in parents and trashed = false");
    if (copies.any((c) => c.name == name)) return;
    await api.files.copy(
      drive.File()
        ..name = name
        ..parents = [folder],
      indexId,
      $fields: 'id',
    );
    final old = copies.where((c) => (c.name ?? '').startsWith('paperdrive-index ')).toList()
      ..sort((a, b) => (b.name ?? '').compareTo(a.name ?? ''));
    for (final c in old.skip(29)) {
      if (c.id != null) await api.files.update(drive.File()..trashed = true, c.id!, $fields: 'id');
    }
  }

  Future<List<int>> _download(drive.DriveApi api, String id) async {
    final media = await api.files.get(
      id,
      downloadOptions: drive.DownloadOptions.fullMedia,
    ) as drive.Media;
    final bytes = <int>[];
    await for (final chunk in media.stream) {
      bytes.addAll(chunk);
    }
    return bytes;
  }

  drive.Media _media(List<int> bytes, String type) =>
      drive.Media(Stream.value(bytes), bytes.length, contentType: type);

  /// Toglie un file: va nel cestino di Drive (recuperabile per 30 giorni),
  /// mai eliminato per sempre. Se non è mio (archivio condiviso) lo toglie
  /// solo dalla cartella.
  Future<void> _remove(drive.DriveApi api, _Remote f) async {
    try {
      await api.files.update(drive.File()..trashed = true, f.id, $fields: 'id');
    } on drive.DetailedApiRequestError catch (e) {
      if (e.status == 404) return;
      if (e.status == 403) {
        try {
          await api.files.update(drive.File(), f.id, removeParents: f.parents.join(','));
        } catch (_) {}
        return;
      }
      rethrow;
    }
  }

  /// Cartelle già trovate o create durante questa sincronizzazione.
  final Map<String, String> _folders = {};

  /// Cartelle in creazione: due richieste insieme per la stessa cartella
  /// aspettano la stessa creazione invece di farne due (cartelle doppie).
  final Map<String, Future<String>> _creating = {};

  Future<String> _folderFor(drive.DriveApi api, String root, List<String> segments) async {
    var parent = root;
    var key = root;
    for (final seg in segments) {
      key = '$key/${folderKey(seg)}';
      final cached = _folders[key];
      if (cached != null) {
        parent = cached;
        continue;
      }
      final p = parent;
      final String id;
      try {
        id = await (_creating[key] ??= _findOrCreate(api, p, seg.trim()));
      } finally {
        // Anche se la creazione fallisce: la prossima volta si riprova.
        _creating.remove(key);
      }
      _folders[key] = id;
      parent = id;
    }
    return parent;
  }

  /// Nome confrontabile: senza spazi in più, maiuscole e accenti
  /// ("Via acacia " = "via Acacia").
  static String folderKey(String s) => normalize(s).replaceAll(RegExp(r'\s+'), ' ').trim();

  Future<String> _findOrCreate(drive.DriveApi api, String parent, String name) async {
    // Tutte le sottocartelle e confronto "largo": una cartella tua con uno
    // spazio in fondo o una maiuscola diversa è la stessa cartella.
    final res = await api.files.list(
      q: "'${_q(parent)}' in parents and mimeType = '$folderMime' and trashed = false",
      spaces: 'drive',
      orderBy: 'createdTime',
      pageSize: 1000,
      $fields: 'files(id,name)',
    );
    final key = folderKey(name);
    for (final f in res.files ?? const <drive.File>[]) {
      // La più vecchia vince (le doppie si uniscono con repairFolders).
      if (f.id != null && folderKey(f.name ?? '') == key) return f.id!;
    }
    final created = await api.files.create(
      drive.File()
        ..name = name
        ..mimeType = folderMime
        ..parents = [parent],
      $fields: 'id',
    );
    return created.id!;
  }

  /// Toglie [id] se è vuota, poi prova con la cartella che la contiene.
  Future<void> _trashIfEmptyUp(drive.DriveApi api, String id, String root, {Set<String> keep = const {}}) async {
    var cur = id;
    for (var depth = 0; depth < 12 && cur != root; depth++) {
      if (keep.contains(cur)) return;
      final f = await api.files.get(cur, $fields: 'id,parents,trashed,mimeType') as drive.File;
      if (f.trashed == true || f.mimeType != folderMime) return;
      final inside = await api.files.list(
        q: "'${_q(cur)}' in parents and trashed = false",
        spaces: 'drive',
        pageSize: 1,
        $fields: 'files(id)',
      );
      if ((inside.files ?? const []).isNotEmpty) return;
      final up = (f.parents ?? const []).firstOrNull;
      // Solo dentro l'archivio.
      if (up == null || !await _insideRoot(api, up, root)) return;
      // Segnata: se per sbaglio conteneva un file, il file si recupera.
      await api.files.update(
        drive.File()
          ..trashed = true
          ..properties = {'pdAutoTrashed': '1'},
        cur,
        $fields: 'id',
      );
      _folders.removeWhere((_, v) => v == cur);
      cur = up;
    }
  }

  /// Il file sta in una cartella che l'app ha messo nel cestino da sola.
  Future<bool> _inAutoTrashedFolder(drive.DriveApi api, drive.File f) async {
    for (final p in f.parents ?? const <String>[]) {
      try {
        final folder = await api.files.get(p, $fields: 'id,properties,trashed') as drive.File;
        if ((folder.properties ?? const {})['pdAutoTrashed'] == '1') return true;
      } catch (_) {}
    }
    return false;
  }

  /// Crea su Drive la cartella [path] dell'archivio (e quelle sopra, se
  /// mancano). Se esiste già, anche scritta in modo diverso, usa quella.
  Future<void> createFolder({required String? folderId, required List<String> path}) => _withApi((api) async {
        if (path.isEmpty) return;
        final root = folderId ?? await _ownFolder(api);
        await _folderFor(api, root, path);
      });

  /// Mette nel cestino di Drive la cartella [path] dell'archivio, solo se è
  /// vuota (i file dell'app sono già stati spostati; un file tuo la fa
  /// restare). Vero se l'ha tolta.
  Future<bool> trashFolderIfEmpty({required String? folderId, required List<String> path, int attempts = 4}) =>
      _withApi((api) async {
        if (path.isEmpty) return false;
        var parent = folderId ?? await _ownFolder(api);
        for (final seg in path) {
          final res = await api.files.list(
            q: "'${_q(parent)}' in parents and mimeType = '$folderMime' and trashed = false",
            spaces: 'drive',
            orderBy: 'createdTime',
            pageSize: 1000,
            $fields: 'files(id,name)',
          );
          final match = (res.files ?? const <drive.File>[]).where((f) => f.id != null && folderKey(f.name ?? '') == folderKey(seg));
          if (match.isEmpty) return false;
          parent = match.first.id!;
        }
        // Vuota anche nelle sottocartelle: si controlla tutto l'albero.
        Future<bool> empty(String id) async {
          final inside = await _listAll(api, "'${_q(id)}' in parents and trashed = false");
          for (final f in inside) {
            if (f.mimeType != folderMime) return false;
            if (!await empty(f.id!)) return false;
          }
          return true;
        }

        // Drive mostra gli spostamenti appena fatti con qualche secondo di
        // ritardo: si ricontrolla un paio di volte prima di rinunciare.
        var ok = false;
        for (var attempt = 0; attempt < attempts && !ok; attempt++) {
          if (attempt > 0) await Future<void>.delayed(const Duration(seconds: 4));
          ok = await empty(parent);
        }
        if (!ok) return false;
        await api.files.update(drive.File()..trashed = true, parent, $fields: 'id');
        _folders.clear();
        return true;
      });

  /// Ripara le cartelle dell'archivio: unisce quelle con lo stesso nome
  /// nello stesso posto (spostando il contenuto nella più vecchia). Restituisce quante cartelle ha sistemato.
  /// [generated]: nomi di cartelle che crea l'app (categorie, persone,
  /// specialità…): se restano vuote si tolgono. Le altre cartelle vuote
  /// (tue, pronte da riempire) restano.
  Future<int> repairFolders({required String? folderId, Set<String> generated = const {}}) => _withApi((api) async {
        final root = folderId ?? await _ownFolder(api);
        _folders.clear();
        _generated = {for (final g in generated) folderKey(g)};
        return _repair(api, root, isRoot: true);
      });

  Set<String> _generated = const {};

  bool _isGenerated(String name) {
    final k = folderKey(name);
    return _generated.contains(k) ||
        RegExp(r'^(19|20)\d{2}$').hasMatch(k) ||
        RegExp(r'^\d{2} (gennaio|febbraio|marzo|aprile|maggio|giugno|luglio|agosto|settembre|ottobre|novembre|dicembre)$').hasMatch(k);
  }

  Future<int> _repair(drive.DriveApi api, String id, {bool isRoot = false}) async {
    var fixed = 0;
    var children = await _listAll(api, "'${_q(id)}' in parents and trashed = false");
    final byName = <String, List<drive.File>>{};
    for (final f in children) {
      if (f.mimeType != folderMime || f.id == null) continue;
      byName.putIfAbsent(folderKey(f.name ?? ''), () => []).add(f);
    }
    for (final group in byName.values) {
      if (group.length < 2) continue;
      // La più vecchia resta: le altre le passano tutto.
      final metas = <(drive.File, DateTime)>[];
      for (final f in group) {
        final m = await api.files.get(f.id!, $fields: 'id,createdTime') as drive.File;
        metas.add((f, m.createdTime ?? DateTime.now()));
      }
      metas.sort((x, y) => x.$2.compareTo(y.$2));
      final keeper = metas.first.$1.id!;
      for (final (extra, _) in metas.skip(1)) {
        final inside = await _listAll(api, "'${_q(extra.id!)}' in parents and trashed = false");
        for (final c in inside) {
          if (c.id == null) continue;
          // Per i file dell'archivio si aggiorna anche "dove l'ha messo
          // l'app", così lo spostamento non sembra una tua correzione.
          final props = c.properties ?? const <String, String?>{};
          final update = drive.File();
          if (props['pdDoc'] != null && props['pdParent'] == extra.id) {
            update.properties = {...props, 'pdParent': keeper};
          }
          await api.files.update(update, c.id!, addParents: keeper, removeParents: extra.id!, $fields: 'id');
        }
        await api.files.update(drive.File()..trashed = true, extra.id!, $fields: 'id');
        fixed++;
      }
    }
    if (fixed > 0) children = await _listAll(api, "'${_q(id)}' in parents and trashed = false");
    for (final f in children) {
      if (f.id == null || f.mimeType != folderMime) continue;
      final name = (f.name ?? '').trim().toLowerCase();
      if (isRoot && name == inboxFolderName.toLowerCase()) continue;
      fixed += await _repair(api, f.id!);
      // Vuota e con un nome dell'app (es. "Sanità/2026" dopo il passaggio a
      // "Persona/Sanità/2026"): si toglie. Le tue cartelle vuote restano.
      if (_isGenerated(f.name ?? '')) {
        final left = await _listAll(api, "'${_q(f.id!)}' in parents and trashed = false");
        if (left.isEmpty) {
          await api.files.update(drive.File()..trashed = true, f.id!, $fields: 'id');
          fixed++;
        }
      }
    }
    return fixed;
  }

  Map<String, String> _props(String root, Document d, bool archived, {String? name, String? parent, String? path}) => {
        'pdArchive': root,
        'pdDoc': d.id,
        'pdKind': archived ? 'arch' : 'orig',
        'pdRev': archived ? '${d.archiveRev}' : '${d.fileRev}',
        // Dove l'app l'ha messo: se su Drive cambia, l'ha cambiato l'utente.
        if (name != null) 'pdName': name,
        if (parent != null) 'pdParent': parent,
        if (path != null) 'pdPath': path,
      };

  /// Cache delle cartelle: id → (nome, cartella madre).
  final Map<String, (String, String?)> _folderInfo = {};

  /// Le cartelle dalla principale ([root], esclusa) fino a [id].
  Future<List<String>?> _pathFromRoot(drive.DriveApi api, String root, String id) async {
    final out = <String>[];
    var cur = id;
    for (var i = 0; i < 12; i++) {
      if (cur == root) return out.reversed.toList();
      var info = _folderInfo[cur];
      if (info == null) {
        final f = await api.files.get(cur, $fields: 'id,name,parents') as drive.File;
        info = (f.name ?? '', (f.parents ?? const []).firstOrNull);
        _folderInfo[cur] = info;
      }
      out.add(info.$1);
      if (info.$2 == null) return null; // fuori dall'archivio
      cur = info.$2!;
    }
    return null;
  }

  /// Dove deve stare un file su Drive: cartella e nome leggibile.
  Future<(String, String, String)> _placeOf(
    drive.DriveApi api,
    Archive a,
    String root,
    Document d,
    bool archived,
  ) async {
    final (folders, _) = drivePath(a, d);
    final name = driveFileName(a, d, archived: archived);
    final parent = a.config.organizeDrive ? await _folderFor(api, root, folders) : root;
    return (parent, name, _pathKey(a.config.organizeDrive ? folders : const []));
  }

  /// Impronta del percorso (le proprietà di Drive sono corte): serve a
  /// capire se l'utente ha spostato o rinominato una cartella intera.
  /// Le cartelle si confrontano come le cerca l'app ([folderKey]: senza
  /// accenti né spazi in più), così "Sanita" e "Sanità" sono la stessa.
  static String _pathKey(List<String> folders) =>
      md5.convert(utf8.encode(folders.map(folderKey).join('/'))).toString().substring(0, 16);

  /// Impronta delle versioni precedenti (per i file già su Drive).
  static String _pathKeyOld(List<String> folders) =>
      md5.convert(utf8.encode(folders.map((f) => f.trim().toLowerCase()).join('/'))).toString().substring(0, 16);

  /// La cartella sta dentro l'archivio (risalendo al massimo 12 livelli).
  final Map<String, bool> _inside = {};
  Future<bool> _insideRoot(drive.DriveApi api, String? folderId, String root) async {
    var id = folderId;
    final seen = <String>[];
    for (var i = 0; i < 12 && id != null; i++) {
      if (id == root) break;
      final known = _inside[id];
      if (known != null) {
        for (final s in seen) {
          _inside[s] = known;
        }
        return known;
      }
      seen.add(id);
      try {
        final f = await api.files.get(id, $fields: 'id,parents') as drive.File;
        id = (f.parents ?? const []).firstOrNull;
      } catch (_) {
        id = null;
      }
    }
    final ok = id == root;
    for (final s in seen) {
      _inside[s] = ok;
    }
    return ok;
  }

  /// Esegue la sincronizzazione completa e restituisce l'archivio unito.
  Future<SyncOutcome> sync(
    Archive local, {
    required String? folderId,
    void Function(String)? status,
    bool downloadMissing = true,
  }) =>
      _withApi((api) => _sync(api, local, folderId: folderId, status: status, downloadMissing: downloadMissing));

  Future<SyncOutcome> _sync(
    drive.DriveApi api,
    Archive local, {
    required String? folderId,
    void Function(String)? status,
    bool downloadMissing = true,
  }) async {
    status?.call('Connessione a Google Drive…');
    _folders.clear();
    _folderInfo.clear();
    final root = folderId ?? await _ownFolder(api);
    final drive.File info;
    try {
      info = await api.files.get(
        root,
        $fields: 'id,trashed,capabilities(canEdit),owners(emailAddress,displayName)',
      ) as drive.File;
    } on drive.DetailedApiRequestError catch (e) {
      if (e.status == 404) {
        throw Exception('La cartella dell\'archivio non è più accessibile. '
            'Forse la condivisione è stata tolta: apri "Utenti e condivisione".');
      }
      rethrow;
    }
    final canWrite = info.capabilities?.canEdit ?? true;
    // La cartella "Da importare" c'è sempre, così si vede subito su Drive.
    if (canWrite) {
      try {
        await _folderFor(api, root, [inboxFolderName]);
      } catch (_) {}
    }
    final owners = info.owners ?? const <drive.User>[];
    final ownerEmail = owners.isEmpty ? null : owners.first.emailAddress;

    var current = local;
    var lastRemote = <String>{};
    var uploaded = 0, removed = 0, organized = 0, learned = 0;
    final downloadedNames = <String>[];
    for (var attempt = 0; attempt < 3; attempt++) {
      var (remoteFiles, index) = await _remoteFiles(api, root);

      status?.call('Confronto degli archivi…');
      Archive remote = Archive();
      String? remoteRaw;
      if (index != null) {
        // Indice vuoto (0 KB) o rovinato: non si blocca tutto, si recupera
        // l'ultima versione buona (cronologia di Drive o copie di backup) e
        // poi si riscrive l'indice completo.
        remoteRaw = await _readIndex(api, index.id, root, status);
        if (remoteRaw != null) {
          remote = Archive.fromJson((jsonDecode(remoteRaw) as Map).cast<String, dynamic>());
        }
      }
      final (merged, _) = mergeArchives(current, remote);
      current = merged;

      // Documenti cestinati a mano su Drive: vanno nel cestino dell'app (il
      // file torna nella cartella "Cestino" dell'archivio, recuperabile).
      if (canWrite) {
        try {
          final trashed = await _listAll(
            api,
            "properties has { key='pdArchive' and value='${_q(root)}' } and trashed = true",
          );
          for (final f in trashed) {
           try {
            final name = _logicalName(f.properties);
            if (name == null || f.id == null || remoteFiles.containsKey(name)) continue;
            final d = merged.documents[docIdOfFile(name)];
            if (d == null || d.deleted || d.inTrash || !d.fileNames.contains(name)) continue;
            // Finito nel cestino insieme a una cartella tolta dall'app (che
            // la credeva vuota): non l'hai cancellato tu, si recupera.
            if (f.explicitlyTrashed == false && await _inAutoTrashedFolder(api, f)) {
              // Torna nella cartella principale (poi va al suo posto) e
              // non conta come spostamento fatto da te.
              await api.files.update(
                drive.File()
                  ..trashed = false
                  ..properties = {'pdParent': root},
                f.id!,
                addParents: root,
                removeParents: (f.parents ?? const <String>[]).join(','),
                $fields: 'id',
              );
              remoteFiles[name] = _Remote(
                f.id!,
                f.name ?? name,
                [root],
                f.version,
                true,
                {...?f.properties, 'pdParent': root},
              );
              continue;
            }
            // Spostato con "copia e cancella" (es. da computer): c'è una copia
            // con lo stesso nome? Allora è uno spostamento, non una cancellazione.
            // Vale solo una copia identica (stesso contenuto) che sta dentro
            // l'archivio: un file omonimo altrove non si tocca.
            drive.File? copy;
            for (final c in await _listAll(
              api,
              "name = '${_q(f.name ?? '')}' and trashed = false and mimeType != '$folderMime'",
            )) {
              if (c.id == null || (c.properties ?? const {})['pdDoc'] != null) continue;
              if (f.md5Checksum == null || c.md5Checksum != f.md5Checksum) continue;
              if (!await _insideRoot(api, (c.parents ?? const []).firstOrNull, root)) continue;
              copy = c;
              break;
            }
            if (copy != null) {
              final c = copy;
              final props = <String, String?>{...?f.properties};
              props['pdName'] ??= f.name;
              props['pdParent'] ??= (f.parents ?? const []).firstOrNull;
              await api.files.update(drive.File()..properties = props, c.id!, $fields: 'id');
              remoteFiles[name] = _Remote(c.id!, c.name ?? '', c.parents ?? const [], c.version, true, props);
              continue;
            }
            if (name != d.primaryFile) continue;
            await api.files.update(drive.File()..trashed = false, f.id!, $fields: 'id');
            remoteFiles[name] = _Remote(f.id!, f.name ?? '', f.parents ?? const [], f.version, true, f.properties ?? const {});
            d
              ..inTrash = true
              ..trashedAt = nowMs()
              ..log('Spostato nel cestino (cancellato su Google Drive)')
              ..touch();
            learned++;
           } catch (_) {
             // Un file che non si riesce a controllare non blocca gli altri.
           }
          }
        } catch (_) {}
      }

      // Spostamenti e nomi cambiati a mano su Drive: correzioni da imparare.
      // Prima dei caricamenti: un file nuovo dello stesso documento (es. il
      // PDF/A) va già nella cartella scelta da te, non in quella vecchia.
      final outside = <String>{};
      if (canWrite) {
        for (final d in merged.documents.values) {
          if (d.deleted) continue;
          // Il file che hai spostato può essere l'originale anche se nel
          // frattempo è pronta la versione PDF/A: si guardano tutti.
          _Remote? r;
          for (final n in {d.primaryFile, ...d.fileNames}) {
            final c = remoteFiles[n];
            if (c == null || !c.tagged) continue;
            final pn = c.props['pdName'], pp = c.props['pdParent'];
            if (pn == null || pp == null || c.parents.isEmpty) continue;
            r = c;
            if (c.name != pn || !c.parents.contains(pp)) break;
          }
          if (r == null) continue;
          final lastName = r.props['pdName'];
          final lastParent = r.props['pdParent'];
          if (lastName == null || lastParent == null || r.parents.isEmpty) continue;
          final renamed = r.name != lastName;
          final moved = !r.parents.contains(lastParent);
          try {
            // Cartella intera spostata o rinominata (es. "Lavori condominiali"
            // messa dentro "Via acacia"): il file è nella stessa
            // cartella di prima, ma il percorso è cambiato.
            List<String>? actual;
            var folderChanged = false;
            final lastPath = r.props['pdPath'];
            if (!moved && lastPath != null) {
              actual = await _pathFromRoot(api, root, r.parents.first);
              folderChanged = actual != null && _pathKey(actual) != lastPath && _pathKeyOld(actual) != lastPath;
            }
            if (!renamed && !moved && !folderChanged) continue;
            final folders = moved ? await _pathFromRoot(api, root, r.parents.first) : (folderChanged ? actual : null);
            if (moved && folders == null) {
              // Portato fuori dalla cartella dell'archivio: resta dove l'hai messo.
              outside.add(d.id);
              continue;
            }
            final before = d.toJson();
            final changes = applyFolderCorrection(
              merged,
              d,
              folders: folders,
              fileName: renamed ? r.name : null,
            );
            if (changes.isNotEmpty && logChanges(merged, before, d, via: 'Google Drive')) {
              d.touch();
              learned++;
            }
          } catch (_) {
            // Una cartella illeggibile non blocca la sincronizzazione.
          }
        }
      }

      // Cartelle in cui questa sincronizzazione mette dei file: non si
      // tolgono mai come "vuote" (Drive può mostrare i file nuovi in ritardo).
      final placed = <String>{};
      final plan = planFiles(
        merged,
        localFiles: await storage.localFileNames(),
        remoteFiles: remoteFiles.keys.toSet(),
        canWrite: canWrite,
        downloadMissing: downloadMissing,
      );

      var i = 0;
      for (final name in plan.upload) {
        i++;
        status?.call('Caricamento su Drive: $i di ${plan.upload.length}');
        final d = merged.documents[docIdOfFile(name)]!;
        final archived = name.contains('.archive');
        final (parent, driveName, pathKey) = await _placeOf(api, merged, root, d, archived);
        final bytes = await storage.docFile(name).readAsBytes();
        final created = await api.files.create(
          drive.File()
            ..name = driveName
            ..parents = [parent]
            ..properties = _props(root, d, archived, name: driveName, parent: parent, path: pathKey),
          uploadMedia: _media(bytes, 'application/pdf'),
          $fields: 'id,size',
        );
        // Dopo il caricamento il PDF può essere tolto dal telefono: prima si
        // controlla che su Drive sia arrivato intero.
        if (int.tryParse(created.size ?? '') != bytes.length) {
          await api.files.update(drive.File()..trashed = true, created.id!, $fields: 'id');
          throw StateError('"$driveName" non è arrivato intero su Drive (${created.size} di ${bytes.length} byte)');
        }
        remoteFiles[name] = _Remote(created.id!, driveName, [parent], null, true);
        placed.add(parent);
        uploaded++;
      }

      i = 0;
      for (final name in plan.download) {
        i++;
        status?.call('Download da Drive: $i di ${plan.download.length}');
        final bytes = await _download(api, remoteFiles[name]!.id);
        final target = storage.docFile(name);
        final tmp = File('${target.path}.part');
        await tmp.writeAsBytes(bytes, flush: true);
        await tmp.rename(target.path);
        downloadedNames.add(name);
      }

      for (final name in plan.deleteRemote) {
        await _remove(api, remoteFiles.remove(name)!);
        removed++;
      }
      for (final name in plan.deleteLocal) {
        final f = storage.docFile(name);
        if (await f.exists()) await f.delete();
        final owner = merged.documents[docIdOfFile(name)];
        if (owner == null || owner.deleted) {
          final thumb = storage.thumbFile(docIdOfFile(name));
          if (await thumb.exists()) await thumb.delete();
        }
        removed++;
      }

      // Ogni file nella sua cartella (categoria/anno) e con il nome giusto.
      // Le cartelle da cui l'app toglie un file si ricordano: se restano
      // vuote vanno nel cestino (es. dopo una correzione fatta nell'app).
      final leftBehind = <String>{};
      if (canWrite) {
        for (final d in merged.documents.values) {
          if (d.deleted || outside.contains(d.id)) continue;
          for (final name in d.fileNames) {
            final r = remoteFiles[name];
            if (r == null) continue;
            final archived = name.contains('.archive');
            final (parent, driveName, pathKey) = await _placeOf(api, merged, root, d, archived);
            final moved = !(r.parents.length == 1 && r.parents.first == parent);
            if (r.name == driveName && !moved && r.tagged &&
                r.props['pdName'] == driveName && r.props['pdParent'] == parent && r.props['pdPath'] == pathKey) {
              continue;
            }
            status?.call('Archiviazione: $driveName');
            try {
              await api.files.update(
                drive.File()
                  ..name = driveName
                  ..properties = _props(root, d, archived, name: driveName, parent: parent, path: pathKey),
                r.id,
                addParents: moved ? parent : null,
                removeParents: moved && r.parents.isNotEmpty ? r.parents.join(',') : null,
                $fields: 'id',
              );
              if (moved) {
                leftBehind.addAll(r.parents.where((p) => p != root));
                placed.add(parent);
              }
              organized++;
            } on drive.DetailedApiRequestError catch (e) {
              // File di un'altra persona che non posso spostare: resta dov'è.
              if (e.status != 403) rethrow;
            }
          }
        }
      }

      // Cartelle rimaste vuote dopo gli spostamenti: nel cestino di Drive,
      // risalendo finché la cartella sopra è vuota (mai la cartella
      // principale dell'archivio, mai una cartella con dentro altro).
      // Cartelle che contengono ancora file noti all'inizio della
      // sincronizzazione (e non spostati): non sono vuote.
      final stillUsed = <String>{...placed};
      for (final f in remoteFiles.values) {
        stillUsed.addAll(f.parents);
      }
      for (final id in leftBehind) {
        try {
          await _trashIfEmptyUp(api, id, root, keep: stillUsed);
        } catch (_) {
          // Una cartella che non si riesce a controllare resta.
        }
      }

      // La vecchia cartella "PDF-A" (v0.13): rimasta vuota, si toglie.
      if (canWrite && attempt == 0) {
        try {
          final old = await _listAll(
            api,
            "'${_q(root)}' in parents and name = '$pdfaFolderName' and mimeType = '$folderMime' and trashed = false",
          );
          for (final f in old) {
            if (f.id != null) await _trashIfEmpty(api, f.id!);
          }
        } catch (_) {}
      }
      lastRemote = remoteFiles.keys.toSet();
      final mergedRaw = jsonEncode(merged.toJson());
      if (!canWrite || mergedRaw == remoteRaw) break;

      if (index != null) {
        // Qualcun altro ha aggiornato l'indice nel frattempo? Si riunisce.
        final now = await api.files.get(index.id, $fields: 'version') as drive.File;
        if (now.version != index.version && attempt < 2) {
          status?.call('Indice aggiornato da un altro dispositivo, nuova unione…');
          continue;
        }
      }
      status?.call('Salvataggio dell\'indice su Drive…');
      final bytes = utf8.encode(mergedRaw);
      // Si controlla che su Drive sia arrivato tutto (stessa dimensione):
      // un caricamento interrotto non deve lasciare un indice vuoto.
      for (var tries = 0;; tries++) {
        final drive.File saved;
        if (index == null) {
          saved = await api.files.create(
            drive.File()
              ..name = indexName
              ..parents = [root],
            uploadMedia: _media(bytes, 'application/json'),
            $fields: 'id,size',
          );
          if (saved.id != null) index = _Remote(saved.id!, indexName, [root], null, false);
        } else {
          saved = await api.files.update(
            drive.File(),
            index.id,
            uploadMedia: _media(bytes, 'application/json'),
            $fields: 'id,size',
          );
        }
        if (int.tryParse(saved.size ?? '') == bytes.length) break;
        if (tries >= 2) throw StateError('Indice su Drive non salvato per intero (${saved.size} di ${bytes.length} byte)');
      }
      // Una copia al giorno nella cartella "Backup indice" (le ultime 30).
      try {
        await _dailyBackup(api, root, index!.id);
      } catch (_) {}
      break;
    }

    return SyncOutcome(
      archive: current,
      uploaded: uploaded,
      downloaded: downloadedNames.length,
      removed: removed,
      organized: organized,
      learned: learned,
      folderId: root,
      canEdit: canWrite,
      ownerEmail: ownerEmail,
      downloadedNames: downloadedNames,
      remoteNames: lastRemote,
    );
  }

  Future<_Remote?> _find(drive.DriveApi api, String root, String logical) async {
    final (files, _) = await _remoteFiles(api, root);
    return files[logical];
  }

  /// Scarica un singolo PDF che manca sul telefono.
  Future<bool> fetchFile(String fileName, {required String? folderId}) =>
      _withApi((api) async {
        final root = folderId ?? await _ownFolder(api);
        final f = await _find(api, root, fileName);
        if (f == null) return false;
        final bytes = await _download(api, f.id);
        await _writeWhole(storage.docFile(fileName), bytes);
        return true;
      });

  /// Il file compare solo quando è completo: un download interrotto non
  /// deve sembrare il documento intero.
  static Future<void> _writeWhole(File target, List<int> bytes) async {
    final part = File('${target.path}.part');
    await part.writeAsBytes(bytes, flush: true);
    await part.rename(target.path);
  }

  /// Scarica diversi PDF nella cartella [dir] (per il backup). Restituisce
  /// quelli riusciti.
  Future<Set<String>> fetchFiles(
    List<String> names, {
    required String? folderId,
    required String dir,
    void Function(int done)? progress,
  }) =>
      _withApi((api) async {
        final root = folderId ?? await _ownFolder(api);
        final (files, _) = await _remoteFiles(api, root);
        final ok = <String>{};
        var n = 0;
        for (final name in names) {
          final f = files[name];
          if (f != null) {
            for (var attempt = 0; attempt < 2; attempt++) {
              try {
                await _writeWhole(File('$dir/$name'), await _download(api, f.id));
                ok.add(name);
                break;
              } catch (_) {
                // Un file che non si scarica non ferma gli altri.
              }
            }
          }
          progress?.call(++n);
        }
        return ok;
      });

  // ------------------------------------------------------------------
  // Cartella di importazione ("Da importare")

  /// I file nella cartella "Da importare" (e sottocartelle), con le
  /// cartelle in cui stanno. La cartella viene creata se manca.
  Future<List<InboxFile>> listInbox({required String? folderId}) => _withApi((api) async {
        final root = folderId ?? await _ownFolder(api);
        final inbox = await _folderFor(api, root, [inboxFolderName]);
        final out = <InboxFile>[];
        Future<void> walk(String id, List<String> path) async {
          final items = await _listAll(api, "'${_q(id)}' in parents and trashed = false");
          for (final f in items) {
            if (f.id == null) continue;
            if (f.mimeType == folderMime) {
              if (path.length < 8) await walk(f.id!, [...path, f.name ?? '']);
            } else if ((f.properties ?? const {})['pdDoc'] == null) {
              // I file dell'archivio rimessi qui non si importano di nuovo:
              // la sincronizzazione li riporta al loro posto.
              out.add(InboxFile(f.id!, f.name ?? 'documento', path, mimeType: f.mimeType));
            }
          }
        }

        await walk(inbox, const []);
        out.sort((x, y) => '${x.folders.join('/')}/${x.name}'.compareTo('${y.folders.join('/')}/${y.name}'));
        return out;
      });

  Future<Uint8List> downloadInboxFile(String id) =>
      _withApi((api) async => Uint8List.fromList(await _download(api, id)));

  /// Converte in PDF con Google Drive un documento Office (Word, Excel,
  /// PowerPoint, OpenDocument, RTF, HTML, CSV) o un documento nativo di
  /// Google. Con [fileId] usa il file già su Drive, altrimenti carica
  /// [bytes] come copia temporanea. La copia viene poi cancellata.
  Future<Uint8List> convertToPdf({
    required String name,
    String? fileId,
    String? mimeType,
    List<int>? bytes,
    required String? folderId,
  }) =>
      _withApi((api) async {
        if (fileId != null && isGoogleNative(mimeType)) {
          return _export(api, fileId);
        }
        final target = googleTypeFor(name);
        if (target == null) throw Exception('Formato non convertibile: $name');
        String tmp;
        if (fileId != null) {
          final copy = await api.files.copy(
            drive.File()
              ..name = 'paperdrive-conversione $name'
              ..mimeType = target,
            fileId,
            $fields: 'id',
          );
          tmp = copy.id!;
        } else {
          final root = folderId ?? await _ownFolder(api);
          final created = await api.files.create(
            drive.File()
              ..name = 'paperdrive-conversione $name'
              ..mimeType = target
              ..parents = [root],
            uploadMedia: _media(bytes ?? const [], sourceMimeType(name)),
            $fields: 'id',
          );
          tmp = created.id!;
        }
        try {
          return await _export(api, tmp);
        } finally {
          try {
            await api.files.delete(tmp);
          } catch (_) {}
        }
      });

  Future<Uint8List> _export(drive.DriveApi api, String id) async {
    final media = await api.files.export(
      id,
      'application/pdf',
      downloadOptions: drive.DownloadOptions.fullMedia,
    ) as drive.Media;
    final out = <int>[];
    await for (final chunk in media.stream) {
      out.addAll(chunk);
    }
    return Uint8List.fromList(out);
  }

  /// Sposta il file importato nel cestino di Drive (recuperabile per 30 giorni).
  Future<void> trashInboxFile(String id) => _withApi((api) async {
        try {
          await api.files.update(drive.File()..trashed = true, id);
        } on drive.DetailedApiRequestError catch (e) {
          if (e.status != 404) rethrow;
        }
      });

  /// Cestina [id] e le sue sottocartelle se non contengono file.
  Future<bool> _trashIfEmpty(drive.DriveApi api, String id) async {
    final items = await _listAll(api, "'${_q(id)}' in parents and trashed = false");
    var empty = true;
    for (final f in items) {
      if (f.id == null) continue;
      if (f.mimeType == folderMime && await _trashIfEmpty(api, f.id!)) continue;
      empty = false;
    }
    if (empty) await api.files.update(drive.File()..trashed = true, id, $fields: 'id');
    return empty;
  }

  /// Toglie le sottocartelle rimaste vuote in "Da importare".
  Future<void> cleanInbox({required String? folderId}) => _withApi((api) async {
        final root = folderId ?? await _ownFolder(api);
        final inbox = await _folderFor(api, root, [inboxFolderName]);
        Future<bool> clean(String id, {bool top = false}) async {
          final items = await _listAll(api, "'${_q(id)}' in parents and trashed = false");
          var empty = true;
          for (final f in items) {
            if (f.id == null) continue;
            if (f.mimeType == folderMime && await clean(f.id!)) continue;
            empty = false;
          }
          if (empty && !top) {
            try {
              await api.files.update(drive.File()..trashed = true, id);
            } catch (_) {
              return false;
            }
          }
          return empty;
        }

        await clean(inbox, top: true);
      });

  // ------------------------------------------------------------------
  // Condivisione

  Future<String> ownFolderId() => _withApi(_ownFolder);

  /// Cartelle condivise con me (di solito l'archivio Paperdrive di un altro).
  Future<List<SharedFolder>> sharedFolders() => _withApi((api) async {
        final res = await api.files.list(
          q: "sharedWithMe and mimeType = '$folderMime' and trashed = false",
          spaces: 'drive',
          pageSize: 200,
          $fields: 'files(id,name,owners(emailAddress,displayName))',
        );
        final out = <SharedFolder>[];
        for (final f in res.files ?? const <drive.File>[]) {
          final o = (f.owners ?? const <drive.User>[]);
          final owner = o.isEmpty ? '' : (o.first.displayName ?? o.first.emailAddress ?? '');
          out.add(SharedFolder(f.id!, f.name ?? '', owner));
        }
        out.sort((a, b) {
          final pa = a.name.toLowerCase().contains('paperdrive') ? 0 : 1;
          final pb = b.name.toLowerCase().contains('paperdrive') ? 0 : 1;
          return pa != pb ? pa.compareTo(pb) : a.name.compareTo(b.name);
        });
        return out;
      });

  Future<List<DriveMember>> members(String? folderId) => _withApi((api) async {
        final folder = folderId ?? await _ownFolder(api);
        final res = await api.permissions.list(
          folder,
          $fields: 'permissions(id,emailAddress,displayName,role,type)',
        );
        return [
          for (final p in res.permissions ?? const <drive.Permission>[])
            DriveMember(
              permissionId: p.id ?? '',
              email: p.emailAddress ?? '',
              name: p.displayName ??
                  p.emailAddress ??
                  (p.type == 'anyone' ? 'Chiunque abbia il link' : ''),
              role: p.role ?? '',
              type: p.type ?? '',
            ),
        ];
      });

  /// Invita una persona (riceve un'email da Google).
  Future<void> invite(String? folderId, String email, {required bool canEdit, String? message}) =>
      _withApi((api) async {
        final folder = folderId ?? await _ownFolder(api);
        await api.permissions.create(
          drive.Permission()
            ..type = 'user'
            ..role = canEdit ? 'writer' : 'reader'
            ..emailAddress = email.trim(),
          folder,
          sendNotificationEmail: true,
          emailMessage: message,
        );
      });

  Future<void> setRole(String? folderId, String permissionId, {required bool canEdit}) =>
      _withApi((api) async {
        final folder = folderId ?? await _ownFolder(api);
        await api.permissions.update(
          drive.Permission()..role = canEdit ? 'writer' : 'reader',
          folder,
          permissionId,
        );
      });

  Future<void> removeMember(String? folderId, String permissionId) => _withApi((api) async {
        final folder = folderId ?? await _ownFolder(api);
        await api.permissions.delete(folder, permissionId);
      });

  /// Crea un link pubblico (chiunque abbia il link può vedere) per un file.
  Future<String> createPublicLink(String? folderId, String fileName) => _withApi((api) async {
        final root = folderId ?? await _ownFolder(api);
        final f = await _find(api, root, fileName);
        if (f == null) {
          throw Exception('Il file non è ancora su Drive: sincronizza e riprova.');
        }
        await api.permissions.create(
          drive.Permission()
            ..type = 'anyone'
            ..role = 'reader',
          f.id,
        );
        final meta = await api.files.get(f.id, $fields: 'webViewLink') as drive.File;
        return meta.webViewLink ?? 'https://drive.google.com/file/d/${f.id}/view';
      });

  Future<void> revokePublicLink(String? folderId, String fileName) => _withApi((api) async {
        final root = folderId ?? await _ownFolder(api);
        final f = await _find(api, root, fileName);
        if (f == null) return;
        final perms = await api.permissions.list(f.id, $fields: 'permissions(id,type)');
        for (final p in perms.permissions ?? const <drive.Permission>[]) {
          if (p.type == 'anyone' && p.id != null) {
            await api.permissions.delete(f.id, p.id!);
          }
        }
      });
}
