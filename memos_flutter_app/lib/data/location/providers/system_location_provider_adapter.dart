import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:geocoding/geocoding.dart';

import '../../logs/log_manager.dart';
import '../../models/location_settings.dart';
import '../location_provider_adapter.dart';
import '../models/canonical_coordinate.dart';
import '../models/location_candidate.dart';

typedef SystemPlacemarkLookup =
    Future<List<Placemark>> Function(double latitude, double longitude);

/// Reverse geocodes through the operating system's own geocoder
/// (`android.location.Geocoder` on Android, `CLGeocoder` on iOS).
///
/// It needs no API key. It has no place search, so the nearby and keyword
/// lookups return nothing. Where the OS has no geocoder (Windows, or Android
/// builds without a geocoding backend) it returns null and callers fall back
/// to coordinates.
class SystemLocationProviderAdapter implements LocationProviderAdapter {
  SystemLocationProviderAdapter({SystemPlacemarkLookup? lookup})
    : _lookup = lookup;

  final SystemPlacemarkLookup? _lookup;
  Geocoding? _geocoding;

  static bool get platformHasGeocoder => Platform.isAndroid || Platform.isIOS;

  @override
  CanonicalCoordinate fromProviderCoordinate(ProviderCoordinate coordinate) {
    return CanonicalCoordinate(
      latitude: coordinate.latitude,
      longitude: coordinate.longitude,
    );
  }

  @override
  ProviderCoordinate toProviderCoordinate(CanonicalCoordinate coordinate) {
    return ProviderCoordinate(
      latitude: coordinate.latitude,
      longitude: coordinate.longitude,
      system: ProviderCoordinateSystem.wgs84,
    );
  }

  @override
  Future<String?> reverseGeocode({
    required CanonicalCoordinate coordinate,
    required LocationSettings settings,
  }) async {
    final lookup = _lookup ?? _platformLookup();
    if (lookup == null) return null;
    try {
      final placemarks = await lookup(
        coordinate.latitude,
        coordinate.longitude,
      );
      for (final placemark in placemarks) {
        final label = formatSystemPlacemark(placemark, settings.precision);
        if (label != null) return label;
      }
      return null;
    } catch (error, stackTrace) {
      LogManager.instance.warn(
        'SystemLocationProviderAdapter: reverse_geocode_failed',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  @override
  Future<List<LocationCandidate>> searchNearby({
    required CanonicalCoordinate coordinate,
    required LocationSettings settings,
    int radiusMeters = 1000,
    int limit = 10,
  }) async {
    return const <LocationCandidate>[];
  }

  @override
  Future<List<LocationCandidate>> searchByKeyword({
    required String query,
    required CanonicalCoordinate coordinate,
    required LocationSettings settings,
    int radiusMeters = 1000,
    int limit = 10,
  }) async {
    return const <LocationCandidate>[];
  }

  SystemPlacemarkLookup? _platformLookup() {
    if (!platformHasGeocoder) return null;
    final geocoding = _geocoding ??= Geocoding();
    return (latitude, longitude) async {
      if (!await geocoding.isPresent()) {
        LogManager.instance.warn(
          'SystemLocationProviderAdapter: geocoder_not_present',
        );
        return const <Placemark>[];
      }
      return geocoding.placemarkFromCoordinates(latitude, longitude);
    };
  }
}

final _cjkPattern = RegExp(r'[぀-ヿ㐀-鿿가-힯]');

/// Builds a display label from a system placemark at the given precision.
///
/// CJK addresses read from the largest region down with no separator
/// (台北市大安區); other addresses read from the smallest part up, comma
/// separated (Mitte, Berlin).
@visibleForTesting
String? formatSystemPlacemark(Placemark placemark, LocationPrecision precision) {
  String read(String? value) => (value ?? '').trim();

  final province = read(placemark.administrativeArea);
  final city = read(placemark.locality).isNotEmpty
      ? read(placemark.locality)
      : read(placemark.subAdministrativeArea);
  final district = read(placemark.subLocality);
  final thoroughfare = read(placemark.thoroughfare);
  final number = read(placemark.subThoroughfare);
  final street = thoroughfare.isEmpty
      ? read(placemark.street)
      : number.isEmpty
      ? thoroughfare
      : _cjkPattern.hasMatch(thoroughfare)
      ? '$thoroughfare$number'
      : '$thoroughfare $number';

  final candidates = switch (precision) {
    LocationPrecision.province => [province],
    LocationPrecision.city => [province, city],
    LocationPrecision.district => [province, city, district],
    LocationPrecision.street => [province, city, district, street],
  };

  final parts = <String>[];
  for (final part in candidates) {
    if (part.isEmpty) continue;
    // Skip a part another one already contains (e.g. 台北市 inside 台北市).
    if (parts.any((existing) => existing.contains(part))) continue;
    parts.add(part);
  }
  if (parts.isEmpty) {
    final fallback = [
      read(placemark.name),
      read(placemark.country),
    ].firstWhere((value) => value.isNotEmpty, orElse: () => '');
    return fallback.isEmpty ? null : fallback;
  }

  final isCjk = parts.any(_cjkPattern.hasMatch);
  return isCjk ? parts.join() : parts.reversed.join(', ');
}
