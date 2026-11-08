import 'package:flutter_test/flutter_test.dart';
import 'package:geocoding/geocoding.dart';
import 'package:memos_flutter_app/data/location/models/canonical_coordinate.dart';
import 'package:memos_flutter_app/data/location/providers/system_location_provider_adapter.dart';
import 'package:memos_flutter_app/data/models/location_settings.dart';

void main() {
  const taipei = Placemark(
    administrativeArea: '台北市',
    locality: '台北市',
    subLocality: '大安區',
    thoroughfare: '忠孝東路四段',
    subThoroughfare: '1號',
  );
  const berlin = Placemark(
    administrativeArea: 'Berlin',
    locality: 'Berlin',
    subLocality: 'Mitte',
    thoroughfare: 'Unter den Linden',
    subThoroughfare: '77',
    country: 'Germany',
  );

  group('formatSystemPlacemark', () {
    test('joins CJK parts large to small and drops duplicates', () {
      expect(
        formatSystemPlacemark(taipei, LocationPrecision.city),
        '台北市',
      );
      expect(
        formatSystemPlacemark(taipei, LocationPrecision.district),
        '台北市大安區',
      );
      expect(
        formatSystemPlacemark(taipei, LocationPrecision.street),
        '台北市大安區忠孝東路四段1號',
      );
    });

    test('joins other parts small to large with commas', () {
      expect(
        formatSystemPlacemark(berlin, LocationPrecision.district),
        'Mitte, Berlin',
      );
      expect(
        formatSystemPlacemark(berlin, LocationPrecision.street),
        'Unter den Linden 77, Mitte, Berlin',
      );
    });

    test('falls back to the name or country, then null', () {
      expect(
        formatSystemPlacemark(
          const Placemark(country: 'Japan'),
          LocationPrecision.city,
        ),
        'Japan',
      );
      expect(
        formatSystemPlacemark(const Placemark(), LocationPrecision.city),
        isNull,
      );
    });
  });

  group('SystemLocationProviderAdapter', () {
    const coordinate = CanonicalCoordinate(latitude: 25.04, longitude: 121.54);
    final settings = LocationSettings.defaults.copyWith(
      enabled: true,
      precision: LocationPrecision.district,
    );

    test('uses the first placemark that yields a label', () async {
      final adapter = SystemLocationProviderAdapter(
        lookup: (_, _) async => const [Placemark(), taipei],
      );

      final label = await adapter.reverseGeocode(
        coordinate: coordinate,
        settings: settings,
      );

      expect(label, '台北市大安區');
    });

    test('returns null when the lookup throws', () async {
      final adapter = SystemLocationProviderAdapter(
        lookup: (_, _) async => throw Exception('no geocoder'),
      );

      final label = await adapter.reverseGeocode(
        coordinate: coordinate,
        settings: settings,
      );

      expect(label, isNull);
    });

    test('has no place search', () async {
      final adapter = SystemLocationProviderAdapter(
        lookup: (_, _) async => const [taipei],
      );

      expect(
        await adapter.searchNearby(coordinate: coordinate, settings: settings),
        isEmpty,
      );
      expect(
        await adapter.searchByKeyword(
          query: 'cafe',
          coordinate: coordinate,
          settings: settings,
        ),
        isEmpty,
      );
    });
  });

  test('system is the default provider and survives a JSON round trip', () {
    expect(LocationSettings.defaults.provider, LocationServiceProvider.system);
    final restored = LocationSettings.fromJson(
      LocationSettings.defaults.toJson(),
    );
    expect(restored.provider, LocationServiceProvider.system);
    expect(
      LocationSettings.fromJson(const {'provider': 'amap'}).provider,
      LocationServiceProvider.amap,
    );
  });
}
