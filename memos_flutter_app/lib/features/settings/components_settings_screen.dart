import 'dart:async';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../core/app_localization.dart';
import '../../data/models/image_bed_settings.dart';
import '../../data/models/location_settings.dart';
import '../../data/models/webdav_settings.dart';
import '../../state/settings/image_bed_settings_provider.dart';
import '../../state/settings/image_compression_settings_provider.dart';
import '../../state/settings/location_settings_provider.dart';
import '../../state/settings/memo_template_settings_provider.dart';
import '../../state/settings/device_preferences_provider.dart';
import '../../state/system/reminder_scheduler.dart';
import '../../state/settings/reminder_settings_provider.dart';
import '../../state/webdav/webdav_settings_provider.dart';
import '../reminders/reminder_settings_screen.dart';
import 'image_bed_settings_screen.dart';
import 'image_compression_settings_screen.dart';
import 'location_settings_screen.dart';
import 'template_settings_screen.dart';
import 'webdav_sync_screen.dart';
import 'writing_reminder_settings_screen.dart';
import '../../i18n/strings.g.dart';
import 'settings_ui.dart';

class ComponentsSettingsScreen extends ConsumerWidget {
  const ComponentsSettingsScreen({super.key, this.showBackButton = true});

  final bool showBackButton;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final prefs = ref.watch(devicePreferencesProvider);
    final reminderSettings = ref.watch(reminderSettingsProvider);
    final imageBedSettings = ref.watch(imageBedSettingsProvider);
    final imageCompressionSettings = ref.watch(
      imageCompressionSettingsProvider,
    );
    final locationSettings = ref.watch(locationSettingsProvider);
    final templateSettings = ref.watch(memoTemplateSettingsProvider);
    final webDavSettings = ref.watch(webDavSettingsProvider);

    return SettingsPage(
      showBackButton: showBackButton,
      title: Text(context.t.strings.legacy.msg_components),
      actions: [
        Padding(
          padding: const EdgeInsetsDirectional.only(end: 12),
          child: SettingsHelpButton(
            message: context.t.strings.componentsSettings.statusHelp,
          ),
        ),
      ],
      contentKey: const ValueKey<String>('components.boundedContent'),
      children: [
        SettingsFeatureModule(
          title: context.t.strings.legacy.msg_memo_reminders_2,
          tooltip: context.t.strings.legacy.msg_enable_reminders_memos,
          status: _enabledStatus(reminderSettings.enabled),
          value: reminderSettings.enabled,
          onChanged: (v) async {
            if (v) {
              final granted = await _requestReminderPermissions(context);
              if (!granted) return;
            }
            ref.read(reminderSettingsProvider.notifier).setEnabled(v);
            await ref.read(reminderSchedulerProvider).rescheduleAll();
          },
          onOpen: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => const ReminderSettingsScreen(),
            ),
          ),
        ),
        if (Platform.isAndroid)
          SettingsFeatureModule(
            title: context.t.strings.writingReminder.title,
            tooltip: context.t.strings.writingReminder.description,
            status: _enabledStatus(reminderSettings.writingReminderEnabled),
            value: reminderSettings.writingReminderEnabled,
            onChanged: (v) => setDailyWritingReminderEnabled(context, ref, v),
            onOpen: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => const WritingReminderSettingsScreen(),
              ),
            ),
          ),
        SettingsFeatureModule(
          title: context.t.strings.legacy.msg_third_party_share,
          tooltip: context
              .t
              .strings
              .legacy
              .msg_allow_sharing_links_images_other_apps,
          status: _enabledStatus(prefs.thirdPartyShareEnabled),
          value: prefs.thirdPartyShareEnabled,
          onChanged: (nextValue) async {
            if (!nextValue) {
              ref
                  .read(devicePreferencesProvider.notifier)
                  .setThirdPartyShareEnabled(false);
              return;
            }
            final acknowledged = await _confirmThirdPartyShareEnable(context);
            if (!acknowledged) return;
            ref
                .read(devicePreferencesProvider.notifier)
                .setThirdPartyShareEnabled(true);
          },
        ),
        SettingsFeatureModule(
          title: context.t.strings.legacy.msg_image_bed_2,
          tooltip:
              context.t.strings.legacy.msg_upload_images_image_bed_append_links,
          status: _configuredStatus(
            enabled: imageBedSettings.enabled,
            configured: _imageBedConfigured(imageBedSettings),
          ),
          value: imageBedSettings.enabled,
          onChanged: (v) =>
              ref.read(imageBedSettingsProvider.notifier).setEnabled(v),
          onOpen: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => const ImageBedSettingsScreen(),
            ),
          ),
        ),
        SettingsFeatureModule(
          title: context.t.strings.legacy.msg_image_compression,
          tooltip: context.t.strings.legacy.msg_image_compression_desc,
          status: _enabledStatus(imageCompressionSettings.enabled),
          value: imageCompressionSettings.enabled,
          onChanged: (v) =>
              ref.read(imageCompressionSettingsProvider.notifier).setEnabled(v),
          onOpen: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => const ImageCompressionSettingsScreen(),
            ),
          ),
        ),
        SettingsFeatureModule(
          title: context.t.strings.componentsSettings.locationPermission,
          tooltip: context
              .t
              .strings
              .legacy
              .msg_attach_location_info_memos_show_subtle,
          status: _configuredStatus(
            enabled: locationSettings.enabled,
            configured: _locationConfigured(locationSettings),
          ),
          value: locationSettings.enabled,
          onChanged: (v) =>
              ref.read(locationSettingsProvider.notifier).setEnabled(v),
          onOpen: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => const LocationSettingsScreen(),
            ),
          ),
        ),
        SettingsFeatureModule(
          title: context.t.strings.componentsSettings.manageTemplates,
          tooltip: context.t.strings.legacy.msg_template_feature_manage_desc,
          status: _enabledStatus(templateSettings.enabled),
          value: templateSettings.enabled,
          onChanged: (v) =>
              ref.read(memoTemplateSettingsProvider.notifier).setEnabled(v),
          onOpen: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => const TemplateSettingsScreen(),
            ),
          ),
        ),
        SettingsFeatureModule(
          title: context.t.strings.componentsSettings.webdavConnection,
          tooltip:
              context.t.strings.legacy.msg_sync_settings_webdav_across_devices,
          status: _configuredStatus(
            enabled: webDavSettings.enabled,
            configured: _webDavConfigured(webDavSettings),
          ),
          value: webDavSettings.enabled,
          onChanged: (v) =>
              ref.read(webDavSettingsProvider.notifier).setEnabled(v),
          onOpen: () => Navigator.of(context).push(
            MaterialPageRoute<void>(builder: (_) => const WebDavSyncScreen()),
          ),
        ),
      ],
    );
  }
}

SettingsFeatureStatus _enabledStatus(bool enabled) {
  return enabled
      ? SettingsFeatureStatus.enabledHealthy
      : SettingsFeatureStatus.disabledConfigured;
}

SettingsFeatureStatus _configuredStatus({
  required bool enabled,
  required bool configured,
}) {
  if (!configured) return SettingsFeatureStatus.notConfigured;
  return enabled
      ? SettingsFeatureStatus.enabledHealthy
      : SettingsFeatureStatus.disabledConfigured;
}

bool _imageBedConfigured(ImageBedSettings settings) {
  final hasEndpoint = settings.baseUrl.trim().isNotEmpty;
  final hasToken = settings.authToken?.trim().isNotEmpty ?? false;
  final hasPasswordLogin =
      settings.email.trim().isNotEmpty && settings.password.trim().isNotEmpty;
  return hasEndpoint && (hasToken || hasPasswordLogin);
}

bool _locationConfigured(LocationSettings settings) {
  return switch (settings.provider) {
    LocationServiceProvider.system => true,
    LocationServiceProvider.amap =>
      settings.amapWebKey.trim().isNotEmpty &&
          settings.amapSecurityKey.trim().isNotEmpty,
    LocationServiceProvider.baidu => settings.baiduWebKey.trim().isNotEmpty,
    LocationServiceProvider.google => settings.googleApiKey.trim().isNotEmpty,
  };
}

bool _webDavConfigured(WebDavSettings settings) {
  return settings.serverUrl.trim().isNotEmpty &&
      settings.username.trim().isNotEmpty &&
      settings.password.trim().isNotEmpty;
}

Future<bool> _requestReminderPermissions(BuildContext context) async {
  if (!Platform.isAndroid) return true;

  final confirmed =
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(context.t.strings.legacy.msg_enable_reminder_permissions),
          content: Text(
            context
                .t
                .strings
                .legacy
                .msg_notification_exact_alarm_permissions_required_send,
          ),
          actions: [
            TextButton(
              onPressed: () => context.safePop(false),
              child: Text(context.t.strings.legacy.msg_cancel_2),
            ),
            FilledButton(
              onPressed: () => context.safePop(true),
              child: Text(context.t.strings.legacy.msg_grant),
            ),
          ],
        ),
      ) ??
      false;
  if (!confirmed) return false;

  final sdkInt = await _getAndroidSdkInt();
  var notificationStatus = PermissionStatus.granted;
  var exactAlarmStatus = PermissionStatus.granted;
  if (Platform.isAndroid && sdkInt >= 33) {
    notificationStatus = await Permission.notification.request();
  }
  if (Platform.isAndroid && sdkInt >= 31) {
    exactAlarmStatus = await Permission.scheduleExactAlarm.request();
  }
  final granted = notificationStatus.isGranted && exactAlarmStatus.isGranted;
  if (!context.mounted) return granted;
  if (!granted) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          context.t.strings.legacy.msg_permissions_denied_reminders_disabled,
        ),
      ),
    );
  }
  return granted;
}

Future<bool> _confirmThirdPartyShareEnable(BuildContext context) async {
  return await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => const ThirdPartyShareCopyrightDialog(),
      ) ??
      false;
}

Future<int> _getAndroidSdkInt() async {
  if (!Platform.isAndroid) return 0;
  final info = await DeviceInfoPlugin().androidInfo;
  return info.version.sdkInt;
}

class ThirdPartyShareCopyrightDialog extends StatefulWidget {
  const ThirdPartyShareCopyrightDialog({super.key});

  @override
  State<ThirdPartyShareCopyrightDialog> createState() =>
      _ThirdPartyShareCopyrightDialogState();
}

class _ThirdPartyShareCopyrightDialogState
    extends State<ThirdPartyShareCopyrightDialog> {
  static const int _initialCountdownSeconds = 5;

  late int _secondsRemaining = _initialCountdownSeconds;
  bool _acknowledged = false;
  Timer? _countdownTimer;

  @override
  void initState() {
    super.initState();
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) return;
      if (_secondsRemaining <= 1) {
        timer.cancel();
        setState(() {
          _secondsRemaining = 0;
        });
        return;
      }
      setState(() {
        _secondsRemaining -= 1;
      });
    });
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final checkboxEnabled = _secondsRemaining == 0;

    return AlertDialog(
      title: Text(context.t.strings.componentsSettings.copyrightTitle),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                context.t.strings.componentsSettings.copyrightBody,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              const SizedBox(height: 16),
              CheckboxListTile(
                value: _acknowledged,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(
                  _secondsRemaining > 0
                      ? context.t.strings.componentsSettings
                            .acknowledgeCountdown(seconds: _secondsRemaining)
                      : context.t.strings.componentsSettings.acknowledge,
                ),
                onChanged: checkboxEnabled
                    ? (checked) {
                        setState(() {
                          _acknowledged = checked ?? false;
                        });
                      }
                    : null,
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => context.safePop(false),
          child: Text(context.t.strings.legacy.msg_cancel_2),
        ),
        FilledButton(
          onPressed: _acknowledged ? () => context.safePop(true) : null,
          child: Text(context.t.strings.componentsSettings.enable),
        ),
      ],
    );
  }
}
