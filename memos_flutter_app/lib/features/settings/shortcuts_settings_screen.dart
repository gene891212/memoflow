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

  Future<void> _reorderViews(
    ShortcutSource scope,
    List<Shortcut> serverViews,
  ) async {
    if (!mounted || !_isCurrent(scope) || _savingScope == scope) return;
    final ordered = await showShortcutReorderSheet(context, views: serverViews);
    if (!mounted || ordered == null || !_isCurrent(scope)) return;
    if (_savingScope == scope) return;
    final source = ref.read(shortcutSourceProvider);
    setState(() => _savingScope = scope);
    try {
      await ref
          .read(shortcutActionsProvider)
          .reorder(source: source, views: ordered);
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
    // Only the server keeps an order, and only from 26.11.2.
    final serverViews = [
      for (final shortcut in visible)
        if (shortcut.isMemoView && !shortcut.isLocal) shortcut,
    ];
    final canReorder =
        serverViews.length >= 2 && ref.watch(serverViewsReorderableProvider);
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
        if (canReorder)
          IconButton(
            tooltip: tr.msg_reorder_shortcuts,
            icon: const Icon(Icons.reorder_rounded),
            onPressed: _savingScope == scope
                ? null
                : () {
                    maybeHaptic();
                    _reorderViews(scope, serverViews);
                  },
          ),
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

/// Lets the user put the server Views among [views] in a new order. Returns
/// them in it on save, or null when the sheet is closed without saving.
/// Views kept on the device are not listed: the server keeps no order for
/// them.
Future<List<Shortcut>?> showShortcutReorderSheet(
  BuildContext context, {
  required List<Shortcut> views,
}) {
  return showModalBottomSheet<List<Shortcut>>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => _ShortcutReorderSheet(
      views: [
        for (final view in views)
          if (!view.isLocal) view,
      ],
    ),
  );
}

class _ShortcutReorderSheet extends StatefulWidget {
  const _ShortcutReorderSheet({required this.views});

  final List<Shortcut> views;

  @override
  State<_ShortcutReorderSheet> createState() => _ShortcutReorderSheetState();
}

class _ShortcutReorderSheetState extends State<_ShortcutReorderSheet> {
  late final List<Shortcut> _views = widget.views.toList();

  void _move(int oldIndex, int newIndex) {
    setState(() {
      if (newIndex > oldIndex) newIndex -= 1;
      _views.insert(newIndex, _views.removeAt(oldIndex));
    });
  }

  @override
  Widget build(BuildContext context) {
    final tr = context.t.strings;
    final theme = Theme.of(context);
    final height = MediaQuery.sizeOf(context).height * 0.7;
    return SafeArea(
      child: SizedBox(
        height: height.clamp(320.0, 600.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    tr.legacy.msg_reorder_shortcuts,
                    style: theme.textTheme.titleLarge,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    tr.legacy.msg_reorder_shortcuts_hint,
                    style: theme.textTheme.bodyMedium,
                  ),
                ],
              ),
            ),
            Expanded(
              child: ReorderableListView.builder(
                buildDefaultDragHandles: false,
                itemCount: _views.length,
                onReorder: _move,
                itemBuilder: (context, index) {
                  final view = _views[index];
                  final title = view.title.trim().isEmpty
                      ? '--'
                      : view.title.trim();
                  return ListTile(
                    key: ValueKey<String>(view.name),
                    title: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: ReorderableDragStartListener(
                      index: index,
                      child: const Icon(Icons.drag_handle_rounded),
                    ),
                  );
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => context.safePop(),
                    child: Text(tr.common.cancel),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: () =>
                        context.safePop(List<Shortcut>.unmodifiable(_views)),
                    child: Text(tr.common.save),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
