import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/painting.dart' show MemoryImage;
import 'package:flutter/services.dart' show rootBundle;
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;

import 'land_mask.dart';

/// A rendered heat layer, ready to be laid over the map.
///
/// The PNG rows are spaced in Web-Mercator, not in latitude, because
/// flutter_map stretches an overlay between its projected corners. A linear
/// image would drift by up to ~0.3° at the southern edge of Indonesia.
class HeatOverlay {
  HeatOverlay({
    required this.png,
    required this.south,
    required this.west,
    required this.north,
    required this.east,
    required this.dataDate,
    required this.label,
  });

  final Uint8List png;
  final double south, west, north, east;

  /// The day the data describes (newest table / satellite pass).
  final DateTime dataDate;

  /// Short provenance line for the legend.
  final String label;

  /// One provider per overlay, so a rebuild does not re-decode the PNG.
  late final MemoryImage image = MemoryImage(png);

  Map<String, dynamic> toJson() => <String, dynamic>{
    'png': base64Encode(png),
    's': south,
    'w': west,
    'n': north,
    'e': east,
    'd': dataDate.toIso8601String(),
    'l': label,
  };

  static HeatOverlay? fromJson(Map<String, dynamic> j) {
    try {
      return HeatOverlay(
        png: base64Decode(j['png'] as String),
        south: (j['s'] as num).toDouble(),
        west: (j['w'] as num).toDouble(),
        north: (j['n'] as num).toDouble(),
        east: (j['e'] as num).toDouble(),
        dataDate: DateTime.parse(j['d'] as String),
        label: j['l'] as String? ?? '',
      );
    } on Object {
      return null;
    }
  }
}

// ---------------------------------------------------------------- colour ramp

/// Blue → cyan → green → yellow → red, the ramp the KKP density maps use.
const List<List<int>> _ramp = <List<int>>[
  <int>[30, 60, 230],
  <int>[0, 190, 240],
  <int>[40, 220, 120],
  <int>[250, 230, 40],
  <int>[245, 120, 20],
  <int>[225, 20, 20],
];

List<int> _rampAt(double t) {
  final double x = t.clamp(0.0, 1.0) * (_ramp.length - 1);
  final int i = x.floor().clamp(0, _ramp.length - 2);
  final double f = x - i;
  final List<int> a = _ramp[i], b = _ramp[i + 1];
  return <int>[
    (a[0] + (b[0] - a[0]) * f).round(),
    (a[1] + (b[1] - a[1]) * f).round(),
    (a[2] + (b[2] - a[2]) * f).round(),
  ];
}

double _mercY(double lat) {
  final double r = lat * math.pi / 180;
  return math.log(math.tan(math.pi / 4 + r / 2));
}

double _latFromMercY(double y) =>
    (2 * math.atan(math.exp(y)) - math.pi / 2) * 180 / math.pi;

/// Renders a lat/lon grid into a Mercator-spaced PNG.
///
/// [sample] returns a 0..1 intensity for a position, or null for "draw
/// nothing" (land, no data, or too faint to matter).
Uint8List _render({
  required double south,
  required double west,
  required double north,
  required double east,
  required int width,
  required double? Function(double lat, double lon) sample,
  required int Function(double t) alpha,
}) {
  final double yN = _mercY(north), yS = _mercY(south);
  // Keep pixels roughly square in projected space.
  final double lonSpanRad = (east - west) * math.pi / 180;
  final int height = math.max(1, (width * (yN - yS) / lonSpanRad).round());
  final img.Image out = img.Image(width: width, height: height, numChannels: 4);
  for (int py = 0; py < height; py++) {
    final double lat = _latFromMercY(yN - (py + 0.5) / height * (yN - yS));
    for (int px = 0; px < width; px++) {
      final double lon = west + (px + 0.5) / width * (east - west);
      final double? t = sample(lat, lon);
      if (t == null) {
        out.setPixelRgba(px, py, 0, 0, 0, 0);
        continue;
      }
      final List<int> c = _rampAt(t);
      out.setPixelRgba(px, py, c[0], c[1], c[2], alpha(t));
    }
  }
  return img.encodePng(out);
}

// ------------------------------------------------------------ A: DPI density

/// KKP DPI history: every table the app knows, keyed `"<wpp>|<yyyyMMdd>"`.
///
/// Seeded from `assets/data/dpi_history.json` (built by
/// `tool/real/build_dpi_history.dart`) and topped up by every live fetch.
class DpiHistory {
  DpiHistory(this.tables);

  static const String assetPath = 'assets/data/dpi_history.json';

  /// How far back a table still counts toward the heatmap.
  static const int windowDays = 45;

  final Map<String, List<List<double>>> tables;

  static Map<String, List<List<double>>> parseTables(Object? raw) {
    final Map<String, List<List<double>>> out = <String, List<List<double>>>{};
    if (raw is! Map<String, dynamic>) return out;
    raw.forEach((String k, dynamic v) {
      if (v is! List<dynamic>) return;
      out[k] = <List<double>>[
        for (final dynamic p in v)
          if (p is List<dynamic> && p.length >= 2)
            <double>[(p[0] as num).toDouble(), (p[1] as num).toDouble()],
      ];
    });
    return out;
  }

  static Future<Map<String, List<List<double>>>> loadBundled() async {
    try {
      final String raw = await rootBundle.loadString(assetPath);
      return parseTables((jsonDecode(raw) as Map<String, dynamic>)['tables']);
    } on Object {
      return <String, List<List<double>>>{};
    }
  }

  static String keyFor(String wpp, DateTime d) =>
      '$wpp|${d.year}${d.month.toString().padLeft(2, '0')}${d.day.toString().padLeft(2, '0')}';

  static DateTime? dateOf(String key) {
    final List<String> parts = key.split('|');
    if (parts.length != 2 || parts[1].length != 8) return null;
    return DateTime.tryParse(
      '${parts[1].substring(0, 4)}-${parts[1].substring(4, 6)}-${parts[1].substring(6, 8)}',
    );
  }

  /// Drops tables older than [windowDays].
  void prune(DateTime now) {
    final DateTime cutoff = DateTime(
      now.year,
      now.month,
      now.day,
    ).subtract(const Duration(days: windowDays));
    tables.removeWhere((String k, _) {
      final DateTime? d = dateOf(k);
      return d == null || d.isBefore(cutoff);
    });
  }

  DateTime? get newest {
    DateTime? best;
    for (final String k in tables.keys) {
      final DateTime? d = dateOf(k);
      if (d != null && (best == null || d.isAfter(best))) best = d;
    }
    return best;
  }

  int get pointCount =>
      tables.values.fold(0, (int a, List<List<double>> t) => a + t.length);
}

class _DensityJob {
  _DensityJob(this.tables, this.mask, this.now);
  final Map<String, List<List<double>>> tables;
  final LandMask? mask;
  final DateTime now;
}

/// Kernel-density heatmap of the DPI history, Indonesia-wide.
///
/// Each point is a Gaussian (σ ≈ 28 km) weighted by recency (e-folding 21
/// days), so the map shows where KKP has been placing fishing grounds lately,
/// not a flat count over the whole window.
Future<HeatOverlay?> buildDensityOverlay(
  DpiHistory history, {
  DateTime? now,
}) async {
  if (history.tables.isEmpty) return null;
  final DateTime t = now ?? DateTime.now();
  final Uint8List? png = await compute(
    _densityPng,
    _DensityJob(history.tables, LandMask.loaded, t),
  );
  if (png == null) return null;
  final int tableCount = history.tables.length;
  return HeatOverlay(
    png: png,
    south: _dS,
    west: _dW,
    north: _dN,
    east: _dE,
    dataDate: history.newest ?? t,
    label:
        'Kepadatan DPI KKP · $tableCount tabel · ${history.pointCount} titik',
  );
}

const double _dS = -15.0, _dN = 9.0, _dW = 90.0, _dE = 145.0;
const double _dCell = 0.1;

Uint8List? _densityPng(_DensityJob job) {
  final int nx = ((_dE - _dW) / _dCell).round();
  final int ny = ((_dN - _dS) / _dCell).round();
  final Float64List grid = Float64List(nx * ny);
  const double sigma = 0.25; // degrees, ~28 km
  const int reach = 8; // cells, ~3σ
  final List<double> kernel = <double>[
    for (int i = 0; i <= reach; i++)
      math.exp(-math.pow(i * _dCell, 2) / (2 * sigma * sigma)),
  ];

  for (final MapEntry<String, List<List<double>>> e in job.tables.entries) {
    final DateTime? d = DpiHistory.dateOf(e.key);
    if (d == null) continue;
    final double age = job.now.difference(d).inHours / 24.0;
    final double w = math.exp(-math.max(0, age) / 21.0);
    for (final List<double> p in e.value) {
      final int cx = ((p[1] - _dW) / _dCell).floor();
      final int cy = ((_dN - p[0]) / _dCell).floor();
      for (int dy = -reach; dy <= reach; dy++) {
        final int y = cy + dy;
        if (y < 0 || y >= ny) continue;
        final double ky = kernel[dy.abs()];
        for (int dx = -reach; dx <= reach; dx++) {
          final int x = cx + dx;
          if (x < 0 || x >= nx) continue;
          grid[y * nx + x] += w * ky * kernel[dx.abs()];
        }
      }
    }
  }

  // Normalise on a high percentile, not the max, so one dense cluster does
  // not wash the rest of the archipelago out to blue.
  final List<double> nonZero = <double>[
    for (final double v in grid)
      if (v > 0) v,
  ]..sort();
  if (nonZero.isEmpty) return null;
  final double top =
      nonZero[(nonZero.length * 0.98).floor().clamp(0, nonZero.length - 1)];
  final double floor = top * 0.04;

  double? cell(double lat, double lon) {
    final double fx = (lon - _dW) / _dCell - 0.5;
    final double fy = (_dN - lat) / _dCell - 0.5;
    final int x0 = fx.floor().clamp(0, nx - 2),
        y0 = fy.floor().clamp(0, ny - 2);
    final double tx = (fx - x0).clamp(0.0, 1.0), ty = (fy - y0).clamp(0.0, 1.0);
    final double v =
        grid[y0 * nx + x0] * (1 - tx) * (1 - ty) +
        grid[y0 * nx + x0 + 1] * tx * (1 - ty) +
        grid[(y0 + 1) * nx + x0] * (1 - tx) * ty +
        grid[(y0 + 1) * nx + x0 + 1] * tx * ty;
    return v;
  }

  return _render(
    south: _dS,
    west: _dW,
    north: _dN,
    east: _dE,
    width: 1100, // 0.05° per pixel
    sample: (double lat, double lon) {
      if (job.mask != null && job.mask!.isLand(lat, lon)) return null;
      final double? v = cell(lat, lon);
      if (v == null || v < floor) return null;
      return math.min(1.0, v / top);
    },
    alpha: (double t) => (90 + 120 * t).round(),
  );
}

// --------------------------------------------------------- B: chlorophyll-a

class ChlorophyllException implements Exception {
  const ChlorophyllException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Chlorophyll-a from NOAA CoastWatch ERDDAP.
///
/// Dataset `noaacwNPPN20VIIRSDINEOFDaily`: VIIRS (S-NPP + NOAA-20), 9 km,
/// daily, *gap-filled* with DINEOF so cloud cover does not punch holes in the
/// map — the plain daily product is mostly cloud over Indonesia. Free, no key;
/// NOAA asks only for attribution. Published about three days behind.
class ChlorophyllService {
  ChlorophyllService({http.Client? client}) : _client = client ?? http.Client();

  static const String dataset = 'noaacwNPPN20VIIRSDINEOFDaily';
  static const String base = 'https://coastwatch.noaa.gov/erddap/griddap';

  /// Half the side of the downloaded box, in degrees. 4° ≈ 440 km each way:
  /// more than any day trip, and about 500 KB of CSV.
  static const double halfSpan = 4.0;

  final http.Client _client;

  Uri uriFor(double south, double north, double west, double east) {
    String f(double v) => v.toStringAsFixed(3);
    // ERDDAP's latitude axis runs north→south for this dataset.
    final String q =
        'chlor_a[(last)][(0.0)][(${f(north)}):1:(${f(south)})]'
        '[(${f(west)}):1:(${f(east)})]';
    return Uri.parse(
      '$base/$dataset.csv?${Uri.encodeQueryComponent(q).replaceAll('+', '%20')}',
    );
  }

  /// Downloads and renders the box around [lat]/[lon].
  Future<HeatOverlay> fetchAround(double lat, double lon) async {
    final double south = math.max(-15.0, lat - halfSpan);
    final double north = math.min(9.0, lat + halfSpan);
    final double west = math.max(90.0, lon - halfSpan);
    final double east = math.min(145.0, lon + halfSpan);

    final http.Response res;
    try {
      res = await _client
          .get(uriFor(south, north, west, east))
          .timeout(const Duration(seconds: 90));
    } on Object catch (e) {
      throw ChlorophyllException(
        'Server klorofil NOAA tidak bisa dihubungi. ($e)',
      );
    }
    if (res.statusCode != 200) {
      throw ChlorophyllException(
        'Server klorofil NOAA menjawab ${res.statusCode}.',
      );
    }
    final Uint8List? png = await compute(
      _chlPng,
      _ChlJob(res.body, south, north, west, east, LandMask.loaded),
    );
    if (png == null) {
      throw const ChlorophyllException('Data klorofil terunduh tetapi kosong.');
    }
    final DateTime date =
        DateTime.tryParse(
          RegExp(r'\n(\d{4}-\d{2}-\d{2})T').firstMatch(res.body)?.group(1) ??
              '',
        ) ??
        DateTime.now();
    return HeatOverlay(
      png: png,
      south: south,
      west: west,
      north: north,
      east: east,
      dataDate: date,
      label: 'Klorofil-a NOAA VIIRS (9 km, isi-celah)',
    );
  }

  void dispose() => _client.close();
}

class _ChlJob {
  _ChlJob(this.csv, this.south, this.north, this.west, this.east, this.mask);
  final String csv;
  final double south, north, west, east;
  final LandMask? mask;
}

/// Lower and upper ends of the colour scale, mg/m³, on a log axis. Open ocean
/// in Indonesia sits near 0.1–0.2; productive upwelling and fronts 0.3–1.5;
/// above ~3 it is usually turbid coastal water rather than more fish food.
const double chlMin = 0.08;
const double chlMax = 3.0;

Uint8List? _chlPng(_ChlJob job) {
  final List<String> lines = const LineSplitter().convert(job.csv);
  if (lines.length < 3) return null;
  final List<double> lats = <double>[];
  final List<double> lons = <double>[];
  final Map<double, int> latIdx = <double, int>{};
  final Map<double, int> lonIdx = <double, int>{};
  final List<List<double>> rows = <List<double>>[];
  for (final String line in lines.skip(2)) {
    final List<String> c = line.split(',');
    if (c.length < 5) continue;
    final double? la = double.tryParse(c[2]);
    final double? lo = double.tryParse(c[3]);
    if (la == null || lo == null) continue;
    final double v = double.tryParse(c[4]) ?? double.nan;
    if (!latIdx.containsKey(la)) {
      latIdx[la] = lats.length;
      lats.add(la);
    }
    if (!lonIdx.containsKey(lo)) {
      lonIdx[lo] = lons.length;
      lons.add(lo);
    }
    rows.add(<double>[la, lo, v]);
  }
  if (lats.length < 2 || lons.length < 2) return null;
  final int nLat = lats.length, nLon = lons.length;
  final Float64List grid = Float64List(nLat * nLon)
    ..fillRange(0, nLat * nLon, double.nan);
  for (final List<double> r in rows) {
    grid[latIdx[r[0]]! * nLon + lonIdx[r[1]]!] = r[2];
  }
  final double lat0 = lats.first, dLat = lats[1] - lats[0]; // negative: N→S
  final double lon0 = lons.first, dLon = lons[1] - lons[0];
  final double logMin = math.log(chlMin),
      logSpan = math.log(chlMax) - math.log(chlMin);

  return _render(
    south: job.south,
    west: job.west,
    north: job.north,
    east: job.east,
    width: math.min(nLon * 2, 400),
    sample: (double lat, double lon) {
      // The satellite cell is 9 km; the land mask is 1.5 km. Cut on the finer
      // one so coastal cells do not paint over the shore.
      if (job.mask != null && job.mask!.isLand(lat, lon)) return null;
      // Bilinear over the four surrounding cells, skipping land/no-data ones,
      // so the 9 km grid reads as a smooth field instead of blocks.
      final double fi = (lat - lat0) / dLat;
      final double fj = (lon - lon0) / dLon;
      final int i0 = fi.floor(), j0 = fj.floor();
      final double ti = fi - i0, tj = fj - j0;
      double sum = 0, wsum = 0;
      for (int di = 0; di <= 1; di++) {
        for (int dj = 0; dj <= 1; dj++) {
          final int i = i0 + di, j = j0 + dj;
          if (i < 0 || i >= nLat || j < 0 || j >= nLon) continue;
          final double v = grid[i * nLon + j];
          if (v.isNaN || v <= 0) continue;
          final double w = (di == 0 ? 1 - ti : ti) * (dj == 0 ? 1 - tj : tj);
          sum += w * math.log(v);
          wsum += w;
        }
      }
      if (wsum < 1e-6) return null; // land or no data
      return ((sum / wsum - logMin) / logSpan).clamp(0.0, 1.0);
    },
    alpha: (double t) => 175,
  );
}
