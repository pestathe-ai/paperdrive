import 'dart:io';

import 'package:file_picker/file_picker.dart' show FilePicker;
import 'package:material_ui/material_ui.dart';

import '../core/amounts.dart' show amountFor;
import '../core/assistant.dart' show DocQuestion, euro;
import '../core/models.dart';
import '../core/search.dart' show snippet;
import '../core/text_utils.dart' show folderKey;
import '../services/import_queue.dart' show QueueItem;
import '../state/app_state.dart';
import 'ask_screen.dart';
import 'backup_screen.dart';
import 'document_screen.dart';
import 'drive_import_screen.dart';
import 'filter_sheet.dart';
import 'folder_picker.dart';
import 'mail_screen.dart';
import 'manage_screen.dart';
import 'organize_screen.dart';
import 'questions_screen.dart';
import 'settings_screen.dart';
import 'sharing_screen.dart';
import 'trash_screen.dart';
import 'workflows_screen.dart';
import 'widgets.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  DocumentFilter filter = DocumentFilter();
  String? activeViewId;
  final searchCtrl = TextEditingController();
  final Set<String> selected = {};

  /// Scheda: 0 Da sistemare, 3 Da pagare, 1 Archivio (a cartelle), 2 Recenti.
  int? tab;

  /// Cartella aperta nell'archivio.
  List<String> folder = const [];

  /// Cartelle da cui sei tornato indietro (per "avanti" con lo swipe).
  final List<List<String>> _forward = [];

  void _openFolder(List<String> f) => setState(() {
        _forward.clear();
        folder = f;
      });

  void _folderUp() {
    if (folder.isEmpty) return;
    setState(() {
      _forward.add(folder);
      folder = folder.sublist(0, folder.length - 1);
    });
  }

  AppState? _app;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_app == null) {
      _app = AppScope.read(context);
      _app!.shareResults.addListener(_onShared);
    }
  }

  void _onShared() {
    final msgs = _app?.shareResults.value;
    if (msgs == null || msgs.isEmpty || !mounted) return;
    showMessage(context, msgs.join('\n'));
    _app!.shareResults.value = null;
  }

  @override
  void dispose() {
    _app?.shareResults.removeListener(_onShared);
    searchCtrl.dispose();
    super.dispose();
  }

  void setFilter(DocumentFilter f, {String? viewId}) {
    setState(() {
      filter = f;
      activeViewId = viewId;
      searchCtrl.text = f.query;
      selected.clear();
    });
  }

  /// [toPay]: i documenti aggiunti vanno subito in "Da pagare".
  Future<void> add(bool scan, {bool toPay = false}) async {
    final app = AppScope.read(context);
    final before = app.archive.documents.keys.toSet();
    try {
      final msgs = scan ? await app.scanDocument(toPay: toPay) : await app.importFiles();
      final added = [
        for (final d in app.archive.activeDocuments)
          if (!before.contains(d.id)) d,
      ];
      if (!mounted) return;
      if (toPay && added.isNotEmpty) {
        setState(() => tab = 3);
        showMessage(context, added.length == 1 ? 'In "Da pagare"' : '${added.length} documenti in "Da pagare"');
        return;
      }
      if (msgs.isEmpty && added.isEmpty) return;
      // Dopo una scansione: un tocco per metterlo in "Da pagare".
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(msgs.isEmpty ? 'Aggiunto' : (msgs.length == 1 ? msgs.first : msgs.join('\n'))),
        duration: const Duration(seconds: 6),
        action: added.isEmpty || app.readOnly
            ? null
            : SnackBarAction(
                label: 'Da pagare',
                onPressed: () {
                  for (final d in added) {
                    app.setToPay(d, true);
                  }
                  if (mounted) setState(() => tab = 3);
                },
              ),
      ));
    } catch (e) {
      if (mounted) showMessage(context, 'Errore: $e');
    }
  }

  void showAddSheet() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (c) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.document_scanner_outlined),
              title: const Text('Scansiona documento'),
              subtitle: const Text('Fotocamera con ritaglio automatico e OCR'),
              onTap: () {
                Navigator.pop(c);
                add(true);
              },
            ),
            ListTile(
              leading: const Icon(Icons.payments_outlined),
              title: const Text('Scansiona un documento da pagare'),
              subtitle: const Text('Resta sul telefono in "Da pagare" finché non lo paghi'),
              onTap: () {
                Navigator.pop(c);
                add(true, toPay: true);
              },
            ),
            ListTile(
              leading: const Icon(Icons.upload_file),
              title: const Text('Importa PDF o immagini'),
              subtitle: const Text('Dal telefono, da Drive o da altre app'),
              onTap: () {
                Navigator.pop(c);
                add(false);
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Future<void> sync() async {
    final app = AppScope.read(context);
    if (!app.settings.driveEnabled) {
      await Navigator.push(context, MaterialPageRoute(builder: (_) => const SettingsScreen()));
      return;
    }
    try {
      final r = await app.syncNow();
      if (mounted) showMessage(context, r);
    } catch (e) {
      if (mounted) showMessage(context, 'Sincronizzazione non riuscita: $e');
    }
  }

  Future<void> saveView() async {
    final app = AppScope.read(context);
    final name = await askText(context, title: 'Salva vista', label: 'Nome della vista');
    if (name == null || name.isEmpty) return;
    final v = SavedView(name: name, filter: filter.copy());
    app.saveView(v);
    setState(() => activeViewId = v.id);
  }

  // ---------------------------------------------------------------- selezione

  List<Document> selectedDocs(AppState app) =>
      selected.map((id) => app.archive.documents[id]).whereType<Document>().toList();

  Future<void> bulk(String action) async {
    final app = AppScope.read(context);
    final docs = selectedDocs(app);
    if (docs.isEmpty) return;
    switch (action) {
      case 'tag':
        final tags = await pickTags(context, {});
        if (tags == null) return;
        for (final t in tags) {
          app.bulkAddTag(docs, t);
        }
      case 'untag':
        final tags = await pickTags(context, {});
        if (tags == null) return;
        for (final t in tags) {
          app.bulkRemoveTag(docs, t);
        }
      case 'corr':
        if (!mounted) return;
        final r = await pickCorrespondent(context, null);
        if (r != null) app.bulkSetCorrespondent(docs, r.id);
      case 'type':
        final r = await pickType(context, null);
        if (r != null) app.bulkSetType(docs, r.id);
      case 'path':
        final paths = app.archive.activeStoragePaths;
        final chosen = await showDialog<String>(
          context: context,
          builder: (c) => SimpleDialog(
            title: const Text('Percorso di archiviazione'),
            children: [
              SimpleDialogOption(
                onPressed: () => Navigator.pop(c, ''),
                child: const Text('Predefinito (impostazioni)'),
              ),
              for (final p in paths)
                SimpleDialogOption(onPressed: () => Navigator.pop(c, p.id), child: Text(p.name)),
            ],
          ),
        );
        if (chosen == null) return;
        app.bulkSetStoragePath(docs, chosen.isEmpty ? null : chosen);
      case 'retitle':
        final n = app.reapplyRules(docs, overwrite: true, retitle: true);
        if (mounted) showMessage(context, 'Riclassificati e rinominati: $n documenti');
      case 'merge':
        if (docs.length < 2) {
          showMessage(context, 'Seleziona almeno 2 documenti');
          return;
        }
        final trash = await confirm(context,
            title: 'Unire ${docs.length} documenti?',
            message: 'Nell\'ordine in cui li hai selezionati. Spostare gli originali nel cestino?',
            ok: 'Sì, sposta nel cestino');
        try {
          final nd = await app.mergeDocuments(docs, trashOriginals: trash);
          if (mounted && nd != null) showMessage(context, 'Creato: ${nd.title}');
        } catch (e) {
          if (mounted) showMessage(context, 'Errore: $e');
        }
      case 'reviewed':
        app.markReviewed(docs);
      case 'rules':
        final n = app.reapplyRules(docs);
        if (mounted) showMessage(context, 'Regole applicate: $n documenti aggiornati');
      case 'all':
        setState(() => selected.addAll(app.query(filter).map((d) => d.id)));
        return;
      case 'trash':
        final ok = await confirm(context,
            title: 'Spostare ${docs.length} documenti nel cestino?', ok: 'Sposta', danger: true);
        if (!ok) return;
        app.moveToTrash(docs);
    }
    setState(selected.clear);
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    if (!app.ready) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    var docs = app.query(filter);
    // Recenti: dal più nuovo caricato (non per data del documento).
    if (tab == 2 && filter.isEmpty && activeViewId == null) {
      docs = [...docs]..sort((x, y) => y.added.compareTo(x.added));
    }
    final selecting = selected.isNotEmpty;
    final views = app.archive.activeViews.where((v) => v.showOnHome).toList();
    final toFix = app.toReview;
    tab ??= toFix.isEmpty ? 1 : 0;
    final filterActive = filter.tagIds.isNotEmpty ||
        filter.excludedTagIds.isNotEmpty ||
        filter.correspondentId != null ||
        filter.typeId != null ||
        filter.from != null ||
        filter.to != null ||
        filter.inboxOnly ||
        filter.untaggedOnly ||
        filter.mineOnly;

    final searching = filter.query.isNotEmpty || filterActive || activeViewId != null;
    // Indietro nell'archivio a cartelle: prima si risale di cartella.
    final inFolder = !searching && tab == 1 && folder.isNotEmpty;
    return PopScope(
      canPop: !selecting && !inFolder,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (selecting) {
          setState(selected.clear);
        } else {
          _folderUp();
        }
      },
      child: Scaffold(
        drawer: selecting ? null : _drawer(app),
        appBar: selecting
            ? AppBar(
                leading: IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => setState(selected.clear),
                ),
                title: Text('${selected.length} selezionati'),
                actions: [
                  IconButton(
                    tooltip: 'Aggiungi tag',
                    icon: const Icon(Icons.label_outline),
                    onPressed: () => bulk('tag'),
                  ),
                  IconButton(
                    tooltip: 'Esaminati',
                    icon: const Icon(Icons.done_all),
                    onPressed: () => bulk('reviewed'),
                  ),
                  IconButton(
                    tooltip: 'Cestino',
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () => bulk('trash'),
                  ),
                  PopupMenuButton<String>(
                    onSelected: bulk,
                    itemBuilder: (_) => const [
                      PopupMenuItem(value: 'all', child: Text('Seleziona tutti')),
                      PopupMenuItem(value: 'untag', child: Text('Togli tag')),
                      PopupMenuItem(value: 'corr', child: Text('Imposta corrispondente')),
                      PopupMenuItem(value: 'type', child: Text('Imposta tipo')),
                      PopupMenuItem(value: 'rules', child: Text('Applica regole automatiche')),
                      PopupMenuItem(value: 'retitle', child: Text('Riclassifica e rinomina')),
                      PopupMenuItem(value: 'path', child: Text('Imposta percorso di archiviazione')),
                      PopupMenuItem(value: 'merge', child: Text('Unisci in un documento')),
                    ],
                  ),
                ],
              )
            : AppBar(
                backgroundColor: brandBlue,
                foregroundColor: Colors.white,
                titleSpacing: 4,
                title: const BrandTitle(),
                // Il tetto arancio dell'icona, come filo sotto la barra.
                bottom: const PreferredSize(
                  preferredSize: Size.fromHeight(3),
                  child: ColoredBox(color: brandOrange, child: SizedBox(height: 3, width: double.infinity)),
                ),
                actions: [
                  IconButton(
                    tooltip: 'Chiedi',
                    icon: const Icon(Icons.auto_awesome),
                    onPressed: () => Navigator.push(
                      context,
                      MaterialPageRoute(builder: (_) => const AskScreen()),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Sincronizza',
                    onPressed: app.syncing ? null : sync,
                    icon: app.syncing
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(app.settings.driveEnabled
                            ? (app.settings.lastSyncError == null
                                ? Icons.cloud_done_outlined
                                : Icons.cloud_off_outlined)
                            : Icons.cloud_outlined),
                  ),
                ],
              ),
        bottomNavigationBar: selecting || searching ? null : _nav(app, toFix.length, app.toPay.length),
        floatingActionButton: selecting || app.readOnly
            ? null
            : FloatingActionButton.extended(
                onPressed: app.busy == null ? showAddSheet : null,
                icon: const Icon(Icons.add),
                label: const Text('Aggiungi'),
              ),
        body: Column(
          children: [
            if (!app.readOnly && app.questions.isNotEmpty)
              Material(
                color: brandOrange.withValues(alpha: 0.15),
                child: ListTile(
                  dense: true,
                  leading: const Icon(Icons.help_outline, color: brandOrange),
                  title: Text(app.questions.length == 1
                      ? 'Ho un dubbio su 1 documento'
                      : 'Ho un dubbio su ${app.questions.length} documenti'),
                  subtitle: const Text('Rispondi con un tocco, così imparo'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const QuestionsScreen()),
                  ),
                ),
              ),
            if (app.readOnly)
              Material(
                color: Theme.of(context).colorScheme.tertiaryContainer,
                child: const ListTile(
                  dense: true,
                  leading: Icon(Icons.visibility_outlined),
                  title: Text('Archivio condiviso in sola lettura'),
                ),
              ),
            if (app.busy != null || app.syncStatus != null)
              Material(
                color: Theme.of(context).colorScheme.secondaryContainer,
                child: Column(
                  children: [
                    const LinearProgressIndicator(minHeight: 2),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              app.busy ?? app.syncStatus ?? '',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
              child: SearchBar(
                controller: searchCtrl,
                hintText: 'Cerca nei documenti',
                leading: const Icon(Icons.search),
                elevation: const WidgetStatePropertyAll(0),
                onChanged: (v) => setState(() {
                  filter.query = v;
                  activeViewId = null;
                }),
                trailing: [
                  if (searchCtrl.text.isNotEmpty)
                    IconButton(
                      icon: const Icon(Icons.clear),
                      onPressed: () => setState(() {
                        searchCtrl.clear();
                        filter.query = '';
                      }),
                    ),
                  if ((searchCtrl.text.isNotEmpty || filterActive) && activeViewId == null)
                    IconButton(
                      tooltip: 'Salva questa ricerca',
                      icon: const Icon(Icons.bookmark_add_outlined),
                      onPressed: saveView,
                    ),
                  IconButton(
                    tooltip: 'Filtri',
                    icon: Badge(
                      isLabelVisible: filterActive,
                      smallSize: 8,
                      child: const Icon(Icons.tune),
                    ),
                    onPressed: () async {
                      final f = await showFilterSheet(context, filter);
                      if (f != null) setFilter(f..query = searchCtrl.text);
                    },
                  ),
                ],
              ),
            ),
            if (searching || tab == 2)
              SizedBox(
                height: 48,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  children: [
                    _viewChip('Tutti', activeViewId == null && filter.isEmpty,
                        () => setFilter(DocumentFilter())),
                    for (final v in views)
                      _viewChip(v.name, activeViewId == v.id,
                          () => setFilter(v.filter.copy(), viewId: v.id)),
                  ],
                ),
              ),
            Expanded(
              child: searching || tab == 2
                  ? _list(app, docs, byAdded: !searching && tab == 2)
                  : tab == 0
                      ? _toFix(app, toFix)
                      : tab == 3
                          ? _toPay(app)
                          : _archive(app),
            ),
          ],
        ),
      ),
    );
  }

  Widget _viewChip(String label, bool active, VoidCallback onTap) => Padding(
        padding: const EdgeInsets.only(right: 6),
        child: ChoiceChip(
          label: Text(label),
          selected: active,
          onSelected: (_) => onTap(),
        ),
      );

  Widget _docTile(AppState app, Document d) {
    final a = app.archive;
    final corr = a.correspondent(d.correspondentId);
    final type = a.type(d.typeId);
    final tags = d.tagIds.map(a.tag).whereType<Tag>().toList();
    final isSel = selected.contains(d.id);
    final sub = [
      formatDate(d.created),
      if (corr != null) corr.name,
      if (type != null) type.name,
      if (d.asn != null) 'ASN ${d.asn}',
    ].join(' · ');
    final excerpt = filter.query.trim().isEmpty ? '' : snippet(d, filter.query);
    return ListTile(
      selected: isSel,
      selectedTileColor: Theme.of(context).colorScheme.primaryContainer.withValues(alpha: 0.4),
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      leading: Stack(
        children: [
          DocThumb(d),
          if (isSel)
            const Positioned(
              right: 2,
              bottom: 2,
              child: Icon(Icons.check_circle, size: 20),
            ),
        ],
      ),
      title: Text(d.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      trailing: switch (app.isOnDrive(d)) {
        true => const Tooltip(message: 'Su Google Drive', child: Icon(Icons.cloud_done_outlined, size: 18)),
        false => const Tooltip(
            message: 'In attesa di caricamento su Drive',
            child: Icon(Icons.cloud_upload_outlined, size: 18, color: brandOrange),
          ),
        null => null,
      },
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis),
          if (excerpt.isNotEmpty)
            Text(excerpt,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontStyle: FontStyle.italic)),
          if (tags.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Wrap(
                spacing: 4,
                runSpacing: 4,
                children: [for (final t in tags) TagChip(t, small: true)],
              ),
            ),
        ],
      ),
      onLongPress: app.readOnly
          ? null
          : () => setState(() => isSel ? selected.remove(d.id) : selected.add(d.id)),
      onTap: () {
        if (selected.isNotEmpty) {
          setState(() => isSel ? selected.remove(d.id) : selected.add(d.id));
          return;
        }
        Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => DocumentScreen(docId: d.id)),
        );
      },
    );
  }

  /// Le quattro sezioni come barra di navigazione Material in basso: icone
  /// riconoscibili, etichette che non vanno a capo, conteggi leggibili.
  static const List<int> _navOrder = [0, 3, 1, 2];

  Widget _nav(AppState app, int toFix, int toPay) => NavigationBar(
        selectedIndex: _navOrder.indexOf(tab ?? 1),
        labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
        onDestinationSelected: (i) => setState(() {
          tab = _navOrder[i];
          selected.clear();
        }),
        destinations: [
          NavigationDestination(
            icon: Badge(
              isLabelVisible: toFix > 0,
              label: Text('$toFix'),
              backgroundColor: brandOrange,
              textColor: Colors.black,
              child: const Icon(Icons.inbox_outlined),
            ),
            selectedIcon: Badge(
              isLabelVisible: toFix > 0,
              label: Text('$toFix'),
              backgroundColor: brandOrange,
              textColor: Colors.black,
              child: const Icon(Icons.inbox),
            ),
            label: 'Da sistemare',
          ),
          NavigationDestination(
            icon: Badge(
              isLabelVisible: toPay > 0,
              label: Text('$toPay'),
              backgroundColor: brandRed,
              child: const Icon(Icons.payments_outlined),
            ),
            selectedIcon: Badge(
              isLabelVisible: toPay > 0,
              label: Text('$toPay'),
              backgroundColor: brandRed,
              child: const Icon(Icons.payments),
            ),
            label: 'Da pagare',
          ),
          const NavigationDestination(
            icon: Icon(Icons.folder_outlined),
            selectedIcon: Icon(Icons.folder),
            label: 'Archivio',
          ),
          const NavigationDestination(
            icon: Icon(Icons.history),
            label: 'Recenti',
          ),
        ],
      );

  /// Gruppo di "Recenti" in base al giorno di caricamento.
  static String _addedGroup(int added) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final d = DateTime.fromMillisecondsSinceEpoch(added);
    if (!d.isBefore(today)) return 'Oggi';
    if (!d.isBefore(today.subtract(const Duration(days: 1)))) return 'Ieri';
    if (!d.isBefore(today.subtract(const Duration(days: 7)))) return 'Ultimi 7 giorni';
    if (!d.isBefore(DateTime(now.year, now.month))) return 'Questo mese';
    return 'Prima';
  }

  Widget _list(AppState app, List<Document> docs, {bool byAdded = false}) {
    if (!byAdded || docs.isEmpty) return _plainList(app, docs);
    final rows = <Object>[];
    String? last;
    for (final d in docs) {
      final g = _addedGroup(d.added);
      if (g != last) rows.add(g);
      last = g;
      rows.add(d);
    }
    final theme = Theme.of(context);
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 96),
      itemCount: rows.length,
      itemBuilder: (c, i) {
        final r = rows[i];
        if (r is String) {
          return Padding(
            padding: EdgeInsets.fromLTRB(16, i == 0 ? 8 : 20, 16, 6),
            child: Text(r, style: theme.textTheme.titleSmall?.copyWith(color: theme.colorScheme.primary)),
          );
        }
        return _docTile(app, r as Document);
      },
    );
  }

  Widget _plainList(AppState app, List<Document> docs) => docs.isEmpty
      ? EmptyState(
          icon: app.archive.activeDocuments.isEmpty ? Icons.inventory_2_outlined : Icons.search_off,
          text: app.archive.activeDocuments.isEmpty
              ? 'L\'archivio è vuoto.\nScansiona o importa il primo documento.'
              : 'Nessun documento corrisponde.',
          action: app.archive.activeDocuments.isEmpty
              ? FilledButton.icon(
                  onPressed: showAddSheet,
                  icon: const Icon(Icons.add),
                  label: const Text('Aggiungi'),
                )
              : null,
        )
      : ListView.separated(
          padding: const EdgeInsets.only(bottom: 96),
          itemCount: docs.length + 1,
          separatorBuilder: (_, _) => const Divider(height: 1, indent: 84),
          itemBuilder: (c, i) {
            if (i == 0) {
              return Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                child: Text(
                  docs.length == 1 ? '1 documento' : '${docs.length} documenti',
                  style: Theme.of(c).textTheme.labelMedium,
                ),
              );
            }
            return _docTile(app, docs[i - 1]);
          },
        );

  /// Documenti da pagare: restano qui (e solo sul telefono) finché non li
  /// segni come pagati; poi vanno su Drive nella cartella giusta.
  Widget _toPay(AppState app) {
    final items = app.toPay;
    final theme = Theme.of(context);
    if (items.isEmpty) {
      return const EmptyState(
        icon: Icons.payments_outlined,
        text: 'Niente da pagare.\nApri un documento e tocca "Da pagare": resta qui finché non lo paghi.',
      );
    }
    final today = DateTime.now();
    final day0 = DateTime(today.year, today.month, today.day);
    final total = items.map(amountFor).whereType<double>().fold(0.0, (s, v) => s + v);
    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 96),
      children: [
        Text(
          '${items.length == 1 ? '1 documento' : '${items.length} documenti'} da pagare'
          '${total > 0 ? ' · ${euro(total)}' : ''}',
          style: theme.textTheme.labelMedium,
        ),
        const SizedBox(height: 4),
        for (final d in items)
          Card(
            child: ListTile(
              leading: DocThumb(d),
              title: Text(d.title, maxLines: 2, overflow: TextOverflow.ellipsis),
              subtitle: Text(
                ([
                  if (d.dueDate != null)
                    d.dueDate!.isBefore(day0)
                        ? 'Scaduto il ${formatDate(d.dueDate!)}'
                        : 'Scade il ${formatDate(d.dueDate!)}',
                  if (amountFor(d) != null) euro(amountFor(d)!),
                ].join(' · ')).replaceFirst(RegExp(r'^$'), 'Senza scadenza'),
                style: TextStyle(
                  color: d.dueDate != null && d.dueDate!.isBefore(day0) ? theme.colorScheme.error : null,
                  fontWeight: d.dueDate != null && d.dueDate!.isBefore(day0) ? FontWeight.w700 : null,
                ),
              ),
              trailing: app.readOnly
                  ? null
                  : FilledButton.tonal(
                      onPressed: () {
                        app.setToPay(d, false);
                        showMessage(context, 'Pagato: ora lo archivio su Drive');
                      },
                      child: const Text('Pagato'),
                    ),
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => DocumentScreen(docId: d.id))),
            ),
          ),
      ],
    );
  }

  /// Un file che non si riesce a importare: resta qui, non si butta.
  Widget _failedTile(AppState app, QueueItem f) {
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(Icons.error_outline, color: Theme.of(context).colorScheme.error),
      title: Text(f.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text('Non importato: ${f.error}', maxLines: 3, overflow: TextOverflow.ellipsis),
      trailing: PopupMenuButton<String>(
        tooltip: 'Azioni sul file',
        onSelected: (v) async {
          try {
            switch (v) {
              case 'retry':
                final m = await app.retryImport(f);
                if (mounted && m.isNotEmpty) showMessage(context, m.join('\n'));
              case 'save':
                final ext = f.path.contains('.') ? f.path.split('.').last : 'pdf';
                final name = f.name.toLowerCase().endsWith('.$ext') ? f.name : '${f.name}.$ext';
                await FilePicker.saveFile(fileName: name, bytes: await File(f.path).readAsBytes());
              case 'delete':
                await app.discardImport(f);
            }
          } catch (e) {
            if (mounted) showMessage(context, 'Errore: $e');
          }
        },
        itemBuilder: (_) => const [
          PopupMenuItem(value: 'retry', child: Text('Riprova')),
          PopupMenuItem(value: 'save', child: Text('Salva sul telefono')),
          PopupMenuItem(value: 'delete', child: Text('Elimina')),
        ],
      ),
    );
  }

  Widget _toFix(AppState app, List<(Document, DocQuestion?)> items) {
    final failed = app.failedImports;
    if (items.isEmpty && failed.isEmpty && app.queued > 0) {
      return EmptyState(
        icon: Icons.hourglass_top,
        text: app.queued == 1
            ? '1 documento in coda: lo sto leggendo.\nSe chiudi l\'app, riprende alla riapertura.'
            : '${app.queued} documenti in coda: li sto leggendo.\nSe chiudi l\'app, riprendono alla riapertura.',
      );
    }
    if (items.isEmpty && failed.isEmpty) {
      return const EmptyState(
        icon: Icons.task_alt,
        text: 'Tutto sistemato.\nI nuovi documenti compaiono qui finché non li confermi.',
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 96),
      children: [
        if (app.queued > 0)
          ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
            title: Text(app.queued == 1 ? '1 documento in coda' : '${app.queued} documenti in coda'),
            subtitle: const Text('Se chiudi l\'app, la lettura riprende alla riapertura'),
          ),
        for (final f in failed) _failedTile(app, f),
        Row(
          children: [
            Expanded(
              child: Text(
                items.length == 1 ? '1 documento da controllare' : '${items.length} documenti da controllare',
                style: Theme.of(context).textTheme.labelMedium,
              ),
            ),
            if (!app.readOnly && items.any((e) => e.$2 == null))
              TextButton(
                onPressed: () => app.markReviewed([for (final e in items) if (e.$2 == null) e.$1]),
                child: const Text('Conferma tutti'),
              ),
          ],
        ),
        for (final (d, q) in items) ReviewCard(doc: d, question: q),
      ],
    );
  }

  Widget _archive(AppState app) {
    final a = app.archive;
    // Le cartelle si confrontano come su Drive: "Via Acacia" e "Via
    // acacia" sono la stessa (si mostra il nome più usato).
    final subfolders = <String, int>{};
    final spellings = <String, Map<String, int>>{};
    final here = <Document>[];
    for (final d in a.activeDocuments.where((d) => !d.toPay)) {
      final f = app.foldersOf(d);
      if (f.length < folder.length) continue;
      var match = true;
      for (var i = 0; i < folder.length; i++) {
        if (folderKey(f[i]) != folderKey(folder[i])) {
          match = false;
          break;
        }
      }
      if (!match) continue;
      if (f.length == folder.length) {
        here.add(d);
      } else {
        final k = folderKey(f[folder.length]);
        subfolders.update(k, (n) => n + 1, ifAbsent: () => 1);
        spellings.putIfAbsent(k, () => {}).update(f[folder.length], (n) => n + 1, ifAbsent: () => 1);
      }
    }
    // Anche le cartelle create su Drive ancora senza documenti dell'archivio.
    for (final f in app.driveFolders) {
      if (f.length <= folder.length) continue;
      var match = true;
      for (var i = 0; i < folder.length; i++) {
        if (folderKey(f[i]) != folderKey(folder[i])) {
          match = false;
          break;
        }
      }
      if (!match) continue;
      final k = folderKey(f[folder.length]);
      subfolders.putIfAbsent(k, () => 0);
      spellings.putIfAbsent(k, () => {}).putIfAbsent(f[folder.length], () => 0);
    }
    String label(String k) => spellings[k]!.entries.reduce((x, y) => x.value >= y.value ? x : y).key;
    final names = subfolders.keys.toList();
    // Anni e mesi dal più recente; il resto in ordine alfabetico.
    final dated = RegExp(r'^\d');
    names.sort((x, y) {
      if (dated.hasMatch(x) && dated.hasMatch(y)) return y.compareTo(x);
      return x.toLowerCase().compareTo(y.toLowerCase());
    });
    here.sort((x, y) => y.created.compareTo(x.created));
    final theme = Theme.of(context);
    // Scorri verso destra: cartella precedente; verso sinistra: avanti.
    return GestureDetector(
      onHorizontalDragEnd: (e) {
        final v = e.primaryVelocity ?? 0;
        if (v > 300) {
          _folderUp();
        } else if (v < -300 && _forward.isNotEmpty) {
          setState(() => folder = _forward.removeLast());
        }
      },
      child: ListView(
      padding: const EdgeInsets.only(bottom: 96),
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
          child: Row(
            children: [
              ActionChip(
                avatar: const Icon(Icons.home_outlined, size: 18),
                label: const Text('Archivio'),
                onPressed: folder.isEmpty ? null : () => _openFolder(const []),
              ),
              for (var i = 0; i < folder.length; i++) ...[
                const Icon(Icons.chevron_right, size: 18),
                ActionChip(
                  label: Text(folder[i]),
                  onPressed: i == folder.length - 1
                      ? null
                      : () => _openFolder(folder.sublist(0, i + 1)),
                ),
              ],
            ],
          ),
        ),
        if (!app.readOnly)
          ListTile(
            leading: const Icon(Icons.create_new_folder_outlined),
            title: Text(folder.isEmpty ? 'Nuova cartella' : 'Nuova cartella in ${folder.last}'),
            textColor: brandBlue,
            iconColor: brandBlue,
            onTap: () => _newArchiveFolder(app),
          ),
        if (names.isEmpty && here.isEmpty)
          const Padding(
            padding: EdgeInsets.all(32),
            child: Center(child: Text('Nessun documento qui')),
          ),
        for (final n in names)
          ListTile(
            leading: Icon(
              dated.hasMatch(n) ? Icons.folder_outlined : Icons.folder,
              color: dated.hasMatch(n) ? null : brandBlue,
            ),
            title: Text(label(n), style: const TextStyle(fontWeight: FontWeight.w600)),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('${subfolders[n]}', style: theme.textTheme.labelLarge),
                if (!app.readOnly)
                  PopupMenuButton<String>(
                    tooltip: 'Azioni sulla cartella',
                    onSelected: (v) => _folderAction(app, [...folder, label(n)], v),
                    itemBuilder: (_) => const [
                      PopupMenuItem(value: 'move', child: Text('Sposta in un\'altra cartella…')),
                      PopupMenuItem(value: 'delete', child: Text('Elimina cartella')),
                    ],
                  ),
              ],
            ),
            onTap: () => _openFolder([...folder, label(n)]),
            onLongPress: app.readOnly ? null : () => _folderAction(app, [...folder, label(n)], 'menu'),
          ),
        if (names.isNotEmpty && here.isNotEmpty) const Divider(height: 1),
        for (final d in here) _docTile(app, d),
      ],
      ),
    );
  }

  /// Crea una cartella (anche vuota) dentro quella aperta, anche su Drive.
  Future<void> _newArchiveFolder(AppState app) async {
    final name = await askText(context, title: 'Nuova cartella', label: 'Nome, es. Condominio');
    if (name == null || name.trim().isEmpty) return;
    final p = await app.createFolder(folder, name);
    if (!mounted) return;
    _openFolder(p);
    showMessage(context, 'Cartella "${p.last}" pronta: sposta qui i documenti dal loro menu "Cartella su Drive"');
  }

  /// Sposta o elimina una cartella dell'archivio.
  Future<void> _folderAction(AppState app, List<String> path, String action) async {
    var a = action;
    if (a == 'menu') {
      final picked = await showModalBottomSheet<String>(
        context: context,
        builder: (c) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(title: Text(path.last, style: const TextStyle(fontWeight: FontWeight.w700))),
              ListTile(
                leading: const Icon(Icons.drive_file_move_outline),
                title: const Text('Sposta in un\'altra cartella…'),
                onTap: () => Navigator.pop(c, 'move'),
              ),
              ListTile(
                leading: const Icon(Icons.delete_outline),
                title: const Text('Elimina cartella'),
                onTap: () => Navigator.pop(c, 'delete'),
              ),
            ],
          ),
        ),
      );
      if (picked == null) return;
      a = picked;
    }
    if (!mounted) return;
    final count = app.docsInFolder(path).length;
    if (a == 'delete') {
      final ok = await confirm(
        context,
        title: 'Eliminare "${path.last}"?',
        message: count == 0
            ? 'La cartella è vuota.'
            : 'I $count documenti che contiene vanno nel cestino dell\'app (recuperabili). '
                'La cartella su Drive va nel cestino di Drive. Eventuali file tuoi che non sono '
                'documenti dell\'archivio restano e la cartella non viene tolta.',
        ok: 'Elimina',
        danger: true,
      );
      if (!ok) return;
      final (n, removed) = await app.deleteFolder(path);
      if (mounted) {
        showMessage(
          context,
          removed || !app.settings.driveEnabled
              ? 'Cartella eliminata ($n documenti nel cestino)'
              : '$n documenti nel cestino. Su Drive la cartella è rimasta: contiene file che non sono '
                  'documenti dell\'archivio (o Drive non ha ancora aggiornato; riprovo alla prossima sincronizzazione).',
        );
      }
    } else if (a == 'move') {
      final to = await pickFolder(context, app);
      if (to == null || !mounted) return;
      if (to.toLowerCase().startsWith(path.join('/').toLowerCase())) {
        showMessage(context, 'Non si può spostare una cartella dentro sé stessa');
        return;
      }
      final n = await app.moveFolder(path, to);
      if (mounted) showMessage(context, 'Spostati $n documenti in $to/${path.last}');
    }
  }

  Drawer _drawer(AppState app) {
    void go(Widget page) {
      Navigator.pop(context);
      Navigator.push(context, MaterialPageRoute(builder: (_) => page));
    }

    final total = app.archive.activeDocuments.length;
    final s = app.settings;
    return Drawer(
      child: SafeArea(
        child: ListView(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 16, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  BrandTitle(color: Theme.of(context).colorScheme.primary, size: 22),
                  Padding(
                    padding: const EdgeInsets.only(left: 53, top: 2),
                    child: Text('un\'app Dom Studio', style: Theme.of(context).textTheme.bodySmall),
                  ),
                  const SizedBox(height: 12),
                  Text('$total documenti'
                      '${s.driveEnabled ? ' · Drive: ${s.driveAccount ?? 'collegato'}' : ' · solo sul telefono'}'),
                ],
              ),
            ),
            const Divider(),
            ListTile(
              leading: const Icon(Icons.auto_awesome),
              title: const Text('Chiedi'),
              subtitle: const Text('Trova documenti con una domanda'),
              onTap: () => go(const AskScreen()),
            ),
            ListTile(
              leading: const Icon(Icons.help_outline),
              title: const Text('Domande per te'),
              trailing: app.questions.isEmpty ? null : Text('${app.questions.length}'),
              onTap: () => go(const QuestionsScreen()),
            ),
            ListTile(
              leading: const Icon(Icons.inbox_outlined),
              title: const Text('Da esaminare'),
              onTap: () {
                Navigator.pop(context);
                setFilter(DocumentFilter(inboxOnly: true));
              },
            ),
            ListTile(
              leading: const Icon(Icons.label_outline),
              title: const Text('Tag, corrispondenti e tipi'),
              onTap: () => go(const ManageScreen()),
            ),
            ListTile(
              leading: const Icon(Icons.view_list_outlined),
              title: const Text('Viste salvate e campi'),
              onTap: () => go(const ManageScreen(initialTab: 3)),
            ),
            ListTile(
              leading: const Icon(Icons.people_outline),
              title: const Text('Persone della famiglia'),
              trailing: app.archive.config.people.isEmpty ? null : Text('${app.archive.config.people.length}'),
              onTap: () => go(const OrganizeScreen(showPeople: true)),
            ),
            ListTile(
              leading: const Icon(Icons.auto_awesome_outlined),
              title: const Text('Archiviazione automatica'),
              onTap: () => go(const OrganizeScreen()),
            ),
            ListTile(
              leading: const Icon(Icons.account_tree_outlined),
              title: const Text('Flussi di lavoro'),
              trailing: app.archive.activeWorkflows.isEmpty
                  ? null
                  : Text('${app.archive.activeWorkflows.length}'),
              onTap: () => go(const WorkflowsScreen()),
            ),
            ListTile(
              leading: const Icon(Icons.drive_folder_upload_outlined),
              title: const Text('Importa da Drive'),
              subtitle: const Text('Cartella "Da importare"'),
              onTap: () => go(const DriveImportScreen()),
            ),
            ListTile(
              leading: const Icon(Icons.mail_outline),
              title: const Text('Importazione da email'),
              onTap: () => go(const MailScreen()),
            ),
            ListTile(
              leading: const Icon(Icons.backup_outlined),
              title: const Text('Backup e ripristino'),
              onTap: () => go(const BackupScreen()),
            ),
            ListTile(
              leading: const Icon(Icons.group_outlined),
              title: const Text('Utenti e condivisione'),
              subtitle: s.driveShared
                  ? Text('Archivio di ${s.driveFolderOwner ?? 'un\'altra persona'}')
                  : null,
              onTap: () => go(const SharingScreen()),
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('Cestino'),
              trailing: app.archive.trashedDocuments.isEmpty
                  ? null
                  : Text('${app.archive.trashedDocuments.length}'),
              onTap: () => go(const TrashScreen()),
            ),
            ListTile(
              leading: const Icon(Icons.settings_outlined),
              title: const Text('Impostazioni e Google Drive'),
              onTap: () => go(const SettingsScreen()),
            ),
          ],
        ),
      ),
    );
  }
}
