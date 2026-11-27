import 'package:flutter_test/flutter_test.dart';

import 'package:fishguard_app/models/models.dart';

void main() {
  // Real case from the field: boat near Sungguminasa, KKP WPP 713 point 6
  // north of Makassar. The app used to show "179° Selatan" — steering a
  // sailor the opposite way.
  final DpiPoint p6 = DpiPoint(
    nomor: 6,
    lat: -4.436111,
    lon: 119.451111,
    lonDms: '',
    latDms: '',
    wpp: '713',
    date: DateTime(2026, 11, 6),
  );
  const double boatLat = -5.20, boatLon = 119.45;

  test('bearing from the boat to a point due north is about 0°', () {
    final double b = p6.bearingFrom(boatLat, boatLon);
    expect(b < 5 || b > 355, isTrue, reason: 'got $b');
  });

  test('bearingTo is the reverse direction', () {
    final double b = p6.bearingTo(boatLat, boatLon);
    expect(b, closeTo(180, 5));
  });
}
