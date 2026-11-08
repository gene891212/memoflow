import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/location/device_location_service.dart';
import '../../data/logs/log_manager.dart';
import '../../data/models/location_settings.dart';
import '../../state/settings/location_settings_provider.dart';
import '../../i18n/strings.g.dart';
import '../location_picker/location_picker_i18n.dart';
import 'settings_ui.dart';

typedef LocationPermissionRequester = Future<void> Function();

class LocationSettingsScreen extends ConsumerStatefulWidget {
  const LocationSettingsScreen({super.key, this.requestLocationPermission});

  /// Shows the system permission dialog; throws [LocationException] when the
  /// user refuses. Defaults to [DeviceLocationService.ensurePermission].
  final LocationPermissionRequester? requestLocationPermission;

  @override
  ConsumerState<LocationSettingsScreen> createState() =>
      _LocationSettingsScreenState();
}

class _LocationSettingsScreenState
    extends ConsumerState<LocationSettingsScreen> {
  final _webKeyController = TextEditingController();
  final _securityKeyController = TextEditingController();
  final _baiduWebKeyController = TextEditingController();
  final _googleApiKeyController = TextEditingController();
  ProviderSubscription<LocationSettings>? _settingsSubscription;
  var _dirty = false;

  @override
  void initState() {
    super.initState();
    final settings = ref.read(locationSettingsProvider);
    _applySettings(settings);
    _settingsSubscription = ref.listenManual<LocationSettings>(
      locationSettingsProvider,
      (prev, next) {
        if (_dirty || !mounted) return;
        _applySettings(next);
      },
    );
  }

  @override
  void dispose() {
    _settingsSubscription?.close();
    _webKeyController.dispose();
    _securityKeyController.dispose();
    _baiduWebKeyController.dispose();
    _googleApiKeyController.dispose();
    super.dispose();
  }

  void _applySettings(LocationSettings settings) {
    _webKeyController.text = settings.amapWebKey;
    _securityKeyController.text = settings.amapSecurityKey;
    _baiduWebKeyController.text = settings.baiduWebKey;
    _googleApiKeyController.text = settings.googleApiKey;
    setState(() {});
  }

  void _markDirty() {
    if (_dirty) return;
    setState(() => _dirty = true);
  }

  /// Asks for location permission up front, when the user turns location on
  /// or picks the system provider, instead of waiting for the first pick.
  Future<void> _requestPermission() async {
    final request =
        widget.requestLocationPermission ??
        DeviceLocationService().ensurePermission;
    try {
      await request();
    } on LocationException catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(localizeLocationPickerError(context, error.code))),
      );
    } catch (error, stackTrace) {
      LogManager.instance.warn(
        'LocationSettings: permission_request_failed',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(locationSettingsProvider);
    final tokens = settingsPageTokens(context);

    return SettingsPage(
      title: Text(context.t.strings.legacy.msg_location),
      children: [
        SettingsSection(
          children: [
            SettingsToggleRow(
              label: context.t.strings.legacy.msg_enable_memo_location,
              description: context
                  .t
                  .strings
                  .legacy
                  .msg_show_location_metadata_memos_not_configured,
              value: settings.enabled,
              onChanged: (value) {
                ref.read(locationSettingsProvider.notifier).setEnabled(value);
                if (value) unawaited(_requestPermission());
              },
            ),
          ],
        ),
        const SizedBox(height: 16),
        SettingsSection(
          header: Text(context.t.strings.legacy.msg_provider),
          footer: Text(
            settings.provider == LocationServiceProvider.system
                ? context.t.strings.locationPicker.systemProviderFooter
                : context
                      .t
                      .strings
                      .legacy
                      .msg_memoflow_uses_system_location_permission_get,
          ),
          children: [
            SettingsMenuRow<LocationServiceProvider>(
              label: context.t.strings.legacy.msg_provider,
              value: settings.provider,
              values: const [
                LocationServiceProvider.system,
                LocationServiceProvider.amap,
                LocationServiceProvider.baidu,
                LocationServiceProvider.google,
              ],
              labelFor: (value) => _providerLabel(context, value),
              onChanged: (value) {
                _markDirty();
                ref.read(locationSettingsProvider.notifier).setProvider(value);
                if (value == LocationServiceProvider.system &&
                    settings.enabled) {
                  unawaited(_requestPermission());
                }
              },
            ),
            if (settings.provider == LocationServiceProvider.amap) ...[
              SettingsInputRow(
                label: context.t.strings.legacy.msg_web_api_key,
                hint: context.t.strings.legacy.msg_enter_amap_web_api_key,
                controller: _webKeyController,
                onChanged: (v) {
                  _markDirty();
                  ref.read(locationSettingsProvider.notifier).setAmapWebKey(v);
                },
              ),
              SettingsInputRow(
                label: context.t.strings.legacy.msg_security_key_sig,
                hint: context.t.strings.legacy.msg_optional_used_sign_requests,
                controller: _securityKeyController,
                onChanged: (v) {
                  _markDirty();
                  ref
                      .read(locationSettingsProvider.notifier)
                      .setAmapSecurityKey(v);
                },
              ),
            ],
            if (settings.provider == LocationServiceProvider.baidu)
              SettingsInputRow(
                label: context.t.strings.locationPicker.baiduKeyLabel,
                hint: context.t.strings.locationPicker.baiduKeyHint,
                controller: _baiduWebKeyController,
                onChanged: (v) {
                  _markDirty();
                  ref.read(locationSettingsProvider.notifier).setBaiduWebKey(v);
                },
              ),
            if (settings.provider == LocationServiceProvider.google)
              SettingsInputRow(
                label: context.t.strings.locationPicker.googleKeyLabel,
                hint: context.t.strings.locationPicker.googleKeyHint,
                controller: _googleApiKeyController,
                onChanged: (v) {
                  _markDirty();
                  ref
                      .read(locationSettingsProvider.notifier)
                      .setGoogleApiKey(v);
                },
              ),
            _PrecisionRow(
              label: context.t.strings.legacy.msg_location_precision,
              value: settings.precision,
              tokens: tokens,
              onChanged: (value) {
                _markDirty();
                ref.read(locationSettingsProvider.notifier).setPrecision(value);
              },
            ),
          ],
        ),
      ],
    );
  }

  String _providerLabel(BuildContext context, LocationServiceProvider value) {
    return switch (value) {
      LocationServiceProvider.system =>
        context.t.strings.locationPicker.systemProviderLabel,
      LocationServiceProvider.amap => context.t.strings.legacy.msg_amap_web_api,
      LocationServiceProvider.baidu =>
        context.t.strings.locationPicker.baiduProviderLabel,
      LocationServiceProvider.google =>
        context.t.strings.locationPicker.googleProviderLabel,
    };
  }
}

class _PrecisionRow extends StatelessWidget {
  const _PrecisionRow({
    required this.label,
    required this.value,
    required this.tokens,
    required this.onChanged,
  });

  final String label;
  final LocationPrecision value;
  final SettingsPageTokens tokens;
  final ValueChanged<LocationPrecision> onChanged;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final chipBg = colorScheme.surfaceContainerHighest.withValues(alpha: 0.55);
    final options = <(LocationPrecision, String)>[
      (LocationPrecision.province, context.t.strings.legacy.msg_province),
      (LocationPrecision.city, context.t.strings.legacy.msg_city),
      (LocationPrecision.district, context.t.strings.legacy.msg_district),
      (LocationPrecision.street, context.t.strings.legacy.msg_street),
    ];

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SettingsRowTitle(label),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: options
                .map(
                  (option) => _buildChip(
                    precision: option.$1,
                    text: option.$2,
                    chipBg: chipBg,
                    selectedColor: colorScheme.primary,
                  ),
                )
                .toList(growable: false),
          ),
        ],
      ),
    );
  }

  Widget _buildChip({
    required LocationPrecision precision,
    required String text,
    required Color chipBg,
    required Color selectedColor,
  }) {
    final selected = precision == value;
    return ChoiceChip(
      label: Text(text),
      selected: selected,
      onSelected: (_) => onChanged(precision),
      selectedColor: selectedColor,
      backgroundColor: chipBg,
      labelStyle: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w600,
        color: selected ? Colors.white : tokens.textMain,
      ),
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.compact,
    );
  }
}
