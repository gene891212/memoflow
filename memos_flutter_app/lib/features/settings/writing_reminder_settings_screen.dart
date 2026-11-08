import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../core/system_settings_launcher.dart';
import '../../core/top_toast.dart';
import '../../i18n/strings.g.dart';
import '../../state/settings/reminder_settings_provider.dart';
import '../../state/system/reminder_scheduler.dart';
import '../../state/system/reminder_utils.dart';
import 'settings_ui.dart';

/// Turns the daily writing reminder on or off from any settings surface.
///
/// Asks for the notification permission when enabling, reschedules, and puts
/// the previous value back if scheduling fails. Returns whether the change
/// was applied.
Future<bool> setDailyWritingReminderEnabled(
  BuildContext context,
  WidgetRef ref,
  bool enabled,
) async {
  if (_writingToggleInFlight) return false;
  _writingToggleInFlight = true;
  final notifier = ref.read(reminderSettingsProvider.notifier);
  final scheduler = ref.read(reminderSchedulerProvider);
  final previous = ref.read(reminderSettingsProvider).writingReminderEnabled;
  try {
    if (enabled && !await _requestWritingPermission(context)) return false;
    await notifier.setWritingReminder(enabled: enabled);
    await scheduler.rescheduleAll(force: true);
    if (enabled && context.mounted) await _warnIfInexact(context);
    return true;
  } catch (_) {
    try {
      await notifier.setWritingReminder(enabled: previous);
      await scheduler.rescheduleAll(force: true);
    } catch (_) {
      /* The error below also covers restoring the prior schedule. */
    }
    if (context.mounted) _showWritingFailed(context);
    return false;
  } finally {
    _writingToggleInFlight = false;
  }
}

var _writingToggleInFlight = false;
int? _cachedAndroidSdkInt;

Future<int> _androidSdkInt() async {
  if (!Platform.isAndroid) return 0;
  final cached = _cachedAndroidSdkInt;
  if (cached != null) return cached;
  final info = await DeviceInfoPlugin().androidInfo;
  return _cachedAndroidSdkInt = info.version.sdkInt;
}

Future<bool> _notificationsGranted() async {
  final sdk = await _androidSdkInt();
  return sdk < 33 || await Permission.notification.isGranted;
}

Future<bool> _requestWritingPermission(BuildContext context) async {
  final sdk = await _androidSdkInt();
  final granted =
      sdk < 33 || (await Permission.notification.request()).isGranted;
  if (!context.mounted) return granted;
  final messenger = ScaffoldMessenger.of(context);
  if (granted) {
    messenger.hideCurrentSnackBar();
    return true;
  }
  messenger.showSnackBar(
    SnackBar(
      content: Text(context.t.strings.writingReminder.permissionDenied),
      action: SnackBarAction(
        label: context.t.strings.legacy.msg_open,
        onPressed: () =>
            SystemSettingsLauncher.open(SystemSettingsTarget.notifications),
      ),
    ),
  );
  return false;
}

Future<void> _warnIfInexact(BuildContext context) async {
  final exact = await SystemSettingsLauncher.canScheduleExactAlarms();
  if (context.mounted && !exact) {
    showTopToast(context, context.t.strings.writingReminder.delayed);
  }
}

void _showWritingFailed(BuildContext context) {
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text(context.t.strings.writingReminder.failed)),
  );
}

class WritingReminderSettingsScreen extends ConsumerStatefulWidget {
  const WritingReminderSettingsScreen({super.key});

  @override
  ConsumerState<WritingReminderSettingsScreen> createState() =>
      _WritingReminderSettingsScreenState();
}

class _WritingReminderSettingsScreenState
    extends ConsumerState<WritingReminderSettingsScreen>
    with WidgetsBindingObserver {
  var _saving = false;
  var _testing = false;
  bool? _notificationsAllowed;
  bool? _exactAllowed;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refreshPermissionStatus();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refreshPermissionStatus();
  }

  Future<void> _refreshPermissionStatus() async {
    if (!Platform.isAndroid) return;
    final granted = await _notificationsGranted();
    final exact = await SystemSettingsLauncher.canScheduleExactAlarms();
    if (!mounted) return;
    setState(() {
      _notificationsAllowed = granted;
      _exactAllowed = exact;
    });
  }

  Future<void> _toggle(bool enabled) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await setDailyWritingReminderEnabled(context, ref, enabled);
      await _refreshPermissionStatus();
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _pickTime(ReminderSettings settings) async {
    if (_saving) return;
    final picked = await showTimePicker(
      context: context,
      initialTime: timeOfDayFromMinutes(settings.writingReminderMinutes),
    );
    if (picked == null || !mounted) return;
    setState(() => _saving = true);
    try {
      await ref
          .read(reminderSettingsProvider.notifier)
          .setWritingReminder(minutes: minutesFromTimeOfDay(picked));
      await ref.read(reminderSchedulerProvider).rescheduleAll(force: true);
      if (settings.writingReminderEnabled && mounted) {
        await _warnIfInexact(context);
      }
    } catch (_) {
      if (mounted) _showWritingFailed(context);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _sendTest() async {
    if (_testing || _saving) return;
    setState(() => _testing = true);
    try {
      if (!await _requestWritingPermission(context)) return;
      final result = await ref
          .read(reminderSchedulerProvider)
          .scheduleWritingTestReminder();
      if (!mounted) return;
      if (!result.ok) {
        _showWritingFailed(context);
        return;
      }
      final strings = context.t.strings.writingReminder;
      showTopToast(
        context,
        result.exactUsed
            ? strings.testScheduled
            : '${strings.testScheduled} ${strings.delayed}',
      );
    } catch (_) {
      if (mounted) _showWritingFailed(context);
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  String? _permissionWarning(ReminderSettings settings) {
    if (!settings.writingReminderEnabled) return null;
    if (_notificationsAllowed == false) {
      return context.t.strings.writingReminder.permissionDenied;
    }
    if (_exactAllowed == false) return context.t.strings.writingReminder.delayed;
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(reminderSettingsProvider);
    final strings = context.t.strings.writingReminder;
    final warning = _permissionWarning(settings);
    final minutes = settings.writingReminderMinutes;
    final timeLabel =
        '${(minutes ~/ 60).toString().padLeft(2, '0')}:'
        '${(minutes % 60).toString().padLeft(2, '0')}';

    return SettingsPage(
      title: Text(strings.title),
      children: [
        SettingsSection(
          children: [
            SettingsToggleRow(
              label: strings.title,
              description: strings.description,
              value: settings.writingReminderEnabled,
              onChanged: _saving ? null : _toggle,
            ),
            if (warning != null) SettingsWarningRow(message: warning),
          ],
        ),
        const SizedBox(height: 16),
        SettingsSection(
          children: [
            SettingsValueRow(
              label: strings.time,
              value: timeLabel,
              enabled: !_saving,
              onTap: () => _pickTime(settings),
            ),
            SettingsValueRow(
              label: strings.test,
              value: context.t.strings.legacy.msg_send,
              icon: Icons.send_outlined,
              enabled: !_testing && !_saving,
              onTap: _sendTest,
            ),
          ],
        ),
      ],
    );
  }
}
