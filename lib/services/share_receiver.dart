import 'package:flutter/services.dart';

/// Una scansione finita mentre Android aveva chiuso l'app: l'ha messa al
/// sicuro il codice nativo.
class RescuedScan {
  RescuedScan({required this.path, required this.images, required this.taken, required this.toPay});

  final String path;
  final List<String> images;
  final DateTime taken;
  final bool toPay;

  static RescuedScan fromMap(Map<dynamic, dynamic> m) => RescuedScan(
        path: '${m['path']}',
        images: [
          for (final i in '${m['images'] ?? ''}'.split('\n'))
            if (i.isNotEmpty) i,
        ],
        taken: DateTime.fromMillisecondsSinceEpoch(int.tryParse('${m['taken']}') ?? 0),
        toPay: m['toPay'] == '1',
      );
}

/// Riceve i file mandati all'app con "Condividi" o "Apri con".
/// Il codice Android (MainActivity) copia i file e li tiene in attesa.
class ShareReceiver {
  ShareReceiver(this.onFiles, this.onScans);

  /// Riceve (percorso della copia, nome del file, indirizzo dell'originale).
  final Future<void> Function(List<(String, String, String?)>) onFiles;

  final Future<void> Function(List<RescuedScan>) onScans;

  /// Avvisa il codice nativo che si apre lo scanner: se l'app viene chiusa
  /// nel frattempo, la foto la salva lui.
  static Future<void> scanStarting({required bool toPay}) async {
    try {
      await _channel.invokeMethod<void>('scanStarting', {'toPay': toPay});
    } catch (_) {}
  }

  static const MethodChannel _channel = MethodChannel('paperdrive/share');
  bool _busy = false;

  void start() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'shared') await check();
      return null;
    });
    check();
  }

  /// Prende i file in attesa (all'avvio e a ogni nuova condivisione).
  Future<void> check() async {
    if (_busy) return;
    _busy = true;
    try {
      while (true) {
        final raw = await _channel.invokeListMethod<Map<dynamic, dynamic>>('takePending');
        if (raw == null || raw.isEmpty) break;
        final files = [
          for (final m in raw)
            if (m['path'] != null && m['kind'] != 'scan') ('${m['path']}', '${m['name'] ?? 'documento.pdf'}', m['uri'] as String?),
        ];
        final scans = [
          for (final m in raw)
            if (m['path'] != null && m['kind'] == 'scan') RescuedScan.fromMap(m),
        ];
        if (scans.isNotEmpty) await onScans(scans);
        if (files.isNotEmpty) await onFiles(files);
      }
    } on MissingPluginException {
      // Piattaforma senza il codice nativo (es. test).
    } catch (_) {
    } finally {
      _busy = false;
    }
  }
}
