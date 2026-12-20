import 'dart:io';

import 'package:cross_file/cross_file.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import '../core/amounts.dart';
import '../core/assistant.dart' show euro;
import 'package:pdfrx/pdfrx.dart' show PdfViewer;
import 'package:share_plus/share_plus.dart';

import '../core/dates.dart' show findDates;
import '../core/matching.dart' show computeMatches;
import '../core/drive_learning.dart' show folderOf;
import '../core/models.dart';
import '../state/app_state.dart';
import '../core/organize.dart' show drivePath, similarDocuments;
import 'folder_picker.dart';
import 'pages_screen.dart';
import 'widgets.dart';

class DocumentScreen extends StatefulWidget {
  const DocumentScreen({super.key, required this.docId});

  final String docId;

  @override
  State<DocumentScreen> createState() => _DocumentScreenState();
}

class _DocumentScreenState extends State<DocumentScreen> {
  late final TextEditingController titleCtrl;
  late final TextEditingController contentCtrl;
  bool contentEditing = false;
  late final AppState _app;
  int? _openedAt;
  Map<String, dynamic>? _before;

  @override
  void initState() {
    super.initState();
    _app = AppScope.read(context);
    final d = _app.archive.documents[widget.docId];
    _openedAt = d?.modified;
    _before = d?.toJson();
    titleCtrl = TextEditingController(text: d?.title ?? '');
    contentCtrl = TextEditingController(text: d?.content ?? '');
  }

  @override
  void dispose() {
    // Uscendo dal documento modificato partono i flussi "Documento modificato".
    final d = _app.archive.documents[widget.docId];
    if (d != null && !d.deleted && d.modified != _openedAt && _before != null) {
      _app.documentEdited(d, _before!);
    }
    titleCtrl.dispose();
    contentCtrl.dispose();
    super.dispose();
  }

  Future<void> share(AppState app, Document d, {bool archived = false}) async {
    try {
      final f = archived ? await app.ensureArchive(d) : await app.ensureFile(d);
      if (f == null) {
        if (mounted) showMessage(context, 'File non disponibile su questo telefono');
        return;
      }
      // Nome leggibile per chi riceve il file.
      final safe = d.title.replaceAll(RegExp(r'[^\w\s.-]', unicode: true), '_').trim();
      final named = File(app.storage.tmpPath(
          '${safe.isEmpty ? d.id : safe}${archived ? ' (PDF-A)' : ''}.pdf'));
      await f.copy(named.path);
      await SharePlus.instance.share(ShareParams(files: [XFile(named.path)]));
    } catch (e) {
      if (mounted) showMessage(context, 'Condivisione non riuscita: $e');
    }
  }

  /// Salva il PDF sul telefono (es. nella cartella Download): Android
  /// chiede dove metterlo. Se il file è solo su Drive, prima si scarica.
  Future<void> download(AppState app, Document d) async {
    final f = d.hasArchive ? await app.ensureArchive(d) : await app.ensureFile(d);
    if (!mounted) return;
    if (f == null || !await f.exists()) {
      showMessage(context, 'File non disponibile: controlla la connessione e riprova');
      return;
    }
    final name = '${drivePath(app.archive, d).$2}.pdf';
    try {
      final saved = await FilePicker.saveFile(
        dialogTitle: 'Salva il documento',
        fileName: name,
        type: FileType.custom,
        allowedExtensions: const ['pdf'],
        bytes: await f.readAsBytes(),
      );
      if (mounted && saved != null) showMessage(context, 'Salvato: $name');
    } catch (e) {
      if (mounted) showMessage(context, 'Non riesco a salvarlo: $e');
    }
  }

  Future<void> menu(AppState app, Document d, String action) async {
    switch (action) {
      case 'download':
        await download(app, d);
      case 'share':
        await share(app, d);
      case 'share_arch':
        await share(app, d, archived: true);
      case 'link':
        final type = app.archive.type(d.typeId)?.name;
        final ok = await confirm(
          context,
          title: 'Creare un link pubblico?',
          message: 'Chiunque abbia il link potrà aprire "${d.title}"'
              '${type == null ? '' : ' ($type)'}, senza accedere. '
              'Per documenti sanitari o d\'identità è meglio condividere il file con "Condividi".',
          ok: 'Crea link',
          danger: true,
        );
        if (!ok || !mounted) return;
        try {
          showMessage(context, 'Creazione del link…');
          final url = await app.createPublicLink(d, archived: d.hasArchive);
          await Clipboard.setData(ClipboardData(text: url));
          if (!mounted) return;
          await SharePlus.instance.share(ShareParams(text: url));
        } catch (e) {
          if (mounted) showMessage(context, 'Link non creato: $e');
        }
      case 'unlink':
        try {
          await app.revokePublicLink(d);
          if (mounted) showMessage(context, 'Link pubblico disattivato');
        } catch (e) {
          if (mounted) showMessage(context, 'Errore: $e');
        }
      case 'pdfa':
        try {
          await app.reprocess(d, updateText: false);
          if (mounted) showMessage(context, 'Versione PDF/A creata');
        } catch (e) {
          if (mounted) showMessage(context, 'Errore: $e');
        }
      case 'rules':
        final changed = app.reapplyRules([d]);
        if (mounted) showMessage(context, changed > 0 ? 'Regole applicate' : 'Nessuna regola corrisponde');
      case 'ocr':
        try {
          await app.reprocess(d);
          contentCtrl.text = d.content;
          if (mounted) showMessage(context, 'Testo riletto');
        } catch (e) {
          if (mounted) showMessage(context, 'Errore: $e');
        }
      case 'pages':
      case 'split':
        await Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => PagesScreen(doc: d, split: action == 'split')),
        );
        _before = d.toJson();
        _openedAt = d.modified;
        contentCtrl.text = d.content;
      case 'retitle':
        final n = app.reapplyRules([d], overwrite: true, retitle: true);
        titleCtrl.text = d.title;
        if (mounted) showMessage(context, n > 0 ? 'Classificato e rinominato' : 'Nessun cambiamento');
      case 'ai':
        final fields = await app.aiReread(d);
        titleCtrl.text = d.title;
        if (!mounted) return;
        showMessage(
          context,
          fields == null
              ? 'L\'AI non ha risposto${app.ai.error == null ? '' : ': ${app.ai.error}'}'
              : fields.isEmpty
                  ? 'L\'AI conferma la classificazione attuale'
                  : 'Aggiornati dall\'AI: ${fields.toSet().join(', ')}',
        );
      case 'asn':
        d.asn = app.archive.nextAsn();
        app.saveDocument(d);
      case 'reviewed':
        app.markReviewed([d]);
      case 'trash':
        final ok = await confirm(context, title: 'Spostare nel cestino?', ok: 'Sposta', danger: true);
        if (!ok) return;
        app.moveToTrash([d]);
        if (mounted) Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final d = app.archive.documents[widget.docId];
    if (d == null || d.deleted) {
      return Scaffold(appBar: AppBar(), body: const Center(child: Text('Documento non trovato')));
    }
    final isInbox = app.archive.inboxTags.any((t) => d.tagIds.contains(t.id));
    final ro = app.readOnly;
    return DefaultTabController(
      length: 5,
      child: Scaffold(
        appBar: AppBar(
          // Il titolo su due righe: con le azioni a destra una riga sola
          // lo tagliava dopo poche lettere.
          title: Text(d.title,
              maxLines: 2, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.titleMedium),
          actions: [
            if (isInbox && !ro)
              IconButton(
                tooltip: 'Segna come esaminato',
                icon: const Icon(Icons.done_all),
                onPressed: () => menu(app, d, 'reviewed'),
              ),
            IconButton(
              tooltip: 'Scarica sul telefono',
              icon: const Icon(Icons.download_outlined),
              onPressed: () => download(app, d),
            ),
            IconButton(
              tooltip: 'Condividi',
              icon: const Icon(Icons.share_outlined),
              onPressed: () => share(app, d),
            ),
            PopupMenuButton<String>(
              onSelected: (v) => menu(app, d, v),
              itemBuilder: (_) => [
                if (d.hasArchive)
                  const PopupMenuItem(value: 'share_arch', child: Text('Condividi versione PDF/A')),
                if (app.settings.driveEnabled && !ro)
                  PopupMenuItem(
                    value: 'link',
                    child: Text(d.shareLink == null ? 'Crea link pubblico' : 'Condividi link pubblico'),
                  ),
                if (d.shareLink != null && !ro)
                  const PopupMenuItem(value: 'unlink', child: Text('Disattiva link pubblico')),
                if (!ro) ...[
                  const PopupMenuItem(value: 'rules', child: Text('Applica regole automatiche')),
                  const PopupMenuItem(value: 'ocr', child: Text('Rileggi il testo (OCR)')),
                  PopupMenuItem(
                    value: 'pdfa',
                    child: Text(d.hasArchive ? 'Ricrea versione PDF/A' : 'Crea versione PDF/A ricercabile'),
                  ),
                  if (d.asn == null)
                    const PopupMenuItem(value: 'asn', child: Text('Assegna ASN')),
                  const PopupMenuItem(value: 'retitle', child: Text('Riclassifica e rinomina')),
                  if (app.settings.aiModel != null && !app.readOnly)
                    const PopupMenuItem(value: 'ai', child: Text('Rileggi con l\'AI')),
                  const PopupMenuItem(value: 'pages', child: Text('Modifica pagine')),
                  const PopupMenuItem(value: 'split', child: Text('Dividi in più documenti')),
                  const PopupMenuItem(value: 'trash', child: Text('Sposta nel cestino')),
                ],
              ],
            ),
          ],
          bottom: const TabBar(
            isScrollable: true,
            tabAlignment: TabAlignment.start,
            tabs: [
              Tab(text: 'Dettagli'),
              Tab(text: 'Anteprima'),
              Tab(text: 'Testo'),
              Tab(text: 'Note'),
              Tab(text: 'Cronologia'),
            ],
          ),
        ),
        body: Column(
          children: [
            if (app.busy != null)
              Column(children: [
                const LinearProgressIndicator(minHeight: 2),
                Padding(padding: const EdgeInsets.all(8), child: Text(app.busy!)),
              ]),
            Expanded(
              child: TabBarView(
                physics: const NeverScrollableScrollPhysics(),
                children: [
                  IgnorePointer(ignoring: ro, child: _details(app, d)),
                  _Preview(doc: d),
                  _content(app, d),
                  IgnorePointer(ignoring: ro, child: _notes(app, d)),
                  _history(app, d),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _details(AppState app, Document d) {
    final a = app.archive;
    final tags = d.tagIds.map(a.tag).whereType<Tag>().toList();
    final dates = findDates(d.content).take(6).toList();
    // Suggerimenti: cosa assegnerebbero regole e
    // classificatore, se diverso da quello attuale.
    final sug = computeMatches(a, d, classifier: app.classifier);
    final sugCorr = sug.correspondentId != d.correspondentId ? a.correspondent(sug.correspondentId) : null;
    final sugType = sug.typeId != d.typeId ? a.type(sug.typeId) : null;
    final sugTags = sug.tagIds.where((t) => !d.tagIds.contains(t)).map(a.tag).whereType<Tag>().toList();
    final hasSug = sugCorr != null || sugType != null || sugTags.isNotEmpty;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (hasSug && !app.readOnly)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.auto_awesome, size: 18),
                      const SizedBox(width: 8),
                      Expanded(child: Text('Suggerimenti', style: Theme.of(context).textTheme.titleSmall)),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      if (sugType != null)
                        ActionChip(
                          avatar: const Icon(Icons.category_outlined, size: 16),
                          label: Text(sugType.name),
                          onPressed: () {
                            d.typeId = sugType.id;
                            app.saveDocument(d);
                          },
                        ),
                      if (sugCorr != null)
                        ActionChip(
                          avatar: const Icon(Icons.person_outline, size: 16),
                          label: Text(sugCorr.name),
                          onPressed: () {
                            d.correspondentId = sugCorr.id;
                            app.saveDocument(d);
                          },
                        ),
                      for (final t in sugTags)
                        ActionChip(
                          avatar: const Icon(Icons.label_outline, size: 16),
                          label: Text(t.name),
                          onPressed: () {
                            d.tagIds.add(t.id);
                            app.saveDocument(d);
                          },
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        TextField(
          controller: titleCtrl,
          decoration: const InputDecoration(labelText: 'Titolo', border: OutlineInputBorder()),
          textCapitalization: TextCapitalization.sentences,
          onChanged: (v) {
            d.title = v.trim();
            d.titleEdited = true;
            app.saveDocument(d);
          },
        ),
        const SizedBox(height: 8),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.event),
          title: const Text('Data del documento'),
          subtitle: Text(formatDate(d.created)),
          onTap: () async {
            final now = DateTime.now();
            final picked = await showDatePicker(
              context: context,
              initialDate: d.created,
              firstDate: DateTime(1900),
              lastDate: DateTime(now.year + 1, 12, 31),
            );
            if (picked == null) return;
            d.created = picked;
            app.saveDocument(d);
          },
        ),
        if (dates.length > 1)
          Padding(
            padding: const EdgeInsets.only(left: 56, bottom: 8),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final dt in dates)
                  ActionChip(
                    label: Text(formatDate(dt)),
                    onPressed: () {
                      d.created = dt;
                      app.saveDocument(d);
                    },
                  ),
              ],
            ),
          ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.person_outline),
          title: const Text('Corrispondente'),
          subtitle: Text(a.correspondent(d.correspondentId)?.name ?? 'Nessuno'),
          onTap: () async {
            final r = await pickCorrespondent(context, d.correspondentId);
            if (r == null) return;
            d.correspondentId = r.id;
            app.saveDocument(d);
          },
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.category_outlined),
          title: const Text('Tipo di documento'),
          subtitle: Text(a.type(d.typeId)?.name ?? 'Nessuno'),
          onTap: () async {
            final r = await pickType(context, d.typeId);
            if (r == null) return;
            d.typeId = r.id;
            app.saveDocument(d);
          },
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.folder_outlined),
          title: const Text('Cartella su Drive'),
          subtitle: Text(folderOf(a, d).isEmpty ? 'Cartella principale' : folderOf(a, d)),
          trailing: const Icon(Icons.edit_outlined, size: 20),
          onTap: app.readOnly
              ? null
              : () async {
                  // Si sceglie tra le cartelle che esistono già (o se ne crea una).
                  final v = await pickFolder(context, app, doc: d);
                  if (v == null || !context.mounted) return;
                  final changes = app.setFolder(d, v);
                  if (context.mounted) {
                    showMessage(
                      context,
                      changes.isEmpty
                          ? 'Nessun cambiamento'
                          : 'Fatto. I documenti simili andranno qui da soli.',
                    );
                  }
                },
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.euro),
          title: const Text('Importo'),
          subtitle: Text(amountFor(d) == null
              ? 'Nessuno · tocca per scriverlo'
              : '${euro(amountFor(d)!)}${d.amountEdited ? '' : ' · letto dall\'app'}'),
          trailing: const Icon(Icons.edit_outlined, size: 20),
          onTap: app.readOnly ? null : () => editAmount(context, app, d),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          secondary: Icon(Icons.payments_outlined, color: d.toPay ? brandRed : null),
          title: const Text('Da pagare'),
          subtitle: Text(d.toPay
              ? 'Resta sul telefono, nella sezione "Da pagare", finché non lo paghi'
              : d.paidAt != null
                  ? 'Pagato il ${formatDate(DateTime.fromMillisecondsSinceEpoch(d.paidAt!))}'
                  : 'Tienilo da parte finché non è pagato, poi va su Drive'),
          value: d.toPay,
          onChanged: app.readOnly ? null : (v) => app.setToPay(d, v),
        ),
        if (d.toPay)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.event_outlined),
            title: const Text('Scadenza'),
            subtitle: Text(d.dueDate == null ? 'Nessuna · tocca per scriverla' : formatDate(d.dueDate!)),
            onTap: app.readOnly
                ? null
                : () async {
                    final now = DateTime.now();
                    final picked = await showDatePicker(
                      context: context,
                      initialDate: d.dueDate ?? now,
                      firstDate: DateTime(now.year - 2),
                      lastDate: DateTime(now.year + 5),
                    );
                    if (picked == null) return;
                    d
                      ..dueDate = picked
                      ..touch();
                    app.saveDocument(d);
                  },
          ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.numbers),
          title: const Text('Numero d\'archivio (ASN)'),
          subtitle: Text(d.asn?.toString() ?? 'Nessuno'),
          onTap: () async {
            final v = await askText(context,
                title: 'ASN', label: 'Numero (vuoto per toglierlo)', initial: d.asn?.toString() ?? '');
            if (v == null) return;
            d.asn = int.tryParse(v);
            app.saveDocument(d);
          },
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            const Icon(Icons.label_outline),
            const SizedBox(width: 16),
            Text('Tag', style: Theme.of(context).textTheme.titleMedium),
            const Spacer(),
            TextButton.icon(
              icon: const Icon(Icons.edit_outlined),
              label: const Text('Modifica'),
              onPressed: () async {
                final r = await pickTags(context, d.tagIds);
                if (r == null) return;
                d.tagIds = r;
                app.saveDocument(d);
              },
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.only(left: 40),
          child: tags.isEmpty
              ? const Text('Nessun tag')
              : Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final t in tags)
                      TagChip(t, onDeleted: () {
                        d.tagIds.remove(t.id);
                        app.saveDocument(d);
                      }),
                  ],
                ),
        ),
        const SizedBox(height: 16),
        ..._customFields(app, d),
        const Divider(height: 32),
        _info('Aggiunto', formatDate(DateTime.fromMillisecondsSinceEpoch(d.added))),
        _info('File originale', d.originalName),
        _info('Pagine', '${d.pageCount}'),
        _info('Dimensione', '${(d.fileSize / 1024).toStringAsFixed(0)} KB'),
        _info('Checksum MD5', d.checksum),
        _info('Provenienza', d.source.label),
        if (d.owner != null) _info('Aggiunto da', d.owner!),
        if (d.modifiedBy != null)
          _info('Ultima modifica',
              '${d.modifiedBy} · ${formatDate(DateTime.fromMillisecondsSinceEpoch(d.modified))}'),
        _info('Versione PDF/A',
            d.hasArchive ? 'Sì (${(d.archiveSize / 1024).toStringAsFixed(0)} KB, ricercabile)' : 'No'),
        if (d.shareLink != null) _info('Link pubblico', d.shareLink!),
        if (app.settings.driveEnabled)
          _info('Su Drive', () {
            final (folders, name) = drivePath(app.archive, d);
            return [...folders, '$name.pdf'].join(' / ');
          }()),
        ..._similar(app, d),
      ],
    );
  }

  List<Widget> _similar(AppState app, Document d) {
    final sim = similarDocuments(app.archive, d, limit: 5);
    if (sim.isEmpty) return const [];
    return [
      const Divider(height: 32),
      Text('Documenti simili', style: Theme.of(context).textTheme.titleMedium),
      for (final (o, score) in sim)
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: DocThumb(o, width: 36, height: 48),
          title: Text(o.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text('${formatDate(o.created)} · somiglianza ${(score * 100).round()}%'),
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => DocumentScreen(docId: o.id)),
          ),
        ),
    ];
  }

  Widget _history(AppState app, Document d) {
    final items = d.history.reversed.toList();
    if (items.isEmpty) {
      return const EmptyState(icon: Icons.history, text: 'Nessuna modifica registrata');
    }
    return ListView.separated(
      padding: const EdgeInsets.all(12),
      itemCount: items.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (c, i) {
        final h = items[i];
        final at = DateTime.fromMillisecondsSinceEpoch(h.at);
        return ListTile(
          dense: true,
          leading: const Icon(Icons.edit_note),
          title: Text(h.text),
          subtitle: Text('${formatDate(at)} ${TimeOfDay.fromDateTime(at).format(c)}'
              '${h.user == null ? '' : ' · ${h.user}'}'),
        );
      },
    );
  }

  Widget _info(String k, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(width: 120, child: Text(k, style: Theme.of(context).textTheme.labelMedium)),
            Expanded(child: Text(v, style: Theme.of(context).textTheme.bodySmall)),
          ],
        ),
      );

  List<Widget> _customFields(AppState app, Document d) {
    final fields = app.archive.activeFields;
    if (fields.isEmpty) return const [];
    final used = fields.where((f) => d.customFields.containsKey(f.id)).toList();
    final unused = fields.where((f) => !d.customFields.containsKey(f.id)).toList();
    return [
      Row(
        children: [
          const Icon(Icons.dashboard_customize_outlined),
          const SizedBox(width: 16),
          Text('Campi personalizzati', style: Theme.of(context).textTheme.titleMedium),
          const Spacer(),
          if (unused.isNotEmpty)
            PopupMenuButton<CustomField>(
              icon: const Icon(Icons.add),
              onSelected: (f) {
                d.customFields[f.id] = f.type == CustomFieldType.boolean ? 'false' : '';
                app.saveDocument(d);
              },
              itemBuilder: (_) => [
                for (final f in unused) PopupMenuItem(value: f, child: Text(f.name)),
              ],
            ),
        ],
      ),
      for (final f in used) _fieldEditor(app, d, f),
    ];
  }

  Widget _fieldEditor(AppState app, Document d, CustomField f) {
    final value = d.customFields[f.id] ?? '';
    final remove = IconButton(
      icon: const Icon(Icons.close),
      onPressed: () {
        d.customFields.remove(f.id);
        app.saveDocument(d);
      },
    );
    switch (f.type) {
      case CustomFieldType.boolean:
        return SwitchListTile(
          contentPadding: const EdgeInsets.only(left: 40),
          title: Text(f.name),
          value: value == 'true',
          onChanged: (v) {
            d.customFields[f.id] = '$v';
            app.saveDocument(d);
          },
          secondary: remove,
        );
      case CustomFieldType.date:
        final parsed = DateTime.tryParse(value);
        return ListTile(
          contentPadding: const EdgeInsets.only(left: 40),
          title: Text(f.name),
          subtitle: Text(parsed == null ? 'Tocca per scegliere' : formatDate(parsed)),
          trailing: remove,
          onTap: () async {
            final now = DateTime.now();
            final p = await showDatePicker(
              context: context,
              initialDate: parsed ?? now,
              firstDate: DateTime(1900),
              lastDate: DateTime(now.year + 20),
            );
            if (p == null) return;
            d.customFields[f.id] = p.toIso8601String().substring(0, 10);
            app.saveDocument(d);
          },
        );
      default:
        return ListTile(
          contentPadding: const EdgeInsets.only(left: 40),
          title: Text(f.name),
          subtitle: Text(value.isEmpty
              ? 'Tocca per inserire'
              : f.type == CustomFieldType.money
                  ? '€ $value'
                  : value),
          trailing: remove,
          onTap: () async {
            final v = await askText(context, title: f.name, label: f.type.label, initial: value);
            if (v == null) return;
            d.customFields[f.id] = v;
            app.saveDocument(d);
          },
        );
    }
  }

  Widget _content(AppState app, Document d) {
    if (!contentEditing && contentCtrl.text != d.content) contentCtrl.text = d.content;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 0),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  d.content.isEmpty
                      ? 'Nessun testo riconosciuto'
                      : '${d.content.length} caratteri',
                  style: Theme.of(context).textTheme.labelMedium,
                ),
              ),
              if (!app.readOnly)
                TextButton.icon(
                icon: Icon(contentEditing ? Icons.check : Icons.edit_outlined),
                label: Text(contentEditing ? 'Fatto' : 'Correggi'),
                onPressed: () => setState(() {
                  if (contentEditing) {
                    d.content = contentCtrl.text;
                    app.saveDocument(d);
                  }
                  contentEditing = !contentEditing;
                }),
              ),
            ],
          ),
        ),
        Expanded(
          child: contentEditing
              ? Padding(
                  padding: const EdgeInsets.all(12),
                  child: TextField(
                    controller: contentCtrl,
                    maxLines: null,
                    expands: true,
                    textAlignVertical: TextAlignVertical.top,
                    decoration: const InputDecoration(border: OutlineInputBorder()),
                  ),
                )
              : SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: SelectableText(d.content.isEmpty ? '—' : d.content),
                ),
        ),
      ],
    );
  }

  Widget _notes(AppState app, Document d) {
    final notes = [...d.notes]..sort((x, y) => y.created.compareTo(x.created));
    return Scaffold(
      floatingActionButton: FloatingActionButton(
        heroTag: 'note',
        onPressed: () async {
          final t = await askText(context, title: 'Nuova nota', label: 'Nota', multiline: true);
          if (t == null || t.isEmpty) return;
          d.notes.add(Note(text: t));
          app.saveDocument(d);
        },
        child: const Icon(Icons.add_comment_outlined),
      ),
      body: notes.isEmpty
          ? const EmptyState(icon: Icons.sticky_note_2_outlined, text: 'Nessuna nota')
          : ListView(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 96),
              children: [
                for (final n in notes)
                  Card(
                    child: ListTile(
                      title: Text(n.text),
                      subtitle: Text(formatDate(DateTime.fromMillisecondsSinceEpoch(n.created))),
                      trailing: IconButton(
                        icon: const Icon(Icons.delete_outline),
                        onPressed: () {
                          d.notes.removeWhere((x) => x.id == n.id);
                          app.saveDocument(d);
                        },
                      ),
                      onTap: () async {
                        final t = await askText(context,
                            title: 'Modifica nota', label: 'Nota', initial: n.text, multiline: true);
                        if (t == null || t.isEmpty) return;
                        n.text = t;
                        app.saveDocument(d);
                      },
                    ),
                  ),
              ],
            ),
    );
  }
}

/// Anteprima del PDF (scaricato da Drive se manca sul telefono), con la
/// scelta tra originale e versione archiviata.
class _Preview extends StatefulWidget {
  const _Preview({required this.doc});

  final Document doc;

  @override
  State<_Preview> createState() => _PreviewState();
}

class _PreviewState extends State<_Preview> with AutomaticKeepAliveClientMixin {
  Future<File?>? _file;
  bool archived = false;
  int? _rev;

  @override
  bool get wantKeepAlive => true;

  void _load() {
    final app = AppScope.read(context);
    _rev = widget.doc.archiveRev;
    _file = archived ? app.ensureArchive(widget.doc) : app.ensureFile(widget.doc);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_file == null) _load();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    if (archived && _rev != widget.doc.archiveRev) _load();
    final viewer = FutureBuilder<File?>(
      key: ValueKey('$archived-${widget.doc.archiveRev}'),
      future: _file,
      builder: (c, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snap.hasError || snap.data == null) {
          return EmptyState(
            icon: Icons.cloud_off_outlined,
            text: 'Il PDF non è su questo telefono e non è stato possibile scaricarlo.'
                '${snap.hasError ? '\n${snap.error}' : ''}',
            action: OutlinedButton(
              onPressed: () => setState(_load),
              child: const Text('Riprova'),
            ),
          );
        }
        return PdfViewer.file(snap.data!.path, key: ValueKey(snap.data!.path));
      },
    );
    if (!widget.doc.hasArchive) return viewer;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(8),
          child: SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: false, label: Text('Originale')),
              ButtonSegment(value: true, label: Text('PDF/A ricercabile')),
            ],
            selected: {archived},
            onSelectionChanged: (v) => setState(() {
              archived = v.first;
              _load();
            }),
          ),
        ),
        Expanded(child: viewer),
      ],
    );
  }
}

/// Chiede l'importo del documento e lo salva (vuoto = nessun importo).
Future<void> editAmount(BuildContext context, AppState app, Document d) async {
  final current = amountFor(d);
  final v = await askText(
    context,
    title: 'Importo',
    label: 'Euro, es. 18,94 (vuoto per toglierlo)',
    initial: current == null ? '' : euro(current).replaceAll(' €', ''),
  );
  if (v == null) return;
  final t = v.trim();
  final n = t.isEmpty ? null : parseEuro(t);
  if (t.isNotEmpty && n == null) {
    if (context.mounted) showMessage(context, 'Non è un importo valido');
    return;
  }
  app.setAmount(d, n);
}
