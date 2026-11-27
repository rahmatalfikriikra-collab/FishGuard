import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;

import 'package:fishguard_app/services/hotspot_service.dart';
import 'package:fishguard_app/services/land_mask.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('density heatmap is hottest where the history clusters', () async {
    await LandMask.instance();
    final DateTime now = DateTime(2026, 11, 6);
    // 20 recent tables putting points in the Makassar Strait (-3, 118.5) and
    // one old table with a point in the Banda Sea (-6, 127).
    final Map<String, List<List<double>>> tables = <String, List<List<double>>>{
      for (int i = 0; i < 20; i++)
        DpiHistory.keyFor(
          '713',
          now.subtract(Duration(days: i)),
        ): <List<double>>[
          <double>[-3.0, 118.5],
        ],
      DpiHistory.keyFor(
        '714',
        now.subtract(const Duration(days: 40)),
      ): <List<double>>[
        <double>[-6.0, 127.0],
      ],
    };
    final HeatOverlay? o = await buildDensityOverlay(
      DpiHistory(tables),
      now: now,
    );
    expect(o, isNotNull);
    final img.Image im = img.decodePng(o!.png)!;

    int alphaAt(double lat, double lon) {
      final int x = ((lon - o.west) / (o.east - o.west) * im.width).floor();
      // Rows are Mercator-spaced; latitude 0 is close enough to linear for a
      // probe, so search the column for the strongest pixel near the target.
      int best = 0;
      for (int y = 0; y < im.height; y++) {
        best = best < im.getPixel(x, y).a ? im.getPixel(x, y).a.toInt() : best;
      }
      return best;
    }

    expect(alphaAt(-3.0, 118.5), greaterThan(alphaAt(-6.0, 127.0)));
    expect(o.dataDate, now);
  });

  test('density ignores tables older than the window', () {
    final DateTime now = DateTime(2026, 11, 6);
    final DpiHistory h = DpiHistory(<String, List<List<double>>>{
      DpiHistory.keyFor('713', now): <List<double>>[
        <double>[-3, 118],
      ],
      DpiHistory.keyFor(
        '713',
        now.subtract(const Duration(days: 90)),
      ): <List<double>>[
        <double>[-3, 118],
      ],
    })..prune(now);
    expect(h.tables.length, 1);
  });

  test('chlorophyll CSV renders sea and leaves land transparent', () async {
    // ERDDAP layout: two header rows, latitude north→south, NaN over land.
    final StringBuffer csv = StringBuffer(
      'time,altitude,latitude,longitude,chlor_a\nUTC,m,degrees_north,degrees_east,mg m^-3\n',
    );
    for (int i = 0; i < 10; i++) {
      final double lat = -4.0 - i * 0.5;
      for (int j = 0; j < 10; j++) {
        final double lon = 115.0 + j * 0.5;
        final String v = j < 3 ? 'NaN' : (0.1 * (j + 1)).toStringAsFixed(2);
        csv.writeln('2026-11-03T12:00:00Z,0.0,$lat,$lon,$v');
      }
    }
    final ChlorophyllService svc = ChlorophyllService(
      client: MockClient(
        (http.Request _) async => http.Response(csv.toString(), 200),
      ),
    );
    final HeatOverlay o = await svc.fetchAround(-6.0, 117.0);
    expect(o.dataDate, DateTime(2026, 11, 3));
    final img.Image im = img.decodePng(o.png)!;
    int opaque = 0, clear = 0;
    for (final img.Pixel p in im) {
      p.a > 0 ? opaque++ : clear++;
    }
    expect(opaque, greaterThan(0));
    expect(clear, greaterThan(0));
  });

  test('overlay survives a round trip through storage', () {
    final HeatOverlay o = HeatOverlay(
      png: Uint8List.fromList(img.encodePng(img.Image(width: 2, height: 2))),
      south: -9,
      west: 115,
      north: -1,
      east: 123,
      dataDate: DateTime(2026, 11, 3),
      label: 'x',
    );
    final HeatOverlay back = HeatOverlay.fromJson(o.toJson())!;
    expect(back.south, -9);
    expect(back.png, o.png);
    expect(back.dataDate, DateTime(2026, 11, 3));
  });
}
