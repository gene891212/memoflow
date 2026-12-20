import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/app_localization.dart';
import '../../core/top_toast.dart';
import '../../data/api/memos_pilot_writes.dart';
import '../../data/models/shortcut.dart';
import '../../i18n/strings.g.dart';
import '../../platform/widgets/platform_list_section.dart';

import '../../state/settings/device_preferences_provider.dart';
import '../../state/settings/user_settings_provider.dart';

import 'server_write_availability.dart';
import 'shortcut_editor_screen.dart';
import 'settings_ui.dart';

class ShortcutsSettingsScreen extends ConsumerStatefulWidget {
  const ShortcutsSettingsScreen({super.key});

  @override
  ConsumerState<ShortcutsSettingsScreen> createState() =>
      _ShortcutsSettingsScreenState();
}

class _ShortcutsSettingsScreenState
    extends ConsumerState<ShortcutsSettingsScreen> {
  ShortcutSource? _savingScope;

  bool _isCurrent(ShortcutSource scope) =>
      scope == ref.read(shortcutScopeProvider);

  Future<void> _openEditor(ShortcutSource scope, {Shortcut? shortcut}) async {
    if (!mounted || !_isCurrent(scope) || _savingScope == scope) return;
    final result = await openShortcutEditor(
      context,
      scope: scope,
      shortcut: shortcut,
    );
    if (!mounted || result == null || !_isCurrent(scope)) return;
    await _saveShortcut(
      scope: scope,
      shortcut: shortcut,
      title: result.title,
      filter: result.filter,
    );
  }

  Future<void> _saveShortcut({
    required ShortcutSource scope,
    required Shortcut? shortcut,
    required String title,
    required String filter,
  }) async {
    if (!mounted || !_isCurrent(scope) || _savingScope == scope) return;
    final source = ref.read(shortcutSourceProvider);
    setState(() => _savingScope = scope);
    try {
      await ref
          .read(shortcutActionsProvider)
          .save(
            source: source,
            shortcut: shortcut,
            title: title,
            filter: filter,
          );
      if (!mounted || !_isCurrent(scope)) return;
      showTopToast(context, context.t.strings.legacy.msg_saved_2);
    } catch (e) {
      if (!mounted || !_isCurrent(scope)) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            context.t.strings.legacy.msg_save_failed_3(
              e: presentServerWriteError(context, e),
            ),
          ),
        ),
      );
    } finally {
      if (mounted && _isCurrent(scope) && _savingScope == scope) {
        setState(() => _savingScope = null);
      }
    }
  }

  Future<void> _deleteShortcut(ShortcutSource scope, Shortcut shortcut) async {
    if (!mounted || !_isCurrent(scope) || _savingScope == scope) return;
    final confirmed =
        await showDialog<bool>(
          context: context,
          builder: (context) => Consumer(
            builder: (context, ref, _) => AlertDialog(
              title: Text(context.t.strings.legacy.msg_delete_shortcut),
              content: Text(
                context.t.strings.legacy.msg_sure_want_delete_shortcut,
              ),
              actions: [
                TextButton(
                  onPressed: () => context.safePop(false),
                  child: Text(context.t.strings.legacy.msg_cancel_2),
                ),
                FilledButton(
                  onPressed: ref.watch(shortcutScopeProvider) == scope
                      ? () => context.safePop(true)
                      : null,
                  child: Text(context.t.strings.legacy.msg_delete),
                ),
              ],
            ),
          ),
        ) ??
        false;
    if (!mounted || !confirmed || !_isCurrent(scope) || _savingScope == scope) {
      return;
    }

    final source = ref.read(shortcutSourceProvider);
    setState(() => _savingScope = scope);
    try {
      await ref.read(shortcutActionsProvider).delete(shortcut, source: source);
    } catch (e) {
      if (!mounted || !_isCurrent(scope)) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            context.t.strings.legacy.msg_delete_failed(
              e: presentServerWriteError(context, e),
            ),
          ),
        ),
      );
    } finally {
      if (mounted && _isCurrent(scope) && _savingScope == scope) {
        setState(() => _savingScope = null);
      }
    }
  }

  String _formatLoadError(BuildContext context, Object error) {
    if (error is UnsupportedError) {
      return context.t.strings.legacy.msg_shortcuts_not_supported_server;
    }
    if (error is DioException) {
      final status = error.response?.statusCode ?? 0;
      if (status == 404 || status == 405) {
        return context.t.strings.legacy.msg_shortcuts_not_supported_server;
      }
    }
    return context.t.strings.legacy.msg_failed_load_try;
  }

  @override
  Widget build(BuildContext context) {
    final tr = context.t.strings.legacy;
    final hapticsEnabled = ref.watch(
      devicePreferencesProvider.select((p) => p.hapticsEnabled),
    );

    void maybeHaptic() {
      if (hapticsEnabled) {
        HapticFeedback.selectionClick();
      }
    }

    final source = ref.watch(shortcutSourceProvider);
    final scope = ref.watch(shortcutScopeProvider);
    final shortcutsAsync = ref.watch(shortcutsProvider(source));
    final visible = ref.watch(visibleShortcutsProvider);
    final deviceShortcuts =
        ref.watch(localViewShortcutsProvider(source)).valueOrNull ?? [];
    // The same answer the API gives: a server View may be changed only where
    // this client may write Views. A View kept on the device always may.
    final viewsReadOnly = !ref.watch(
      serverWriteAllowedProvider(MemosPilotWrite.views),
    );
    final rows = [
      for (final shortcut in visible)
        _ShortcutRow(
          shortcut: shortcut,
          showLocalLabel: shortcut.isLocal && deviceShortcuts.isNotEmpty,
          onEdit: viewsReadOnly && !shortcut.isLocal
              ? null
              : () {
                  maybeHaptic();
                  _openEditor(scope, shortcut: shortcut);
                },
          onDelete: viewsReadOnly && !shortcut.isLocal
              ? null
              : () {
                  maybeHaptic();
                  _deleteShortcut(scope, shortcut);
                },
        ),
    ];

    return SettingsPage(
      title: Text(tr.msg_shortcuts),
      actions: [
        IconButton(
          tooltip: tr.msg_add,
          icon: const Icon(Icons.add),
          onPressed: _savingScope == scope
              ? null
              : () {
                  maybeHaptic();
                  _openEditor(scope);
                },
        ),
      ],
      children: [
        shortcutsAsync.when(
          data: (shortcuts) {
            if (shortcuts.isEmpty) {
              return SettingsSection(
                children: [
                  SettingsInfoRow(description: tr.msg_no_shortcuts_configured),
                ],
              );
            }

            return SettingsSection(children: rows);
          },
          loading: () => rows.isNotEmpty
              ? SettingsSection(children: rows)
              : const Padding(
                  padding: EdgeInsets.symmetric(vertical: 28),
                  child: Center(child: CircularProgressIndicator()),
                ),
          error: (error, _) => SettingsSection(
            children: [
              SettingsWarningRow(message: tr.msg_failed_load_2),
              SettingsInfoRow(description: _formatLoadError(context, error)),
              ...rows,
            ],
          ),
        ),
        if (shortcutsAsync.hasError) ...[
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: SettingsAction(
              onPressed: () => ref.invalidate(shortcutsProvider(source)),
              icon: const Icon(Icons.refresh),
              label: Text(tr.msg_retry),
            ),
          ),
        ],
      ],
    );
  }
}

class _ShortcutRow extends StatelessWidget {
  const _ShortcutRow({
    required this.shortcut,
    required this.onEdit,
    required this.showLocalLabel,
    required this.onDelete,
  });

  final Shortcut shortcut;
  final VoidCallback? onEdit;
  final bool showLocalLabel;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final title = shortcut.title.trim().isEmpty ? '--' : shortcut.title.trim();
    final filter = shortcut.filter.trim();
    final tokens = settingsPageTokens(context);
    return PlatformListSectionRow(
      title: SettingsRowTitle(
        showLocalLabel
            ? "$title (${context.t.strings.legacy.msg_local})"
            : title,
      ),
      subtitle: filter.isEmpty ? null : SettingsRowDescription(filter),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: context.t.strings.legacy.msg_edit,
            icon: Icon(Icons.edit, size: 18, color: tokens.textMuted),
            onPressed: onEdit,
          ),
          IconButton(
            tooltip: context.t.strings.legacy.msg_delete,
            icon: Icon(Icons.delete_outline, size: 18, color: tokens.textMuted),
            onPressed: onDelete,
          ),
        ],
      ),
      denseOnDesktop: filter.isEmpty,
    );
  }
}
