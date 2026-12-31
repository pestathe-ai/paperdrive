import 'dart:typed_data';

import 'package:file_picker/file_picker.dart' show FilePicker;
import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';

import '../core/models.dart';
import '../services/backup_service.dart' show BackupException;
import '../state/app_state.dart';
import 'widgets.dart';

/// Una copia di tutto l'archivio, da mandare dove si vuole (altro cloud,
/// email, computer), e il suo ripristino.
class BackupScreen extends StatefulWidget {
  const BackupScreen({super.key});

  @override
  State<BackupScreen> createState() => _BackupScreenState();
}

class _BackupScreenState extends State<BackupScreen> {
  bool onlyNew = false;
  bool split = false;
  bool hidden = true;
  final password = TextEditingController();
  BackupResult? result;
  final Set<int> _sent = {};

  @override
  void dispose() {
    password.dispose();
    super.dispose();
  }

  static String _docs(int n) => n == 1 ? '1 documento' : '$n documenti';

  static String size(int bytes) => bytes >= 1 << 30
      ? '${(bytes / (1 << 30)).toStringAsFixed(1).replaceAll('.', ',')} GB'
      : '${(bytes / (1 << 20)).toStringAsFixed(1).replaceAll('.', ',')} MB';

  Future<void> create(AppState app) async {
    FocusScope.of(context).unfocus();
    setState(() {
      result = null;
      _sent.clear();
    });
    final pw = password.text;
    try {
      final r = await app.createBackup(onlyNew: onlyNew, split: split, password: pw.isEmpty ? null : pw);
      if (mounted) setState(() => result = r);
    } catch (e) {
      if (mounted) showMessage(context, 'Backup non riuscito: $e');
    }
  }

  Future<void> share(AppState app, BackupResult r, {int? only}) async {
    try {
      final files = only == null ? r.files : [r.files[only]];
      final s = await SharePlus.instance.share(ShareParams(
        files: [for (final f in files) XFile(f.path, mimeType: 'application/zip')],
        subject: 'Backup D. PaperLink Lab ${formatDate(r.created)}',
      ));
      if (s.status == ShareResultStatus.dismissed) return;
      if (only != null) _sent.add(only);
      // A pezzi: è fatto quando sono partite tutte le parti.
      if (only == null || _sent.length == r.files.length) await app.backupDone(r);
      if (mounted) setState(() {});
    } catch (e) {
      if (mounted) showMessage(context, 'Condivisione non riuscita: $e');
    }
  }

  Future<void> save(AppState app, BackupResult r) async {
    try {
      for (final f in r.files) {
        final uri = await FilePicker.saveFileFromStream(
          fileName: f.path.split('/').last,
          mimeType: 'application/zip',
          data: f.openRead().map((c) => c is Uint8List ? c : Uint8List.fromList(c)),
        );
        if (uri == null) return;
      }
      await app.backupDone(r);
      if (mounted) showMessage(context, 'Backup salvato');
    } catch (e) {
      if (mounted) showMessage(context, 'Non riesco a salvarlo: $e');
    }
  }

  Future<void> restore(AppState app) async {
    final files = await FilePicker.pickFiles();
    final paths = [
      for (final f in files)
        if (f.path != null) f.path!,
    ];
    if (paths.isEmpty || !mounted) return;
    final ok = await confirm(
      context,
      title: 'Ripristinare il backup?',
      message: 'I documenti che hai adesso restano, con le ultime modifiche. '
          'Tornano quelli che mancano, anche se li avevi eliminati per sempre dopo il backup.',
      ok: 'Ripristina',
    );
    if (!ok) return;
    String? pw;
    while (mounted) {
      try {
        final msg = await app.restoreBackup(paths, password: pw);
        if (mounted) showMessage(context, msg);
        return;
      } on BackupException catch (e) {
        if (!mounted) return;
        if (!e.message.startsWith('password')) {
          showMessage(context, e.message);
          return;
        }
        pw = await askText(
          context,
          title: pw == null ? 'Backup protetto' : 'Password sbagliata',
          label: 'Password del backup',
          secret: true,
        );
        if (pw == null || pw.isEmpty) return;
      } catch (e) {
        if (mounted) showMessage(context, 'Ripristino non riuscito: $e');
        return;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final theme = Theme.of(context);
    final last = app.settings.lastBackup;
    final docs = app.backupDocs(onlyNew: onlyNew && last != null);
    final bytes = docs.fold<int>(0, (n, d) => n + (d.hasArchive ? d.archiveSize : d.fileSize));
    final working = app.busy != null;
    final r = result;
    return Scaffold(
      appBar: AppBar(title: const Text('Backup e ripristino')),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 32),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Text(
              'Una copia di tutti i documenti (anche quelli da pagare e nel cestino), con categorie, persone, '
              'cartelle e ciò che l\'app ha imparato. La mandi dove vuoi: un altro cloud, un\'email, il computer.',
              style: theme.textTheme.bodyMedium,
            ),
          ),
          if (last != null)
            ListTile(
              leading: const Icon(Icons.history),
              title: Text('Ultimo backup: ${formatDate(DateTime.fromMillisecondsSinceEpoch(last))}'),
            ),
          if (last != null)
            SwitchListTile(
              secondary: const Icon(Icons.fiber_new_outlined),
              title: const Text('Solo i nuovi'),
              subtitle: const Text('Documenti aggiunti o cambiati dall\'ultimo backup. Tieni anche i backup precedenti.'),
              value: onlyNew,
              onChanged: working ? null : (v) => setState(() => onlyNew = v),
            ),
          SwitchListTile(
            secondary: const Icon(Icons.alternate_email),
            title: const Text('Dividi per email'),
            subtitle: const Text('Più file da massimo 17 MB: quelli più grandi le email li rifiutano'),
            value: split,
            onChanged: working ? null : (v) => setState(() => split = v),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: TextField(
              controller: password,
              enabled: !working,
              obscureText: hidden,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: 'Password (consigliata)',
                helperText: 'Senza, chi riceve il file può leggere tutto. Se la dimentichi, il backup non si apre più.',
                helperMaxLines: 3,
                suffixIcon: IconButton(
                  tooltip: hidden ? 'Mostra' : 'Nascondi',
                  icon: Icon(hidden ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                  onPressed: () => setState(() => hidden = !hidden),
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: FilledButton.icon(
              onPressed: working || docs.isEmpty ? null : () => create(app),
              icon: const Icon(Icons.archive_outlined),
              label: const Text('Crea backup'),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: Text(
              docs.isEmpty ? 'Niente di nuovo da salvare' : '${_docs(docs.length)}, circa ${size(bytes)}',
              style: theme.textTheme.bodySmall,
            ),
          ),
          if (working)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [const LinearProgressIndicator(), const SizedBox(height: 8), Text(app.busy!)],
              ),
            ),
          if (r != null) _ready(app, theme, r),
          const Divider(height: 40),
          ListTile(
            leading: const Icon(Icons.settings_backup_restore),
            title: const Text('Ripristina da un backup'),
            subtitle: const Text('Scegli il file .zip. Se il backup è in più parti, selezionale tutte insieme.'),
            enabled: !working && !app.readOnly,
            onTap: () => restore(app),
          ),
        ],
      ),
    );
  }

  Widget _ready(AppState app, ThemeData theme, BackupResult r) {
    final n = r.files.length;
    final warnings = [
      if (r.missing.isNotEmpty)
        'Mancano ${r.missing.length} PDF che non ho trovato né sul telefono né su Drive: '
            '${r.missing.take(3).join(', ')}${r.missing.length > 3 ? '…' : ''}',
      if (r.waiting > 0) '${r.waiting} file in coda non sono ancora nel backup: rifallo quando sono archiviati',
    ];
    return Card(
      margin: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Backup pronto', style: theme.textTheme.titleMedium),
            const SizedBox(height: 4),
            Text('${_docs(r.documents)}, ${size(r.bytes)}${n > 1 ? ' in $n file' : ''}'),
            for (final w in warnings)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(w, style: TextStyle(color: theme.colorScheme.error)),
              ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: () => share(app, r),
                  icon: const Icon(Icons.share_outlined),
                  label: const Text('Invia a cloud o email'),
                ),
                OutlinedButton.icon(
                  onPressed: () => save(app, r),
                  icon: const Icon(Icons.save_alt),
                  label: const Text('Salva in una cartella'),
                ),
              ],
            ),
            if (n > 1) ...[
              const SizedBox(height: 12),
              const Text('Per email mandane una alla volta:'),
              Wrap(
                spacing: 8,
                children: [
                  for (var i = 0; i < n; i++)
                    ActionChip(
                      avatar: _sent.contains(i) ? const Icon(Icons.check, size: 18) : null,
                      label: Text('Parte ${i + 1}'),
                      onPressed: () => share(app, r, only: i)),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
