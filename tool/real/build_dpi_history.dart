// Builds the DPI history pack behind the "Kepadatan DPI" heatmap.
//
// Run from the project root (needs the network):
//   dart run tool/real/build_dpi_history.dart [days]
//
// For every WPP zone and each of the last [days] days (default 30) it asks the
// KKP portal for that day's DPI table, reads it with the same pure-Dart OCR the
// app uses, drops unreadable rows and points on land, and writes
//   assets/data/dpi_history.json
//
// Format: {"generated": ISO, "tables": {"<wpp>|<yyyyMMdd>": [[lat, lon], ...]}}
//
// The app merges this with the tables it downloads itself, so the heatmap
// starts useful on first launch and keeps getting fresher in the field.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:fishguard_app/services/table_ocr.dart';

const String _base = 'https://portal-informasi.kkp.go.id';
const String _out = 'assets/data/dpi_history.json';

/// Same zone ids as `WppZone.all` in lib/services/kkp_pdpi_service.dart. That
/// file imports Flutter, so it cannot be used from `dart run`.
const Map<String, String> _zones = <String, String>{
  '571': '3e04bcd6-ecf1-45e6-b6e5-46d353664958',
  '572': 'dd636df1-3452-4c8c-a05e-f208f8e6a39b',
  '573': 'b0cc7704-2982-4d75-bfeb-a03873cdb6e0',
  '711': 'ade406fb-5fa9-4df2-8f60-f5b353c3b7a8',
  '712': '8361a41a-c140-47f3-837c-f714bc9ec7fc',
  '713': '0b2544e4-0e59-4336-904b-ecd4c7f411d1',
  '714': '32e4d1bb-76df-4215-ba32-218e7d31487e',
  '715': '7ac5ae0e-aa69-43ff-9ab0-75c4bfdabf2f',
  '716': '514fb3c1-1a71-499c-928b-d0bd3a690de3',
  '717': '2e459cea-1661-453b-bcb9-2768155a967f',
  '718': '8824b5cf-f810-4cdc-903e-0efc5d259dbe',
};

// Land mask layout, mirrored from lib/services/land_mask.dart.
const double _minLat = -15.0, _maxLat = 9.0, _minLon = 90.0, _maxLon = 145.0;
const double _cell = 0.015;

Future<void> main(List<String> args) async {
  final int days = args.isEmpty ? 30 : int.parse(args.first);
  final GlyphTemplates tpl =
      GlyphTemplates.fromJsonString(File('assets/dpi/templates.json').readAsStringSync())!;
  final Uint8List mask = File('assets/data/land_mask.bin').readAsBytesSync();
  final int w = ((_maxLon - _minLon) / _cell).ceil();

  bool isLand(double lat, double lon) {
    if (lat < _minLat || lat > _maxLat || lon < _minLon || lon > _maxLon) {
      return true; // outside Indonesian waters: treat as unusable
    }
    final int x = ((lon - _minLon) / _cell).floor();
    final int y = ((_maxLat - lat) / _cell).floor();
    final int i = y * w + x;
    return (mask[i >> 3] & (1 << (i & 7))) != 0;
  }

  // Resume: keep tables an earlier (interrupted) run already read.
  final Map<String, List<List<double>>> tables = <String, List<List<double>>>{};
  final File outFile = File(_out);
  if (outFile.existsSync()) {
    final Map<String, dynamic> old =
        jsonDecode(outFile.readAsStringSync()) as Map<String, dynamic>;
    (old['tables'] as Map<String, dynamic>).forEach((String k, dynamic v) {
      tables[k] = (v as List<dynamic>)
          .map((dynamic p) => (p as List<dynamic>).map((dynamic n) => (n as num).toDouble()).toList())
          .toList();
    });
  }

  final HttpClient http = HttpClient()..userAgent = 'FishGuard/1.0 (data build)';
  final DateTime today = DateTime.now();
  final DateTime cutoff = DateTime(today.year, today.month, today.day)
      .subtract(Duration(days: days));
  // Drop tables older than the window so the pack does not grow forever.
  tables.removeWhere((String k, _) => _dateOf(k).isBefore(cutoff));

  int read = 0, missing = 0, failed = 0;
  for (final MapEntry<String, String> z in _zones.entries) {
    for (int back = 0; back < days; back++) {
      final DateTime d = DateTime(today.year, today.month, today.day)
          .subtract(Duration(days: back));
      final String stamp = _stamp(d);
      final String key = '${z.key}|$stamp';
      if (tables.containsKey(key)) continue;
      try {
        final String json = await _getText(http,
            '$_base/pdpi/result-search/?date=${d.year}-${d.month}-${d.day}&category=${z.value}');
        final String? path = RegExp(r'/media/sync/peta-pdpi/tabel_dpi_\d+_\d+\.png')
            .firstMatch((jsonDecode(json) as Map<String, dynamic>)['render'] as String? ?? '')
            ?.group(0);
        if (path == null) {
          missing++;
          continue;
        }
        // The portal sometimes answers an empty day with an older table; key
        // it by the date printed in the file name, not the date asked for.
        final String realStamp = RegExp(r'_(\d{8})\.png$').firstMatch(path)!.group(1)!;
        final String realKey = '${z.key}|$realStamp';
        if (tables.containsKey(realKey)) continue;
        final Uint8List png = await _getBytes(http, '$_base$path');
        final List<DpiRowData> rows = readDpiTable(png, tpl) ?? <DpiRowData>[];
        final List<List<double>> pts = <List<double>>[
          for (final DpiRowData r in rows)
            if (!r.perluReview && !isLand(r.latitude, r.longitude))
              <double>[_round(r.latitude), _round(r.longitude)],
        ];
        tables[realKey] = pts;
        read++;
        stdout.writeln('$realKey  ${pts.length}/${rows.length} titik');
        // Save as we go so an interrupted run loses nothing.
        if (read % 10 == 0) _write(outFile, tables);
        await Future<void>.delayed(const Duration(milliseconds: 300));
      } on Object catch (e) {
        failed++;
        stderr.writeln('$key  GAGAL: $e');
      }
    }
  }
  http.close();
  _write(outFile, tables);
  final int points = tables.values.fold(0, (int a, List<List<double>> t) => a + t.length);
  stdout.writeln('Selesai: ${tables.length} tabel, $points titik '
      '(baru $read, kosong $missing, gagal $failed) -> $_out');
}

void _write(File f, Map<String, List<List<double>>> tables) {
  final List<String> keys = tables.keys.toList()..sort();
  f.writeAsStringSync(jsonEncode(<String, dynamic>{
    'generated': DateTime.now().toIso8601String(),
    'sumber': 'Tabel DPI KKP (portal-informasi.kkp.go.id), dibaca dengan OCR',
    'tables': <String, dynamic>{for (final String k in keys) k: tables[k]},
  }));
}

double _round(double v) => (v * 10000).round() / 10000;

String _stamp(DateTime d) =>
    '${d.year}${d.month.toString().padLeft(2, '0')}${d.day.toString().padLeft(2, '0')}';

DateTime _dateOf(String key) {
  final String s = key.split('|')[1];
  return DateTime(int.parse(s.substring(0, 4)), int.parse(s.substring(4, 6)),
      int.parse(s.substring(6, 8)));
}

Future<String> _getText(HttpClient http, String url) async =>
    utf8.decode(await _getBytes(http, url));

Future<Uint8List> _getBytes(HttpClient http, String url) async {
  for (int attempt = 0;; attempt++) {
    try {
      final HttpClientRequest req =
          await http.getUrl(Uri.parse(url)).timeout(const Duration(seconds: 30));
      final HttpClientResponse res = await req.close().timeout(const Duration(seconds: 60));
      if (res.statusCode != 200) throw HttpException('HTTP ${res.statusCode}');
      final BytesBuilder b = BytesBuilder(copy: false);
      await for (final List<int> chunk in res) {
        b.add(chunk);
      }
      return b.takeBytes();
    } on Object {
      if (attempt >= 2) rethrow;
      await Future<void>.delayed(Duration(seconds: math.pow(2, attempt + 1).toInt()));
    }
  }
}
