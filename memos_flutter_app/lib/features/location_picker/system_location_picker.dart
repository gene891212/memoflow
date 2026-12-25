import 'dart:async';

import 'package:flutter/material.dart';

import '../../data/location/device_location_service.dart';
import '../../data/location/location_provider_adapter.dart';
import '../../data/location/models/canonical_coordinate.dart';
import '../../data/models/location_settings.dart';
import '../../data/models/memo_location.dart';
import '../../i18n/strings.g.dart';
import 'location_picker_i18n.dart';
import 'location_picker_logger.dart';

typedef CurrentCoordinateReader = Future<CanonicalCoordinate> Function();

/// Picks a location with the device's own position and the OS geocoder: no
/// map, no place search. The user can edit the looked-up name before saving.
class SystemLocationPickerController extends ChangeNotifier {
  SystemLocationPickerController({
    required this.adapter,
    required this.settings,
    MemoLocation? initialLocation,
    CurrentCoordinateReader? readCurrentCoordinate,
  }) : _readCurrentCoordinate =
           readCurrentCoordinate ?? _defaultReadCurrentCoordinate,
       _coordinate = initialLocation == null
           ? null
           : CanonicalCoordinate(
               latitude: initialLocation.latitude,
               longitude: initialLocation.longitude,
             ),
       _suggestedName = initialLocation?.placeholder.trim() ?? '';

  final LocationProviderAdapter adapter;
  final LocationSettings settings;
  final CurrentCoordinateReader _readCurrentCoordinate;

  CanonicalCoordinate? _coordinate;
  String _suggestedName;
  int _suggestedNameRevision = 0;
  bool _locating = false;
  bool _addressMissing = false;
  String? _errorMessage;
  int _requestId = 0;
  bool _disposed = false;

  CanonicalCoordinate? get coordinate => _coordinate;
  bool get locating => _locating;

  /// The name looked up for the position; the panel copies it into its text
  /// field each time [suggestedNameRevision] changes.
  String get suggestedName => _suggestedName;
  int get suggestedNameRevision => _suggestedNameRevision;

  /// True when the OS geocoder found no address for the current position.
  bool get addressMissing => _addressMissing;
  String? get errorMessage => _errorMessage;
  bool get canConfirm => _coordinate != null && !_locating;

  static Future<CanonicalCoordinate> _defaultReadCurrentCoordinate() async {
    final position = await DeviceLocationService().getCurrentPosition();
    return CanonicalCoordinate(
      latitude: position.latitude,
      longitude: position.longitude,
    );
  }

  /// Reads the current position, then fills the name from the OS geocoder.
  Future<void> locate() async {
    final requestId = ++_requestId;
    _locating = true;
    _addressMissing = false;
    _errorMessage = null;
    _notify();
    try {
      final coordinate = await _readCurrentCoordinate();
      if (_disposed || requestId != _requestId) return;
      _coordinate = coordinate;
      _notify();
      final label = (await adapter.reverseGeocode(
        coordinate: coordinate,
        settings: settings,
      ))?.trim();
      if (_disposed || requestId != _requestId) return;
      if (label != null && label.isNotEmpty) {
        _suggestedName = label;
        _suggestedNameRevision++;
      } else {
        _addressMissing = true;
      }
      LocationPickerLogger.info(
        'system_locate_success',
        context: {'hasAddress': !_addressMissing},
      );
    } catch (error) {
      if (_disposed || requestId != _requestId) return;
      LocationPickerLogger.warn(
        'system_locate_failed',
        context: {'error': error.toString()},
      );
      _errorMessage = error.toString();
    }
    _locating = false;
    _notify();
  }

  MemoLocation? confirm(String name) {
    final coordinate = _coordinate;
    if (coordinate == null) return null;
    return MemoLocation(
      placeholder: name.trim(),
      latitude: coordinate.latitude,
      longitude: coordinate.longitude,
    );
  }

  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class SystemLocationPickerPanel extends StatefulWidget {
  const SystemLocationPickerPanel({super.key, required this.controller});

  final SystemLocationPickerController controller;

  @override
  State<SystemLocationPickerPanel> createState() =>
      _SystemLocationPickerPanelState();
}

class _SystemLocationPickerPanelState extends State<SystemLocationPickerPanel> {
  late final TextEditingController _nameController;
  late int _appliedRevision;

  SystemLocationPickerController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _nameController = TextEditingController(text: controller.suggestedName);
    _appliedRevision = controller.suggestedNameRevision;
    controller.addListener(_applySuggestedName);
  }

  void _applySuggestedName() {
    if (_appliedRevision == controller.suggestedNameRevision) return;
    _appliedRevision = controller.suggestedNameRevision;
    _nameController.text = controller.suggestedName;
  }

  @override
  void dispose() {
    controller.removeListener(_applySuggestedName);
    _nameController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final strings = context.t.strings;
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final coordinate = controller.coordinate;
        final errorText = localizeLocationPickerError(
          context,
          controller.errorMessage,
        );
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                strings.legacy.msg_select_location,
                style: theme.textTheme.titleMedium,
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _nameController,
                decoration: InputDecoration(
                  labelText: strings.locationPicker.systemPlaceName,
                  hintText: strings.locationPicker.systemPlaceNameHint,
                  prefixIcon: const Icon(Icons.place_outlined),
                  filled: true,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: controller.locating
                        ? Text(
                            strings.legacy.msg_locating,
                            style: theme.textTheme.bodySmall,
                          )
                        : coordinate == null
                        ? const SizedBox.shrink()
                        : Wrap(
                            spacing: 12,
                            runSpacing: 4,
                            children: [
                              Text(
                                strings.locationPicker.latitudeValue(
                                  value: coordinate.latitude.toStringAsFixed(6),
                                ),
                                style: theme.textTheme.bodySmall,
                              ),
                              Text(
                                strings.locationPicker.longitudeValue(
                                  value: coordinate.longitude.toStringAsFixed(
                                    6,
                                  ),
                                ),
                                style: theme.textTheme.bodySmall,
                              ),
                            ],
                          ),
                  ),
                  TextButton.icon(
                    onPressed: controller.locating ? null : controller.locate,
                    icon: controller.locating
                        ? const SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.my_location),
                    label: Text(strings.locationPicker.systemRelocate),
                  ),
                ],
              ),
              if (controller.addressMissing)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    strings.locationPicker.systemNoAddress,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              if (errorText.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    errorText,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Navigator.of(context).pop(),
                      child: Text(strings.common.cancel),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton(
                      onPressed: controller.canConfirm
                          ? () => Navigator.of(
                              context,
                            ).pop(controller.confirm(_nameController.text))
                          : null,
                      child: Text(strings.common.confirm),
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

Future<MemoLocation?> showSystemLocationPicker({
  required BuildContext context,
  required LocationProviderAdapter adapter,
  required LocationSettings settings,
  required bool useDialog,
  MemoLocation? initialLocation,
}) async {
  final controller = SystemLocationPickerController(
    adapter: adapter,
    settings: settings,
    initialLocation: initialLocation,
  );
  if (initialLocation == null) unawaited(controller.locate());
  try {
    if (useDialog) {
      return await showDialog<MemoLocation>(
        context: context,
        builder: (_) => Dialog(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: SystemLocationPickerPanel(controller: controller),
          ),
        ),
      );
    }
    return await showModalBottomSheet<MemoLocation>(
      context: context,
      isScrollControlled: true,
      useRootNavigator: true,
      builder: (sheetContext) => SafeArea(
        top: false,
        child: Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.of(sheetContext).viewInsets.bottom,
          ),
          child: SystemLocationPickerPanel(controller: controller),
        ),
      ),
    );
  } finally {
    controller.dispose();
  }
}
