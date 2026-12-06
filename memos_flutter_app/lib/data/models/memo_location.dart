class MemoLocation {
  const MemoLocation({
    required this.placeholder,
    required this.latitude,
    required this.longitude,
  });

  final String placeholder;
  final double latitude;
  final double longitude;

  bool get hasPlaceholder => placeholder.trim().isNotEmpty;

  String displayText({int fractionDigits = 6}) {
    if (hasPlaceholder) return placeholder.trim();
    final lat = _formatDouble(latitude, fractionDigits);
    final lng = _formatDouble(longitude, fractionDigits);
    return '$lat, $lng';
  }

  MemoLocation copyWith({
    String? placeholder,
    double? latitude,
    double? longitude,
  }) {
    return MemoLocation(
      placeholder: placeholder ?? this.placeholder,
      latitude: latitude ?? this.latitude,
      longitude: longitude ?? this.longitude,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'placeholder': placeholder,
      'latitude': latitude,
      'longitude': longitude,
    };
  }

  /// Distinguish a legal clear from a malformed value. v0.31's JSON gateway
  /// emits scalar defaults for a present Location but omits an unset Location.
  static MemoLocation? decodeQueuedField(Object? raw) {
    if (raw == null) return null;
    if (raw is Map &&
        raw.keys.every(
          const {'placeholder', 'latitude', 'longitude'}.contains,
        )) {
      final placeholder = raw['placeholder'];
      final latitude = raw['latitude'];
      final longitude = raw['longitude'];
      if (placeholder is String &&
          latitude is num &&
          latitude.isFinite &&
          latitude.abs() <= 90 &&
          longitude is num &&
          longitude.isFinite &&
          longitude.abs() <= 180) {
        return MemoLocation(
          placeholder: placeholder,
          latitude: latitude.toDouble(),
          longitude: longitude.toDouble(),
        );
      }
    }
    throw const FormatException('Unverified memo location');
  }

  static bool sameValue(MemoLocation? a, MemoLocation? b) =>
      a?.placeholder == b?.placeholder &&
      a?.latitude == b?.latitude &&
      a?.longitude == b?.longitude;

  static MemoLocation? fromJson(Map<String, dynamic> json) {
    final lat = _readDouble(json['latitude']);
    final lng = _readDouble(json['longitude']);
    if (lat == null || lng == null) return null;
    return MemoLocation(
      placeholder: (json['placeholder'] as String?) ?? '',
      latitude: lat,
      longitude: lng,
    );
  }

  static double? _readDouble(dynamic value) {
    if (value is double) return value;
    if (value is int) return value.toDouble();
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value.trim());
    return null;
  }

  static String _formatDouble(double value, int fractionDigits) {
    if (!value.isFinite) return value.toString();
    return value.toStringAsFixed(fractionDigits);
  }
}
