import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:fl_chart/fl_chart.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/app_localization.dart';
import '../../core/memoflow_palette.dart';
import '../../core/memoflow_surfaces.dart';
import '../../core/top_toast.dart';
import '../../data/models/app_preferences.dart';
import '../../data/models/local_memo.dart';
import '../../platform/platform_icons.dart';
import '../../platform/platform_route.dart';
import '../../platform/widgets/platform_adaptive_layout.dart';
import '../../platform/widgets/platform_dialog.dart';
import '../../platform/widgets/platform_page.dart';
import '../../features/collections/add_to_collection_sheet.dart';
import '../../features/reminders/memo_reminder_editor_screen.dart';
import '../../state/memos/memos_list_providers.dart';
import '../../state/settings/resolved_preferences_provider.dart';
import '../../state/system/database_provider.dart';
import '../../state/tags/tag_color_lookup.dart';
import '../home/home_entry_screen.dart';
import '../home/app_drawer_destination_builder.dart';
import '../home/home_navigation_host.dart';
import '../memos/memo_editor_screen.dart';
import '../memos/memo_card_preview.dart';
import '../memos/memo_markdown.dart';
import '../memos/memo_detail_screen.dart';
import '../memos/memo_delete_notice.dart';
import '../memos/memo_time_adjustment_sheet.dart';
import '../memos/memo_versions_screen.dart';
import '../memos/memos_list_memo_action_delegate.dart';
import '../memos/memos_list_mutation_coordinator.dart';
import '../memos/widgets/memos_list_memo_card.dart';
import '../memos/widgets/memos_list_memo_card_container.dart';
import '../review/random_walk_display.dart';
import '../sync/sync_queue_screen.dart';
import '../../state/memos/stats_providers.dart';
import '../../state/memos/memos_providers.dart';
import '../../i18n/strings.g.dart';

enum _StatsScreenView { data, calendar }

/// Title size of every stats card, so the cards read as one set.
const double _statsCardTitleSize = 18;

/// Size of the month label in the month bar, in both the data and the
/// calendar view.
const double _statsMonthLabelSize = 17;

@visibleForTesting
final statsCalendarDayMemosProvider =
    StreamProvider.family<List<LocalMemo>, DateTime>((ref, day) async* {
      final db = ref.watch(databaseProvider);
      final normalizedDay = DateTime(day.year, day.month, day.day);
      final nextDay = DateTime(day.year, day.month, day.day + 1);

      Future<List<LocalMemo>> load() async {
        final sqlite = await db.db;
        final startSec = normalizedDay.toUtc().millisecondsSinceEpoch ~/ 1000;
        final endSec = nextDay.toUtc().millisecondsSinceEpoch ~/ 1000;
        final rows = await sqlite.query(
          'memos',
          where: "state = 'NORMAL' AND create_time >= ? AND create_time < ?",
          whereArgs: [startSec, endSec],
          orderBy: 'pinned DESC, create_time DESC',
        );
        return rows.map(LocalMemo.fromDb).toList(growable: false);
      }

      yield await load();
      await for (final _ in db.changes) {
        yield await load();
      }
    });

class StatsScreen extends ConsumerStatefulWidget {
  const StatsScreen({
    super.key,
    this.showBackButton = true,
    this.presentation = HomeScreenPresentation.standalone,
    this.embeddedNavigationHost,
    this.onDesktopEmbeddedBack,
  });

  final bool showBackButton;
  final HomeScreenPresentation presentation;
  final HomeEmbeddedNavigationHost? embeddedNavigationHost;
  final VoidCallback? onDesktopEmbeddedBack;

  @override
  ConsumerState<StatsScreen> createState() => _StatsScreenState();
}

const statsDesktopDashboardKey = ValueKey<String>('stats-desktop-dashboard');
const statsDesktopCalendarSplitKey = ValueKey<String>(
  'stats-desktop-calendar-split',
);

class _StatsScreenState extends ConsumerState<StatsScreen> {
  late DateTime _selectedMonth;
  DateTime? _selectedDay;
  _StatsScreenView _selectedView = _StatsScreenView.data;
  // The last month that finished loading. Switching months keeps it on screen
  // until the new month arrives, so the page does not drop to a spinner.
  MonthlyStats? _shownMonthly;
  MonthlyStats? _shownPrevious;
  // The in-page title only renders while capturing the share poster; on
  // screen the app bar already shows the page name.
  bool _capturingPoster = false;
  final _posterBoundaryKey = GlobalKey();
  final ValueNotifier<Duration> _idleAudioPosition = ValueNotifier(
    Duration.zero,
  );
  final ValueNotifier<Duration?> _idleAudioDuration = ValueNotifier(null);
  final Map<String, GlobalKey<MemoListCardState>> _calendarMemoCardKeys =
      <String, GlobalKey<MemoListCardState>>{};
  late final MemosListMutationCoordinator _memoMutationCoordinator;
  late final MemosListMemoActionDelegate _memoActionDelegate;

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _selectedMonth = DateTime(now.year, now.month);
    _selectedDay = DateTime(now.year, now.month, now.day);
    _memoMutationCoordinator = MemosListMutationCoordinator(read: ref.read);
    _memoActionDelegate = MemosListMemoActionDelegate(
      contextResolver: () => context,
      mutationCoordinator: _memoMutationCoordinator,
      onRetryOpenSyncQueue: (_) => _openSyncQueue(),
      confirmDelete: _confirmDeleteMemo,
      removeMemoWithAnimation: (_) {},
      invalidateMemoRenderCache: invalidateMemoRenderCacheForUid,
      invalidateMemoMarkdownCache: invalidateMemoMarkdownCacheForUid,
      copyMemoContent: (memo) async {
        await Clipboard.setData(ClipboardData(text: memo.content));
        if (!mounted) return;
        showTopToast(context, context.t.strings.legacy.msg_memo_copied);
      },
      openEditor: _openMemoEditor,
      openHistory: _openMemoHistory,
      openReminder: _openMemoReminder,
      openAddToCollection: _openAddMemoToCollection,
      pickTimeAdjustment: (memo) {
        return showMemoTimeAdjustmentSheet(context: context, memo: memo);
      },
      handleRestoreSuccess: (toastMessage) async {
        if (!mounted) return;
        showTopToast(context, toastMessage);
      },
      showTopToast: (message) {
        if (!mounted) return;
        showTopToast(context, message);
      },
      showSnackBar: (message) {
        if (!mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(message)));
      },
    );
  }

  @override
  void dispose() {
    _idleAudioPosition.dispose();
    _idleAudioDuration.dispose();
    _memoMutationCoordinator.dispose();
    super.dispose();
  }

  void _backToAllMemos() {
    final embeddedNavigationHost = widget.embeddedNavigationHost;
    if (embeddedNavigationHost != null) {
      embeddedNavigationHost.handleBackToPrimaryDestination(context);
      return;
    }
    Navigator.of(context).pushAndRemoveUntil(
      buildPlatformPageRoute<void>(
        context: context,
        builder: (_) => const HomeEntryScreen(),
      ),
      (route) => false,
    );
  }

  void _handleBack() {
    final embeddedNavigationHost = widget.embeddedNavigationHost;
    if (embeddedNavigationHost != null) {
      embeddedNavigationHost.handleBackToPrimaryDestination(context);
      return;
    }
    if (Navigator.of(context).canPop()) {
      context.safePop();
      return;
    }
    _backToAllMemos();
  }

  Future<void> _openSyncQueue() async {
    if (!mounted) return;
    if (openDesktopHomeUtilityDestination(
      context: context,
      utility: DesktopHomeUtilityView.syncQueue,
      navigationHost: widget.embeddedNavigationHost,
    )) {
      return;
    }
    await Navigator.of(context).push(
      buildPlatformPageRoute<void>(
        context: context,
        builder: (_) => SyncQueueScreen(
          embeddedNavigationHost: widget.embeddedNavigationHost,
        ),
      ),
    );
  }

  Future<bool> _confirmDeleteMemo(LocalMemo memo) async {
    if (!mounted) return false;
    return await showPlatformAlertDialog<bool>(
          context: context,
          title: context.t.strings.legacy.msg_delete_memo,
          message: deleteMemoConfirmMessage(
            context,
            ref.read(memoDeleteCommentCascadeProvider),
          ),
          actions: [
            PlatformDialogAction<bool>(
              value: false,
              label: context.t.strings.legacy.msg_cancel_2,
            ),
            PlatformDialogAction<bool>(
              value: true,
              label: context.t.strings.legacy.msg_delete,
              isDestructive: true,
            ),
          ],
        ) ??
        false;
  }

  Future<void> _openMemoEditor(LocalMemo memo) async {
    await Navigator.of(context).push(
      buildPlatformPageRoute<void>(
        context: context,
        builder: (_) => MemoEditorScreen(existing: memo),
      ),
    );
  }

  Future<void> _openMemoHistory(LocalMemo memo) async {
    await Navigator.of(context).push(
      buildPlatformPageRoute<void>(
        context: context,
        builder: (_) => MemoVersionsScreen(memoUid: memo.uid),
      ),
    );
  }

  Future<void> _openMemoReminder(LocalMemo memo) async {
    await Navigator.of(context).push(
      buildPlatformPageRoute<void>(
        context: context,
        builder: (_) => MemoReminderEditorScreen(memo: memo),
      ),
    );
  }

  Future<void> _openAddMemoToCollection(LocalMemo memo) async {
    await showAddMemoToCollectionSheet(context: context, ref: ref, memo: memo);
  }

  Future<void> _handleCalendarMemoToggleTask(LocalMemo memo, int index) async {
    final prefs = ref
        .read(resolvedAppSettingsProvider)
        .toLegacyAppPreferences();
    await _memoActionDelegate.toggleMemoCheckbox(
      memo,
      index,
      skipQuotedLines: prefs.collapseReferences,
    );
  }

  Future<void> _handleCalendarMemoSyncStatusTap(
    LocalMemo memo,
    MemoSyncStatus status,
  ) async {
    await _memoActionDelegate.handleMemoSyncStatusTap(status, memo.uid);
  }

  Future<void> _handleCalendarMemoAction(
    LocalMemo memo,
    MemoCardAction action,
  ) async {
    await _memoActionDelegate.handleMemoAction(memo, action);
  }

  void _openMemoDetail(LocalMemo memo) {
    Navigator.of(context).push(
      buildPlatformPageRoute<void>(
        context: context,
        builder: (_) => MemoDetailScreen(initialMemo: memo),
      ),
    );
  }

  Future<void> _pickMonth(List<DateTime> months, DateTime current) async {
    if (months.isEmpty) return;
    final picked = await showDialog<DateTime>(
      context: context,
      builder: (context) => _MonthPickerDialog(
        initialMonth: current,
        firstMonth: months.last,
        lastMonth: months.first,
      ),
    );
    if (picked == null || !mounted) return;
    _setSelectedMonth(picked);
  }

  Future<XFile?> _capturePosterFile() async {
    setState(() => _capturingPoster = true);
    try {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return null;
      return await _renderPosterFile();
    } finally {
      if (mounted) setState(() => _capturingPoster = false);
    }
  }

  Future<XFile?> _renderPosterFile() async {
    final boundary = _posterBoundaryKey.currentContext?.findRenderObject();
    if (boundary is! RenderRepaintBoundary) {
      showTopToast(context, context.t.strings.legacy.msg_poster_not_ready_yet);
      return null;
    }

    try {
      await Future.delayed(const Duration(milliseconds: 30));
      if (!mounted) return null;
      final pixelRatio = MediaQuery.of(
        context,
      ).devicePixelRatio.clamp(2.0, 3.0);
      final image = await boundary.toImage(pixelRatio: pixelRatio);
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      if (byteData == null) {
        if (!mounted) return null;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.t.strings.legacy.msg_poster_generation_failed,
            ),
          ),
        );
        return null;
      }

      final dir = await getTemporaryDirectory();
      final file = File(
        '${dir.path}${Platform.pathSeparator}stats_${DateTime.now().millisecondsSinceEpoch}.png',
      );
      await file.writeAsBytes(byteData.buffer.asUint8List());
      return XFile(file.path);
    } catch (e) {
      if (!mounted) return null;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(context.t.strings.legacy.msg_share_failed(e: e)),
        ),
      );
      return null;
    }
  }

  Future<void> _sharePoster() async {
    final file = await _capturePosterFile();
    if (file == null || !mounted) return;
    await SharePlus.instance.share(ShareParams(files: [file]));
  }

  Future<void> _shareStatsPoster() async {
    final previousView = _selectedView;
    if (previousView == _StatsScreenView.data) {
      await _sharePoster();
      return;
    }

    if (previousView != _StatsScreenView.data) {
      setState(() => _selectedView = _StatsScreenView.data);
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
    }

    final file = await _capturePosterFile();
    if (!mounted) return;

    if (previousView != _StatsScreenView.data) {
      setState(() => _selectedView = previousView);
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
    }

    if (file == null) return;
    await SharePlus.instance.share(ShareParams(files: [file]));
  }

  GlobalKey<MemoListCardState> _calendarMemoCardKeyForUid(String memoUid) {
    return _calendarMemoCardKeys.putIfAbsent(
      memoUid,
      () => GlobalKey<MemoListCardState>(debugLabel: 'stats-calendar-$memoUid'),
    );
  }

  void _setSelectedMonth(DateTime month) {
    final normalized = DateTime(month.year, month.month);
    if (_sameMonth(_selectedMonth, normalized)) return;
    setState(() => _selectedMonth = normalized);
  }

  void _setSelectedDay(DateTime day) {
    final normalizedDay = DateTime(day.year, day.month, day.day);
    final normalizedMonth = DateTime(normalizedDay.year, normalizedDay.month);
    if (DateUtils.isSameDay(_selectedDay, normalizedDay) &&
        _sameMonth(_selectedMonth, normalizedMonth)) {
      return;
    }
    setState(() {
      _selectedDay = normalizedDay;
      _selectedMonth = normalizedMonth;
    });
  }

  void _setSelectedView(_StatsScreenView view) {
    if (_selectedView == view) return;
    setState(() => _selectedView = view);
  }

  void _selectAdjacentMonth(
    List<DateTime> months,
    DateTime currentMonth, {
    required bool previous,
  }) {
    final currentIndex = months.indexWhere(
      (month) => _sameMonth(month, currentMonth),
    );
    if (currentIndex < 0) return;
    final targetIndex = previous ? currentIndex + 1 : currentIndex - 1;
    if (targetIndex < 0 || targetIndex >= months.length) return;
    _setSelectedMonth(months[targetIndex]);
  }

  DateTime _resolveSelectedCalendarDay(
    DateTime month,
    Map<DateTime, int> dailyCounts,
  ) {
    final explicit = _selectedDay;
    if (explicit != null && _sameMonth(explicit, month)) {
      return DateTime(explicit.year, explicit.month, explicit.day);
    }

    final today = DateTime.now();
    final normalizedToday = DateTime(today.year, today.month, today.day);
    if (_sameMonth(normalizedToday, month)) {
      return normalizedToday;
    }

    final activeDays =
        dailyCounts.entries
            .where((entry) => entry.value > 0)
            .map((entry) => entry.key.toLocal())
            .map((day) => DateTime(day.year, day.month, day.day))
            .where((day) => _sameMonth(day, month))
            .toList(growable: false)
          ..sort();
    if (activeDays.isNotEmpty) {
      return activeDays.last;
    }

    return DateTime(month.year, month.month, 1);
  }

  Widget _buildDataStatsContent({
    required BoxConstraints constraints,
    required List<DateTime> months,
    required MonthlyStats monthly,
    required _MonthGrowthSummaryNew growth,
    required DateTime monthDate,
    required List<int> daySeries,
    required AnnualInsights recentYear,
    required List<_MetricItemNew> allTimeItems,
    required Color card,
    required Color textMain,
    required Color textMuted,
    required bool isDark,
    bool showContentTitle = true,
  }) {
    final isDesktop = constraints.maxWidth >= 980;
    final monthIndex = months.indexWhere(
      (month) => _sameMonth(month, monthDate),
    );
    final monthNav = _StatsMonthNav(
      card: card,
      textMain: textMain,
      textMuted: textMuted,
      label: _formatCalendarMonthTitle(context, monthDate),
      onPick: months.isEmpty ? null : () => _pickMonth(months, monthDate),
      onPrevious: monthIndex >= 0 && monthIndex < months.length - 1
          ? () => _selectAdjacentMonth(months, monthDate, previous: true)
          : null,
      onNext: monthIndex > 0
          ? () => _selectAdjacentMonth(months, monthDate, previous: false)
          : null,
    );
    final overview = _MonthlyOverviewCardNew(
      card: card,
      textMain: textMain,
      textMuted: textMuted,
      title: context.t.strings.legacy.msg_stats_overview,
      memos: monthly.totalMemos,
      chars: monthly.totalChars,
      maxMemosPerDay: monthly.maxMemosPerDay,
      maxCharsPerDay: monthly.maxCharsPerDay,
      growth: growth,
    );
    final dailyTrend = _DailyTrendCardNew(
      card: card,
      textMain: textMain,
      textMuted: textMuted,
      month: monthDate,
      counts: daySeries,
    );
    final monthTags = _MonthTagsCard(
      card: card,
      textMain: textMain,
      textMuted: textMuted,
      tags: monthly.tagDistribution,
    );
    final allTimeLabel = _StatsSectionLabel(
      text: context.t.strings.legacy.msg_stats_all_time,
      color: textMuted,
    );
    final yearTrend = _YearCharsTrendCardNew(
      card: card,
      textMain: textMain,
      textMuted: textMuted,
      points: recentYear.monthlyChars,
      isDark: isDark,
    );
    final headerChildren = <Widget>[
      if (showContentTitle) ...[
        Text(
          context.t.strings.legacy.msg_monthly_stats,
          style: TextStyle(
            fontSize: 22,
            fontWeight: FontWeight.w700,
            color: textMain,
          ),
        ),
        const SizedBox(height: 12),
      ],
      _StatsViewModeToggle(
        selectedView: _selectedView,
        onChanged: _setSelectedView,
        textMain: textMain,
        textMuted: textMuted,
      ),
      const SizedBox(height: 12),
      monthNav,
    ];

    if (isDesktop) {
      final half = (allTimeItems.length / 2).ceil();
      return PlatformBoundedContent(
        desktopMaxWidth: 1180,
        tabletMaxWidth: 920,
        child: KeyedSubtree(
          key: statsDesktopDashboardKey,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
            children: [
              ...headerChildren,
              const SizedBox(height: 14),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(flex: 35, child: overview),
                  const SizedBox(width: 14),
                  Expanded(flex: 65, child: dailyTrend),
                ],
              ),
              const SizedBox(height: 14),
              monthTags,
              const SizedBox(height: 22),
              allTimeLabel,
              const SizedBox(height: 10),
              _BottomMetricRowNew(
                items: allTimeItems.sublist(0, half),
                card: card,
                textMain: textMain,
                textMuted: textMuted,
              ),
              const SizedBox(height: 12),
              _BottomMetricRowNew(
                items: allTimeItems.sublist(half),
                card: card,
                textMain: textMain,
                textMuted: textMuted,
              ),
              const SizedBox(height: 12),
              yearTrend,
            ],
          ),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
      children: [
        ...headerChildren,
        const SizedBox(height: 12),
        overview,
        const SizedBox(height: 12),
        dailyTrend,
        const SizedBox(height: 12),
        monthTags,
        const SizedBox(height: 22),
        allTimeLabel,
        const SizedBox(height: 10),
        _BottomMetricWrapNew(
          items: allTimeItems,
          card: card,
          textMain: textMain,
          textMuted: textMuted,
        ),
        const SizedBox(height: 12),
        yearTrend,
      ],
    );
  }

  Widget _buildCalendarStatsContent({
    required BoxConstraints constraints,
    required List<DateTime> months,
    required DateTime monthDate,
    required MonthlyStats monthly,
    required Color card,
    required Color textMain,
    required Color textMuted,
    bool showContentTitle = true,
  }) {
    final isDesktop = constraints.maxWidth >= 980;
    final monthIndex = months.indexWhere(
      (month) => _sameMonth(month, monthDate),
    );
    final canGoPrevious = monthIndex >= 0 && monthIndex < months.length - 1;
    final canGoNext = monthIndex > 0;
    final onPickMonth = months.isEmpty
        ? null
        : () => _pickMonth(months, monthDate);
    final selectedDay = _resolveSelectedCalendarDay(
      monthDate,
      monthly.dailyCounts,
    );
    final selectedDayMemosAsync = ref.watch(
      statsCalendarDayMemosProvider(selectedDay),
    );
    final outboxStatus =
        ref.watch(memosListOutboxStatusProvider).valueOrNull ??
        const OutboxMemoStatus.empty();
    final prefs = ref
        .watch(resolvedAppSettingsProvider)
        .toLegacyAppPreferences();
    final tagColors = ref.watch(tagColorLookupProvider);
    final headerChildren = <Widget>[
      if (showContentTitle) ...[
        Text(
          context.t.strings.legacy.msg_monthly_stats,
          style: TextStyle(
            fontSize: 22,
            fontWeight: FontWeight.w700,
            color: textMain,
          ),
        ),
        const SizedBox(height: 12),
      ],
      _StatsViewModeToggle(
        selectedView: _selectedView,
        onChanged: _setSelectedView,
        textMain: textMain,
        textMuted: textMuted,
      ),
      const SizedBox(height: 12),
    ];
    final calendarCard = _CalendarMonthCard(
      card: card,
      textMain: textMain,
      textMuted: textMuted,
      month: monthDate,
      dailyCounts: monthly.dailyCounts,
      selectedDay: selectedDay,
      onPickMonth: onPickMonth,
      onSelectDay: _setSelectedDay,
      onPreviousMonth: canGoPrevious
          ? () => _selectAdjacentMonth(months, monthDate, previous: true)
          : null,
      onNextMonth: canGoNext
          ? () => _selectAdjacentMonth(months, monthDate, previous: false)
          : null,
    );
    final selectedDaySection = _CalendarSelectedDaySection(
      selectedDay: selectedDay,
      dayMemosAsync: selectedDayMemosAsync,
      compactRows: isDesktop,
      memoCardKeyForUid: _calendarMemoCardKeyForUid,
      prefs: prefs,
      outboxStatus: outboxStatus,
      tagColors: tagColors,
      audioPositionListenable: _idleAudioPosition,
      audioDurationListenable: _idleAudioDuration,
      onOpenMemo: _openMemoDetail,
      onToggleTask: _handleCalendarMemoToggleTask,
      onSyncStatusTap: _handleCalendarMemoSyncStatusTap,
      onAction: _handleCalendarMemoAction,
      textMain: textMain,
      textMuted: textMuted,
    );

    if (isDesktop) {
      return PlatformBoundedContent(
        desktopMaxWidth: 1180,
        tabletMaxWidth: 920,
        child: KeyedSubtree(
          key: statsDesktopCalendarSplitKey,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
            children: [
              ...headerChildren,
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(flex: 58, child: calendarCard),
                  const SizedBox(width: 16),
                  Expanded(flex: 42, child: selectedDaySection),
                ],
              ),
            ],
          ),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
      children: [
        ...headerChildren,
        calendarCard,
        const SizedBox(height: 16),
        selectedDaySection,
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark
        ? MemoFlowPalette.backgroundDark
        : MemoFlowPalette.backgroundLight;
    final card = isDark ? MemoFlowPalette.cardDark : MemoFlowPalette.cardLight;
    final textMain = isDark
        ? MemoFlowPalette.textDark
        : MemoFlowPalette.textLight;
    final textMuted = textMain.withValues(alpha: isDark ? 0.55 : 0.6);
    final statsAsync = ref.watch(localStatsProvider);
    final embedded =
        widget.presentation == HomeScreenPresentation.desktopEmbedded;

    Future<void> shareStats() async {
      final stats = statsAsync.valueOrNull;
      if (stats == null) {
        showTopToast(context, context.t.strings.legacy.msg_stats_loading);
        return;
      }
      await _shareStatsPoster();
    }

    final statsBody = statsAsync.when(
      data: (stats) {
        final months = _deriveMonths(stats.dailyCounts);
        final selected = _selectedMonth;
        final effectiveMonth =
            months.isNotEmpty &&
                !months.any(
                  (m) => m.year == selected.year && m.month == selected.month,
                )
            ? months.first
            : selected;

        final monthlyKey = (
          year: effectiveMonth.year,
          month: effectiveMonth.month,
        );
        final previousMonth = DateTime(
          effectiveMonth.year,
          effectiveMonth.month - 1,
          1,
        );
        final previousKey = (
          year: previousMonth.year,
          month: previousMonth.month,
        );

        final monthlyAsync = ref.watch(monthlyStatsProvider(monthlyKey));
        final previousAsync = ref.watch(monthlyStatsProvider(previousKey));
        // The 12-month character trend sits in the all-time part, so it ends
        // at the current month regardless of the month being browsed.
        final now = DateTime.now();
        final annualAsync = ref.watch(
          annualInsightsProvider((year: now.year, month: now.month)),
        );
        final writingHourAsync = ref.watch(writingHourSummaryProvider);

        final loadedMonthly = monthlyAsync.valueOrNull;
        final loadedPrevious = previousAsync.valueOrNull;
        if (loadedMonthly != null && loadedPrevious != null) {
          _shownMonthly = loadedMonthly;
          _shownPrevious = loadedPrevious;
        }
        final monthly = loadedMonthly != null && loadedPrevious != null
            ? loadedMonthly
            : _shownMonthly;
        final previous = loadedMonthly != null && loadedPrevious != null
            ? loadedPrevious
            : _shownPrevious;
        final annual = annualAsync.valueOrNull;
        final hasError =
            monthlyAsync.hasError ||
            previousAsync.hasError ||
            annualAsync.hasError;
        if (monthly == null || previous == null || annual == null) {
          if (hasError) {
            final error =
                monthlyAsync.asError?.error ??
                previousAsync.asError?.error ??
                annualAsync.asError?.error;
            return Center(
              child: Text(
                context.t.strings.legacy.msg_failed_load_4(
                  e: error?.toString() ?? '',
                ),
              ),
            );
          }
          return const Center(child: CircularProgressIndicator());
        }

        final monthDate = DateTime(monthly.year, monthly.month, 1);
        final growth = _buildMonthlyGrowthSummary(
          context: context,
          current: monthly.totalMemos,
          previous: previous.totalMemos,
        );

        final daySeries = _toMonthSeries(monthDate, monthly.dailyCounts);
        final currentStreak = _currentStreakDays(stats.dailyCounts);
        final longestStreak = _longestStreakDays(stats.dailyCounts);
        final averageDailyChars = _averageCharsPerNaturalDay(
          totalChars: stats.totalChars,
          naturalDays: stats.daysSinceFirstMemo,
        );
        final peakHour = writingHourAsync.valueOrNull?.peakHour;
        final commonWritingTime = peakHour == null
            ? '--'
            : resolveDayPeriod(DateTime(2000, 1, 1, peakHour), context);
        final activeWeekday = _mostActiveWeekday(stats.dailyCounts);
        final mostActiveWeekdayLabel = _weekdayLabel(
          context,
          activeWeekday?.weekday,
        );
        final mostActiveWeekdayTooltip = activeWeekday == null
            ? null
            : context.t.strings.legacy.msg_total_count_times(
                count: _formatNumber(activeWeekday.count),
              );
        // Total memos and total days are left to the drawer header, which
        // already shows them next to the same heatmap.
        final allTimeItems = <_MetricItemNew>[
          _MetricItemNew(
            icon: Icons.local_fire_department_outlined,
            label: context.t.strings.legacy.msg_current_streak_days,
            value: _formatNumber(currentStreak),
            centerValue: true,
          ),
          _MetricItemNew(
            icon: Icons.emoji_events_outlined,
            label: context.t.strings.legacy.msg_longest_streak_days,
            value: _formatNumber(longestStreak),
            centerValue: true,
          ),
          _MetricItemNew(
            icon: Icons.text_fields_rounded,
            label: context.t.strings.legacy.msg_average_daily_characters,
            value: _formatNumber(averageDailyChars),
            centerValue: true,
          ),
          _MetricItemNew(
            icon: Icons.description_outlined,
            label: context.t.strings.legacy.msg_total_characters_metric,
            value: _formatNumber(stats.totalChars),
            centerValue: true,
          ),
          _MetricItemNew(
            icon: Icons.schedule_outlined,
            label: context.t.strings.legacy.msg_common_writing_time,
            value: commonWritingTime,
            centerValue: true,
            tooltip: peakHour == null ? null : _formatHourRange(peakHour),
          ),
          _MetricItemNew(
            icon: Icons.today_outlined,
            label: context.t.strings.legacy.msg_most_active_day,
            value: mostActiveWeekdayLabel,
            centerValue: true,
            tooltip: mostActiveWeekdayTooltip,
          ),
        ];

        return RepaintBoundary(
          key: _posterBoundaryKey,
          child: LayoutBuilder(
            builder: (context, constraints) {
              if (_selectedView == _StatsScreenView.calendar) {
                return _buildCalendarStatsContent(
                  constraints: constraints,
                  months: months,
                  monthDate: monthDate,
                  monthly: monthly,
                  card: card,
                  textMain: textMain,
                  textMuted: textMuted,
                  showContentTitle: !embedded && _capturingPoster,
                );
              }
              return _buildDataStatsContent(
                constraints: constraints,
                months: months,
                monthly: monthly,
                growth: growth,
                monthDate: monthDate,
                daySeries: daySeries,
                recentYear: annual,
                allTimeItems: allTimeItems,
                card: card,
                textMain: textMain,
                textMuted: textMuted,
                isDark: isDark,
                showContentTitle: !embedded && _capturingPoster,
              );
            },
          ),
        );
      },
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) =>
          Center(child: Text(context.t.strings.legacy.msg_failed_load_4(e: e))),
    );

    if (embedded) {
      final divider = isDark
          ? Colors.white.withValues(alpha: 0.08)
          : Colors.black.withValues(alpha: 0.08);
      return ColoredBox(
        color: bg,
        child: Column(
          children: [
            Container(
              height: 48,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              decoration: BoxDecoration(
                color: bg,
                border: Border(bottom: BorderSide(color: divider)),
              ),
              child: Row(
                children: [
                  IconButton(
                    tooltip: context.t.strings.legacy.msg_back,
                    icon: Icon(PlatformIcons.back),
                    onPressed: widget.onDesktopEmbeddedBack ?? _handleBack,
                  ),
                  Expanded(
                    child: Text(
                      context.t.strings.legacy.msg_monthly_stats,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: textMain,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: context.t.strings.legacy.msg_share,
                    icon: Icon(PlatformIcons.share),
                    onPressed: shareStats,
                  ),
                ],
              ),
            ),
            Expanded(child: statsBody),
          ],
        ),
      );
    }

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        _handleBack();
      },
      child: PlatformPage(
        backgroundColor: bg,
        desktopWindowChromeSafeArea: true,
        title: Text(context.t.strings.legacy.msg_monthly_stats),
        leading: widget.showBackButton
            ? IconButton(
                tooltip: context.t.strings.legacy.msg_back,
                icon: Icon(PlatformIcons.back),
                onPressed: _handleBack,
              )
            : null,
        actions: [
          IconButton(
            tooltip: context.t.strings.legacy.msg_share,
            icon: Icon(PlatformIcons.share),
            onPressed: shareStats,
          ),
        ],
        body: statsBody,
      ),
    );
  }
}

class _StatsViewModeToggle extends StatelessWidget {
  const _StatsViewModeToggle({
    required this.selectedView,
    required this.onChanged,
    required this.textMain,
    required this.textMuted,
  });

  final _StatsScreenView selectedView;
  final ValueChanged<_StatsScreenView> onChanged;
  final Color textMain;
  final Color textMuted;

  @override
  Widget build(BuildContext context) {
    final isNarrow = MediaQuery.sizeOf(context).width < 420;
    final itemPadding = EdgeInsets.symmetric(
      horizontal: isNarrow ? 14 : 22,
      vertical: 10,
    );
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final trackColor = isDark
        ? Colors.white.withValues(alpha: 0.05)
        : Colors.black.withValues(alpha: 0.03);
    final thumbColor = isDark
        ? Colors.white.withValues(alpha: 0.12)
        : Colors.white.withValues(alpha: 0.95);
    final selectedColor = textMain;
    final unselectedColor = textMuted.withValues(alpha: 0.82);

    return CupertinoSlidingSegmentedControl<_StatsScreenView>(
      groupValue: selectedView,
      padding: const EdgeInsets.all(3),
      backgroundColor: trackColor,
      thumbColor: thumbColor,
      onValueChanged: (value) {
        if (value != null) onChanged(value);
      },
      children: {
        _StatsScreenView.data: Padding(
          padding: itemPadding,
          child: Text(
            context.t.strings.stats.data,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: selectedView == _StatsScreenView.data
                  ? selectedColor
                  : unselectedColor,
            ),
          ),
        ),
        _StatsScreenView.calendar: Padding(
          padding: itemPadding,
          child: Text(
            context.t.strings.stats.calendar,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: selectedView == _StatsScreenView.calendar
                  ? selectedColor
                  : unselectedColor,
            ),
          ),
        ),
      },
    );
  }
}

class _CalendarDayData {
  const _CalendarDayData({
    required this.day,
    required this.count,
    required this.intensity,
    required this.isCurrentMonth,
    required this.isToday,
  });

  final DateTime day;
  final int count;
  final int intensity;
  final bool isCurrentMonth;
  final bool isToday;
}

class _CalendarMonthCard extends StatelessWidget {
  const _CalendarMonthCard({
    required this.card,
    required this.textMain,
    required this.textMuted,
    required this.month,
    required this.dailyCounts,
    required this.selectedDay,
    required this.onPickMonth,
    required this.onSelectDay,
    required this.onPreviousMonth,
    required this.onNextMonth,
  });

  final Color card;
  final Color textMain;
  final Color textMuted;
  final DateTime month;
  final Map<DateTime, int> dailyCounts;
  final DateTime selectedDay;
  final VoidCallback? onPickMonth;
  final ValueChanged<DateTime> onSelectDay;
  final VoidCallback? onPreviousMonth;
  final VoidCallback? onNextMonth;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final monthLabel = _formatCalendarMonthTitle(context, month);
    final weekdayLabels = _calendarWeekdayLabels(context);
    final days = _buildCalendarMonthDays(context, month, dailyCounts);

    final titleChild = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: Text(
            monthLabel,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: _statsMonthLabelSize,
              fontWeight: FontWeight.w700,
              color: textMain,
            ),
          ),
        ),
        if (onPickMonth != null) ...[
          const SizedBox(width: 4),
          Icon(Icons.expand_more, size: 20, color: textMuted),
        ],
      ],
    );

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: _buildCalendarSectionDecoration(card, isDark: isDark),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: onPickMonth == null
                    ? titleChild
                    : Material(
                        color: Colors.transparent,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(16),
                          onTap: onPickMonth,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 4),
                            child: titleChild,
                          ),
                        ),
                      ),
              ),
              const SizedBox(width: 8),
              _CalendarMonthNavButton(
                icon: Icons.chevron_left,
                onTap: onPreviousMonth,
                color: textMuted,
              ),
              const SizedBox(width: 6),
              _CalendarMonthNavButton(
                icon: Icons.chevron_right,
                onTap: onNextMonth,
                color: textMuted,
              ),
            ],
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              for (final label in weekdayLabels)
                Expanded(
                  child: Center(
                    child: Text(
                      label,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: textMuted.withValues(alpha: 0.68),
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 12),
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: days.length,
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 7,
              crossAxisSpacing: 8,
              mainAxisSpacing: 8,
              childAspectRatio: 1,
            ),
            itemBuilder: (context, index) {
              final item = days[index];
              final isSelected = DateUtils.isSameDay(item.day, selectedDay);
              final fill = isSelected
                  ? MemoFlowPalette.primary.withValues(
                      alpha: isDark ? 0.88 : 0.96,
                    )
                  : _calendarCellFill(
                      intensity: item.intensity,
                      isCurrentMonth: item.isCurrentMonth,
                      isDark: isDark,
                    );
              final border = isSelected
                  ? Border.all(
                      color: MemoFlowPalette.primary.withValues(
                        alpha: isDark ? 0.96 : 0.72,
                      ),
                      width: 1.5,
                    )
                  : item.isToday
                  ? Border.all(
                      color: MemoFlowPalette.primary.withValues(
                        alpha: isDark ? 0.88 : 0.64,
                      ),
                      width: 1.6,
                    )
                  : null;
              final textColor = isSelected
                  ? Colors.white
                  : _calendarCellTextColor(
                      textMain: textMain,
                      textMuted: textMuted,
                      intensity: item.intensity,
                      isCurrentMonth: item.isCurrentMonth,
                    );
              final cell = AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                curve: Curves.easeOutCubic,
                decoration: BoxDecoration(
                  color: fill,
                  borderRadius: BorderRadius.circular(16),
                  border: border,
                ),
                alignment: Alignment.center,
                child: Text(
                  '${item.day.day}',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: textColor,
                  ),
                ),
              );

              if (!item.isCurrentMonth) return cell;

              return Tooltip(
                message: _buildCalendarDayTooltip(
                  context,
                  day: item.day,
                  count: item.count,
                ),
                waitDuration: const Duration(milliseconds: 200),
                child: Material(
                  color: Colors.transparent,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(16),
                    onTap: () => onSelectDay(item.day),
                    child: cell,
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

class _CalendarMonthNavButton extends StatelessWidget {
  const _CalendarMonthNavButton({
    required this.icon,
    required this.onTap,
    required this.color,
  });

  final IconData icon;
  final VoidCallback? onTap;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final disabled = onTap == null;
    return IconButton(
      onPressed: onTap,
      visualDensity: VisualDensity.compact,
      splashRadius: 18,
      constraints: const BoxConstraints.tightFor(width: 32, height: 32),
      padding: EdgeInsets.zero,
      icon: Icon(
        icon,
        size: 22,
        color: disabled ? color.withValues(alpha: 0.35) : color,
      ),
    );
  }
}

class _CalendarSelectedDaySection extends StatelessWidget {
  const _CalendarSelectedDaySection({
    required this.selectedDay,
    required this.dayMemosAsync,
    required this.compactRows,
    required this.memoCardKeyForUid,
    required this.prefs,
    required this.outboxStatus,
    required this.tagColors,
    required this.audioPositionListenable,
    required this.audioDurationListenable,
    required this.onOpenMemo,
    required this.onToggleTask,
    required this.onSyncStatusTap,
    required this.onAction,
    required this.textMain,
    required this.textMuted,
  });

  final DateTime selectedDay;
  final AsyncValue<List<LocalMemo>> dayMemosAsync;
  final bool compactRows;
  final GlobalKey<MemoListCardState> Function(String memoUid) memoCardKeyForUid;
  final AppPreferences prefs;
  final OutboxMemoStatus outboxStatus;
  final TagColorLookup tagColors;
  final ValueListenable<Duration> audioPositionListenable;
  final ValueListenable<Duration?> audioDurationListenable;
  final ValueChanged<LocalMemo> onOpenMemo;
  final Future<void> Function(LocalMemo memo, int index) onToggleTask;
  final Future<void> Function(LocalMemo memo, MemoSyncStatus status)
  onSyncStatusTap;
  final Future<void> Function(LocalMemo memo, MemoCardAction action) onAction;
  final Color textMain;
  final Color textMuted;

  @override
  Widget build(BuildContext context) {
    return dayMemosAsync.when(
      data: (memos) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _CalendarSelectedDayHeader(
              selectedDay: selectedDay,
              memoCount: memos.length,
              textMain: textMain,
              textMuted: textMuted,
            ),
            const SizedBox(height: 8),
            if (memos.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(2, 10, 2, 0),
                child: Text(
                  context.t.strings.stats.noMemosOnThisDay,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.6,
                    fontWeight: FontWeight.w500,
                    color: textMuted,
                  ),
                ),
              )
            else
              Column(
                children: [
                  for (var index = 0; index < memos.length; index++) ...[
                    _CalendarSelectedMemoRow(
                      memoCardKey: memoCardKeyForUid(memos[index].uid),
                      memo: memos[index],
                      compact: compactRows,
                      prefs: prefs,
                      outboxStatus: outboxStatus,
                      tagColors: tagColors,
                      audioPositionListenable: audioPositionListenable,
                      audioDurationListenable: audioDurationListenable,
                      onOpenMemo: onOpenMemo,
                      onToggleTask: onToggleTask,
                      onSyncStatusTap: onSyncStatusTap,
                      onAction: onAction,
                    ),
                    if (index != memos.length - 1) const SizedBox(height: 10),
                  ],
                ],
              ),
          ],
        );
      },
      loading: () => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _CalendarSelectedDayHeader(
            selectedDay: selectedDay,
            memoCount: null,
            textMain: textMain,
            textMuted: textMuted,
          ),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 20),
            child: Center(child: CircularProgressIndicator(strokeWidth: 2.2)),
          ),
        ],
      ),
      error: (error, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _CalendarSelectedDayHeader(
            selectedDay: selectedDay,
            memoCount: null,
            textMain: textMain,
            textMuted: textMuted,
          ),
          const SizedBox(height: 10),
          Text(
            context.t.strings.legacy.msg_failed_load_4(e: error),
            style: TextStyle(
              fontSize: 13,
              height: 1.6,
              fontWeight: FontWeight.w500,
              color: textMuted,
            ),
          ),
        ],
      ),
    );
  }
}

class _CalendarSelectedDayHeader extends StatelessWidget {
  const _CalendarSelectedDayHeader({
    required this.selectedDay,
    required this.memoCount,
    required this.textMain,
    required this.textMuted,
  });

  final DateTime selectedDay;
  final int? memoCount;
  final Color textMain;
  final Color textMuted;

  @override
  Widget build(BuildContext context) {
    final countLabel = memoCount == null
        ? context.t.strings.stats.loading
        : context.t.strings.stats.memoCountLabel(
            count: _formatNumber(memoCount!),
          );

    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 0, 2, 2),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 4,
        children: [
          Text(
            _formatSelectedDayTitle(context, selectedDay),
            style: TextStyle(
              fontSize: _statsCardTitleSize,
              fontWeight: FontWeight.w700,
              color: textMain,
            ),
          ),
          Text(
            countLabel,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: MemoFlowPalette.primary.withValues(alpha: 0.88),
            ),
          ),
        ],
      ),
    );
  }
}

class _CalendarSelectedMemoRow extends StatelessWidget {
  const _CalendarSelectedMemoRow({
    required this.memoCardKey,
    required this.memo,
    required this.compact,
    required this.prefs,
    required this.outboxStatus,
    required this.tagColors,
    required this.audioPositionListenable,
    required this.audioDurationListenable,
    required this.onOpenMemo,
    required this.onToggleTask,
    required this.onSyncStatusTap,
    required this.onAction,
  });

  final GlobalKey<MemoListCardState> memoCardKey;
  final LocalMemo memo;
  final bool compact;
  final AppPreferences prefs;
  final OutboxMemoStatus outboxStatus;
  final TagColorLookup tagColors;
  final ValueListenable<Duration> audioPositionListenable;
  final ValueListenable<Duration?> audioDurationListenable;
  final ValueChanged<LocalMemo> onOpenMemo;
  final Future<void> Function(LocalMemo memo, int index) onToggleTask;
  final Future<void> Function(LocalMemo memo, MemoSyncStatus status)
  onSyncStatusTap;
  final Future<void> Function(LocalMemo memo, MemoCardAction action) onAction;

  @override
  Widget build(BuildContext context) {
    if (compact) {
      final textMain = Theme.of(context).colorScheme.onSurface;
      final textMuted = textMain.withValues(alpha: 0.58);
      final previewText = buildMemoCardPreviewText(
        memo.content,
        collapseReferences: prefs.collapseReferences,
        language: context.appLanguage,
      );
      final displayText = previewText.trim().isEmpty
          ? context.t.strings.legacy.msg_empty_content
          : previewText;
      return Material(
        color: Theme.of(context).colorScheme.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          key: ValueKey<String>('stats-calendar-compact-memo-${memo.uid}'),
          borderRadius: BorderRadius.circular(14),
          onTap: () => onOpenMemo(memo),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.notes_rounded, size: 18, color: textMuted),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    displayText,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      height: 1.45,
                      fontWeight: FontWeight.w600,
                      color: textMain.withValues(alpha: 0.9),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return MemosListMemoCardContainer(
      memoCardKey: memoCardKey,
      memo: memo,
      heroTag: null,
      prefs: prefs,
      outboxStatus: outboxStatus,
      tagColors: tagColors,
      removing: false,
      searching: false,
      windowsHeaderSearchExpanded: false,
      selectedQuickSearchKind: null,
      searchQuery: '',
      playingMemoUid: null,
      audioPlaying: false,
      audioLoading: false,
      audioPositionListenable: audioPositionListenable,
      audioDurationListenable: audioDurationListenable,
      onAudioSeek: null,
      onAudioTap: null,
      onSyncStatusTap: (status) => unawaited(onSyncStatusTap(memo, status)),
      onToggleTask: (index) => unawaited(onToggleTask(memo, index)),
      onTap: () => onOpenMemo(memo),
      onAction: (action) => unawaited(onAction(memo, action)),
    );
  }
}

class _MonthlyOverviewCardNew extends StatelessWidget {
  const _MonthlyOverviewCardNew({
    required this.card,
    required this.textMain,
    required this.textMuted,
    required this.title,
    required this.memos,
    required this.chars,
    required this.maxMemosPerDay,
    required this.maxCharsPerDay,
    required this.growth,
  });

  final Color card;
  final Color textMain;
  final Color textMuted;
  final String title;
  final int memos;
  final int? chars;
  final int maxMemosPerDay;
  final int? maxCharsPerDay;
  final _MonthGrowthSummaryNew growth;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: memoFlowCardDecoration(context, color: card),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: _statsCardTitleSize,
              fontWeight: FontWeight.w700,
              color: textMain,
            ),
          ),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _MetricKVNew(
                      value: _formatNumber(memos),
                      label: context.t.strings.legacy.msg_memo_count,
                      textMain: textMain,
                      textMuted: textMuted,
                      big: true,
                    ),
                    const SizedBox(height: 12),
                    _MetricKVNew(
                      value: _formatNumber(maxMemosPerDay),
                      label: context.t.strings.legacy.msg_max_per_day,
                      textMain: textMain,
                      textMuted: textMuted,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _MetricKVNew(
                      value: chars == null ? '--' : _formatNumber(chars!),
                      label:
                          context.t.strings.legacy.msg_total_characters_short,
                      textMain: textMain,
                      textMuted: textMuted,
                      big: true,
                    ),
                    const SizedBox(height: 12),
                    _MetricKVNew(
                      value: maxCharsPerDay == null
                          ? '--'
                          : _formatNumber(maxCharsPerDay!),
                      label: context
                          .t
                          .strings
                          .legacy
                          .msg_max_characters_single_day,
                      textMain: textMain,
                      textMuted: textMuted,
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
        ],
      ),
    );
  }
}

class _MetricKVNew extends StatelessWidget {
  const _MetricKVNew({
    required this.value,
    required this.label,
    required this.textMain,
    required this.textMuted,
    this.big = false,
  });

  final String value;
  final String label;
  final Color textMain;
  final Color textMuted;
  final bool big;

  @override
  Widget build(BuildContext context) {
    final unitSplit = value.lastIndexOf(' ');
    final hasUnit = unitSplit > 0 && unitSplit < value.length - 1;
    final numberText = hasUnit ? value.substring(0, unitSplit) : value;
    final unitText = hasUnit ? value.substring(unitSplit + 1) : '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        hasUnit
            ? Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: numberText,
                      style: TextStyle(
                        fontSize: 42,
                        fontWeight: FontWeight.w700,
                        color: textMain,
                        height: 1,
                      ),
                    ),
                    TextSpan(
                      text: ' $unitText',
                      style: TextStyle(
                        fontSize: big ? 18 : 14,
                        fontWeight: FontWeight.w700,
                        color: textMuted.withValues(alpha: 0.55),
                      ),
                    ),
                  ],
                ),
              )
            : Text(
                value,
                style: TextStyle(
                  fontSize: 42,
                  fontWeight: FontWeight.w700,
                  color: textMain,
                  height: 1,
                ),
              ),
        const SizedBox(height: 4),
        Text(
          label,
          style: TextStyle(
            fontSize: 10,
            fontWeight: FontWeight.w700,
            color: textMuted.withValues(alpha: 0.6),
          ),
        ),
      ],
    );
  }
}

class _DailyTrendCardNew extends StatelessWidget {
  const _DailyTrendCardNew({
    required this.card,
    required this.textMain,
    required this.textMuted,
    required this.month,
    required this.counts,
  });

  final Color card;
  final Color textMain;
  final Color textMuted;
  final DateTime month;
  final List<int> counts;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final maxCount = counts.fold<int>(0, (max, v) => v > max ? v : max);
    final averageCount = counts.isEmpty
        ? 0.0
        : counts.fold<int>(0, (sum, v) => sum + v) / counts.length;
    final chartTop = math
        .max(
          maxCount <= 0 ? 1.0 : (maxCount * 1.15).ceilToDouble(),
          averageCount + 1,
        )
        .toDouble();
    final averageLabel = averageCount == averageCount.roundToDouble()
        ? averageCount.round().toString()
        : averageCount.toStringAsFixed(1);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: memoFlowCardDecoration(context, color: card),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            context.t.strings.legacy.msg_daily_memo_trend,
            style: TextStyle(
              fontSize: _statsCardTitleSize,
              fontWeight: FontWeight.w700,
              color: textMain,
            ),
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 130,
            child: BarChart(
              BarChartData(
                minY: 0,
                maxY: chartTop,
                alignment: BarChartAlignment.spaceBetween,
                borderData: FlBorderData(
                  show: true,
                  border: Border(
                    bottom: BorderSide(
                      color: textMuted.withValues(alpha: isDark ? 0.34 : 0.28),
                      width: 1,
                    ),
                  ),
                ),
                gridData: FlGridData(show: false),
                titlesData: FlTitlesData(
                  topTitles: const AxisTitles(
                    sideTitles: SideTitles(showTitles: false),
                  ),
                  rightTitles: const AxisTitles(
                    sideTitles: SideTitles(showTitles: false),
                  ),
                  leftTitles: const AxisTitles(
                    sideTitles: SideTitles(showTitles: false),
                  ),
                  bottomTitles: AxisTitles(
                    sideTitles: SideTitles(
                      showTitles: true,
                      reservedSize: 22,
                      interval: 1,
                      getTitlesWidget: (value, meta) {
                        if ((value - value.round()).abs() > 0.001) {
                          return const SizedBox.shrink();
                        }
                        final day = value.round() + 1;
                        const marks = <int>{5, 10, 15, 20, 25};
                        if (day < 1 ||
                            day > counts.length ||
                            !marks.contains(day)) {
                          return const SizedBox.shrink();
                        }
                        return SideTitleWidget(
                          meta: meta,
                          space: 3,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 1,
                                height: 4,
                                color: textMuted.withValues(
                                  alpha: isDark ? 0.45 : 0.36,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '$day',
                                style: TextStyle(
                                  fontSize: 8,
                                  fontWeight: FontWeight.w700,
                                  color: textMuted.withValues(alpha: 0.58),
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
                ),
                barTouchData: BarTouchData(
                  enabled: true,
                  handleBuiltInTouches: true,
                  touchTooltipData: BarTouchTooltipData(
                    fitInsideHorizontally: true,
                    fitInsideVertically: true,
                    getTooltipColor: (_) =>
                        Colors.black.withValues(alpha: 0.86),
                    getTooltipItem: (group, groupIndex, rod, rodIndex) {
                      final day = (group.x + 1).clamp(1, counts.length);
                      final date = DateTime(month.year, month.month, day);
                      final count = counts[day - 1];
                      return BarTooltipItem(
                        context.t.strings.legacy.msg_date_memo_count_tooltip(
                          date: DateFormat('yyyy-MM-dd').format(date),
                          count: _formatNumber(count),
                        ),
                        const TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          height: 1.3,
                        ),
                      );
                    },
                  ),
                ),
                extraLinesData: ExtraLinesData(
                  horizontalLines: [
                    HorizontalLine(
                      y: averageCount,
                      color: MemoFlowPalette.primary.withValues(
                        alpha: isDark ? 0.6 : 0.5,
                      ),
                      strokeWidth: 1.2,
                      dashArray: const [6, 4],
                      label: HorizontalLineLabel(
                        show: true,
                        alignment: Alignment.topRight,
                        padding: const EdgeInsets.only(right: 2, bottom: 6),
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: MemoFlowPalette.primary.withValues(
                            alpha: isDark ? 0.95 : 0.86,
                          ),
                        ),
                        labelResolver: (_) => context.t.strings.legacy
                            .msg_average_value(value: averageLabel),
                      ),
                    ),
                  ],
                ),
                barGroups: [
                  for (var i = 0; i < counts.length; i++)
                    BarChartGroupData(
                      x: i,
                      barRods: [
                        BarChartRodData(
                          toY: counts[i].toDouble(),
                          width: 6,
                          color: MemoFlowPalette.primary.withValues(alpha: 0.7),
                          borderRadius: const BorderRadius.vertical(
                            top: Radius.circular(4),
                          ),
                        ),
                      ],
                    ),
                ],
              ),
              duration: const Duration(milliseconds: 420),
              curve: Curves.easeOutCubic,
            ),
          ),
        ],
      ),
    );
  }
}

class _StatsMonthNav extends StatelessWidget {
  const _StatsMonthNav({
    required this.card,
    required this.textMain,
    required this.textMuted,
    required this.label,
    required this.onPick,
    required this.onPrevious,
    required this.onNext,
  });

  final Color card;
  final Color textMain;
  final Color textMuted;
  final String label;
  final VoidCallback? onPick;
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;

  @override
  Widget build(BuildContext context) {
    final title = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: _statsMonthLabelSize,
              fontWeight: FontWeight.w700,
              color: textMain,
            ),
          ),
        ),
        if (onPick != null) ...[
          const SizedBox(width: 2),
          Icon(Icons.expand_more, size: 20, color: textMuted),
        ],
      ],
    );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      decoration: memoFlowCardDecoration(context, color: card),
      child: Row(
        children: [
          _CalendarMonthNavButton(
            icon: Icons.chevron_left,
            onTap: onPrevious,
            color: textMuted,
          ),
          Expanded(
            child: Center(
              child: onPick == null
                  ? title
                  : Material(
                      color: Colors.transparent,
                      child: InkWell(
                        borderRadius: BorderRadius.circular(14),
                        onTap: onPick,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                          child: title,
                        ),
                      ),
                    ),
            ),
          ),
          _CalendarMonthNavButton(
            icon: Icons.chevron_right,
            onTap: onNext,
            color: textMuted,
          ),
        ],
      ),
    );
  }
}

/// Picks a month from a year-by-year grid of month names. Months outside
/// [firstMonth]..[lastMonth] are disabled.
class _MonthPickerDialog extends StatefulWidget {
  const _MonthPickerDialog({
    required this.initialMonth,
    required this.firstMonth,
    required this.lastMonth,
  });

  final DateTime initialMonth;
  final DateTime firstMonth;
  final DateTime lastMonth;

  @override
  State<_MonthPickerDialog> createState() => _MonthPickerDialogState();
}

class _MonthPickerDialogState extends State<_MonthPickerDialog> {
  late int _year = widget.initialMonth.year;

  bool _enabled(DateTime month) =>
      !month.isBefore(
        DateTime(widget.firstMonth.year, widget.firstMonth.month),
      ) &&
      !month.isAfter(DateTime(widget.lastMonth.year, widget.lastMonth.month));

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final card = isDark ? MemoFlowPalette.cardDark : MemoFlowPalette.cardLight;
    final textMain = isDark
        ? MemoFlowPalette.textDark
        : MemoFlowPalette.textLight;
    final textMuted = textMain.withValues(alpha: isDark ? 0.55 : 0.6);
    final localeTag = Localizations.localeOf(context).toLanguageTag();
    String monthName(DateTime month) {
      try {
        return DateFormat.MMM(localeTag).format(month);
      } catch (_) {
        return '${month.month}';
      }
    }

    String yearName(int year) {
      try {
        return DateFormat.y(localeTag).format(DateTime(year));
      } catch (_) {
        return '$year';
      }
    }

    final canGoBack = _year > widget.firstMonth.year;
    final canGoForward = _year < widget.lastMonth.year;
    return Dialog(
      backgroundColor: card,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  _CalendarMonthNavButton(
                    icon: Icons.chevron_left,
                    onTap: canGoBack ? () => setState(() => _year--) : null,
                    color: textMuted,
                  ),
                  Expanded(
                    child: Text(
                      yearName(_year),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: textMain,
                      ),
                    ),
                  ),
                  _CalendarMonthNavButton(
                    icon: Icons.chevron_right,
                    onTap: canGoForward ? () => setState(() => _year++) : null,
                    color: textMuted,
                  ),
                ],
              ),
              const SizedBox(height: 12),
              GridView.count(
                crossAxisCount: 3,
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                mainAxisSpacing: 8,
                crossAxisSpacing: 8,
                childAspectRatio: 2.2,
                children: [
                  for (var m = 1; m <= 12; m++)
                    Builder(
                      builder: (context) {
                        final month = DateTime(_year, m);
                        final enabled = _enabled(month);
                        final selected = _sameMonth(month, widget.initialMonth);
                        return Material(
                          color: selected
                              ? MemoFlowPalette.primary
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(14),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(14),
                            onTap: enabled
                                ? () => Navigator.of(context).pop(month)
                                : null,
                            child: Center(
                              child: Text(
                                monthName(month),
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: selected
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                  color: selected
                                      ? Colors.white
                                      : enabled
                                      ? textMain
                                      : textMuted.withValues(alpha: 0.35),
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _StatsSectionLabel extends StatelessWidget {
  const _StatsSectionLabel({required this.text, required this.color});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }
}

class _MonthTagsCard extends StatelessWidget {
  const _MonthTagsCard({
    required this.card,
    required this.textMain,
    required this.textMuted,
    required this.tags,
  });

  static const int _maxVisibleTags = 12;

  final Color card;
  final Color textMain;
  final Color textMuted;
  final List<TagDistribution> tags;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final visible = tags.take(_maxVisibleTags).toList(growable: false);
    final hidden = tags.length - visible.length;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: memoFlowCardDecoration(context, color: card),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            context.t.strings.legacy.msg_tags,
            style: TextStyle(
              fontSize: _statsCardTitleSize,
              fontWeight: FontWeight.w700,
              color: textMain,
            ),
          ),
          const SizedBox(height: 10),
          if (visible.isEmpty)
            Text(
              context.t.strings.legacy.msg_stats_no_tags_in_month,
              style: TextStyle(fontSize: 13, color: textMuted),
            )
          else
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final tag in visible)
                  _MonthTagChip(tag: tag, isDark: isDark, textMuted: textMuted),
                if (hidden > 0)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 5),
                    child: Text(
                      '+$hidden',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: textMuted,
                      ),
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

class _MonthTagChip extends StatelessWidget {
  const _MonthTagChip({
    required this.tag,
    required this.isDark,
    required this.textMuted,
  });

  final TagDistribution tag;
  final bool isDark;
  final Color textMuted;

  @override
  Widget build(BuildContext context) {
    final accent =
        _tryParseHexColorNew(tag.colorHex) ?? MemoFlowPalette.primary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: isDark ? 0.2 : 0.12),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text.rich(
        TextSpan(
          children: [
            TextSpan(
              text: '#${tag.tag}',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: accent,
              ),
            ),
            TextSpan(
              text: '  ${_formatNumber(tag.count)}',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: textMuted,
                fontFeatures: const [ui.FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _YearCharsTrendCardNew extends StatelessWidget {
  const _YearCharsTrendCardNew({
    required this.card,
    required this.textMain,
    required this.textMuted,
    required this.points,
    required this.isDark,
  });

  final Color card;
  final Color textMain;
  final Color textMuted;
  final List<MonthlyChars> points;
  final bool isDark;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        const defaultChartHeight = 132.0;
        const minChartHeight = 68.0;
        // Padding, title line, the gap below it and the room kept above the
        // top axis label.
        const consumedHeight = 70.0 + _yearChartLabelRoom;
        final chartHeight = constraints.hasBoundedHeight
            ? math.max(minChartHeight, constraints.maxHeight - consumedHeight)
            : defaultChartHeight;

        return Container(
          padding: const EdgeInsets.all(16),
          decoration: memoFlowCardDecoration(context, color: card),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                context.t.strings.legacy.msg_yearly_character_trend,
                style: TextStyle(
                  fontSize: _statsCardTitleSize,
                  fontWeight: FontWeight.w700,
                  color: textMain,
                ),
              ),
              const SizedBox(height: 10 + _yearChartLabelRoom),
              SizedBox(
                height: chartHeight,
                child: _YearCharsTrendChartNew(
                  points: points,
                  textMuted: textMuted,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// The top axis label is centred on the top grid line, so half of it sits
/// above the chart; this keeps that half off the title.
const double _yearChartLabelRoom = 6;

/// Smallest step of 1, 2, 2.5 or 5 times a power of ten that is at least
/// [raw], and at least 1.
double _niceAxisStep(double raw) {
  if (raw <= 1) return 1;
  final magnitude = math
      .pow(10, (math.log(raw) / math.ln10).floor())
      .toDouble();
  for (final factor in const [1.0, 2.0, 2.5, 5.0, 10.0]) {
    final step = factor * magnitude;
    if (step >= raw) return step.ceilToDouble();
  }
  return (10 * magnitude).ceilToDouble();
}

class _YearCharsTrendChartNew extends StatelessWidget {
  const _YearCharsTrendChartNew({
    required this.points,
    required this.textMuted,
  });

  final List<MonthlyChars> points;
  final Color textMuted;

  @override
  Widget build(BuildContext context) {
    if (points.isEmpty) {
      return Center(
        child: Text(
          context.t.strings.legacy.msg_no_data,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            color: textMuted,
          ),
        ),
      );
    }

    final normalized = _normalizeYearPoints(points);
    final spots = <FlSpot>[
      for (var i = 0; i < normalized.length; i++)
        FlSpot(i.toDouble(), normalized[i].totalChars.toDouble()),
    ];
    final maxChars = normalized.fold<int>(
      0,
      (max, item) => item.totalChars > max ? item.totalChars : max,
    );
    // Three even steps whose top line is the top of the chart, so the space
    // under the title is the same whatever the month totals are.
    final yInterval = _niceAxisStep(maxChars * 1.05 / 3);
    final maxY = yInterval * 3;

    return LineChart(
      LineChartData(
        minX: 0,
        maxX: 11,
        minY: 0,
        maxY: maxY,
        borderData: FlBorderData(show: false),
        gridData: FlGridData(
          show: true,
          drawVerticalLine: false,
          horizontalInterval: yInterval,
          getDrawingHorizontalLine: (value) {
            return FlLine(
              color: textMuted.withValues(alpha: 0.16),
              strokeWidth: 1,
            );
          },
        ),
        titlesData: FlTitlesData(
          topTitles: const AxisTitles(
            sideTitles: SideTitles(showTitles: false),
          ),
          rightTitles: const AxisTitles(
            sideTitles: SideTitles(showTitles: false),
          ),
          leftTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 36,
              interval: yInterval,
              getTitlesWidget: (value, meta) {
                return SideTitleWidget(
                  meta: meta,
                  space: 6,
                  child: Text(
                    _formatNumber(value.round()),
                    style: TextStyle(
                      fontSize: 9,
                      fontWeight: FontWeight.w700,
                      color: textMuted.withValues(alpha: 0.72),
                    ),
                  ),
                );
              },
            ),
          ),
          bottomTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 18,
              interval: 1,
              getTitlesWidget: (value, meta) {
                if ((value - value.round()).abs() > 0.001) {
                  return const SizedBox.shrink();
                }
                final index = value.round();
                if (index < 0 || index >= normalized.length) {
                  return const SizedBox.shrink();
                }
                return SideTitleWidget(
                  meta: meta,
                  space: 4,
                  child: Text(
                    '${normalized[index].month.month}',
                    style: TextStyle(
                      fontSize: 9,
                      fontWeight: FontWeight.w700,
                      color: textMuted.withValues(alpha: 0.58),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
        lineTouchData: LineTouchData(
          enabled: true,
          handleBuiltInTouches: true,
          touchTooltipData: LineTouchTooltipData(
            fitInsideHorizontally: true,
            fitInsideVertically: true,
            getTooltipColor: (_) => Colors.black.withValues(alpha: 0.86),
            getTooltipItems: (spots) {
              return spots.map((spot) {
                final index = spot.x.round().clamp(0, normalized.length - 1);
                final point = normalized[index];
                return LineTooltipItem(
                  context.t.strings.legacy.msg_month_characters_tooltip(
                    month: DateFormat('yyyy-MM').format(point.month),
                    chars: _formatNumber(point.totalChars),
                  ),
                  const TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    height: 1.3,
                  ),
                );
              }).toList();
            },
          ),
        ),
        lineBarsData: [
          LineChartBarData(
            spots: spots,
            isCurved: true,
            preventCurveOverShooting: true,
            preventCurveOvershootingThreshold: 0,
            barWidth: 1.5,
            isStrokeCapRound: true,
            color: MemoFlowPalette.primary.withValues(alpha: 0.95),
            dotData: FlDotData(
              show: true,
              getDotPainter: (spot, percent, barData, index) {
                return FlDotCirclePainter(
                  radius: 2.0,
                  color: MemoFlowPalette.primary.withValues(alpha: 0.95),
                  strokeWidth: 1,
                  strokeColor: Colors.white.withValues(alpha: 0.9),
                );
              },
            ),
            belowBarData: BarAreaData(
              show: true,
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  MemoFlowPalette.primary.withValues(alpha: 0.15),
                  MemoFlowPalette.primary.withValues(alpha: 0.02),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  List<MonthlyChars> _normalizeYearPoints(List<MonthlyChars> input) {
    if (input.isEmpty) return const [];

    final sorted = [...input]..sort((a, b) => a.month.compareTo(b.month));
    final endMonth = DateTime(
      sorted.last.month.year,
      sorted.last.month.month,
      1,
    );
    final startMonth = DateTime(endMonth.year, endMonth.month - 11, 1);
    final totals = <DateTime, int>{};
    for (final item in sorted) {
      final key = DateTime(item.month.year, item.month.month, 1);
      totals[key] = (totals[key] ?? 0) + item.totalChars;
    }

    return List<MonthlyChars>.generate(12, (index) {
      final month = DateTime(startMonth.year, startMonth.month + index, 1);
      return MonthlyChars(month: month, totalChars: totals[month] ?? 0);
    });
  }
}

class _BottomMetricRowNew extends StatelessWidget {
  const _BottomMetricRowNew({
    required this.items,
    required this.card,
    required this.textMain,
    required this.textMuted,
  });

  final List<_MetricItemNew> items;
  final Color card;
  final Color textMain;
  final Color textMuted;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < items.length; i++) ...[
          Expanded(
            child: _MiniStatCardNew(
              card: card,
              textMain: textMain,
              textMuted: textMuted,
              icon: items[i].icon,
              label: items[i].label,
              value: items[i].value,
              centerValue: items[i].centerValue,
              tooltip: items[i].tooltip,
            ),
          ),
          if (i < items.length - 1) const SizedBox(width: 12),
        ],
      ],
    );
  }
}

class _BottomMetricWrapNew extends StatelessWidget {
  const _BottomMetricWrapNew({
    required this.items,
    required this.card,
    required this.textMain,
    required this.textMuted,
  });

  final List<_MetricItemNew> items;
  final Color card;
  final Color textMain;
  final Color textMuted;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        const spacing = 12.0;
        final itemWidth = (constraints.maxWidth - spacing) / 2;
        return Wrap(
          spacing: spacing,
          runSpacing: spacing,
          children: [
            for (final item in items)
              SizedBox(
                width: itemWidth,
                child: _MiniStatCardNew(
                  card: card,
                  textMain: textMain,
                  textMuted: textMuted,
                  icon: item.icon,
                  label: item.label,
                  value: item.value,
                  centerValue: item.centerValue,
                  tooltip: item.tooltip,
                ),
              ),
          ],
        );
      },
    );
  }
}

class _MiniStatCardNew extends StatelessWidget {
  const _MiniStatCardNew({
    required this.card,
    required this.textMain,
    required this.textMuted,
    required this.icon,
    required this.label,
    required this.value,
    this.centerValue = false,
    this.tooltip,
  });

  final Color card;
  final Color textMain;
  final Color textMuted;
  final IconData icon;
  final String label;
  final String value;
  final bool centerValue;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final content = Container(
      padding: const EdgeInsets.all(14),
      decoration: memoFlowCardDecoration(context, color: card),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 16, color: MemoFlowPalette.primary),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: textMuted,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (centerValue)
            Center(
              child: Text(
                value,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 36,
                  fontWeight: FontWeight.w700,
                  color: textMain,
                  height: 1,
                ),
              ),
            )
          else
            Text(
              value,
              style: TextStyle(
                fontSize: 36,
                fontWeight: FontWeight.w700,
                color: textMain,
                height: 1,
              ),
            ),
        ],
      ),
    );
    final tip = tooltip?.trim();
    if (tip == null || tip.isEmpty) return content;
    return Tooltip(
      message: tip,
      waitDuration: const Duration(milliseconds: 250),
      child: MouseRegion(cursor: SystemMouseCursors.help, child: content),
    );
  }
}

class _MetricItemNew {
  const _MetricItemNew({
    required this.icon,
    required this.label,
    required this.value,
    this.centerValue = false,
    this.tooltip,
  });

  final IconData icon;
  final String label;
  final String value;
  final bool centerValue;
  final String? tooltip;
}

Color? _tryParseHexColorNew(String? raw) {
  if (raw == null) return null;
  final value = raw.trim();
  if (value.isEmpty) return null;

  final normalized = value.startsWith('#') ? value.substring(1) : value;
  if (normalized.length != 6 && normalized.length != 8) return null;
  final intValue = int.tryParse(normalized, radix: 16);
  if (intValue == null) return null;
  if (normalized.length == 6) return Color(0xFF000000 | intValue);
  return Color(intValue);
}

enum _GrowthTrendNew { up, down, flat }

class _MonthGrowthSummaryNew {
  const _MonthGrowthSummaryNew({required this.text, required this.trend});

  final String text;
  final _GrowthTrendNew trend;
}

_MonthGrowthSummaryNew _buildMonthlyGrowthSummary({
  required BuildContext context,
  required int current,
  required int previous,
}) {
  if (previous <= 0) {
    if (current <= 0) {
      return _MonthGrowthSummaryNew(
        text: context.t.strings.legacy.msg_vs_last_month_same_memo_count,
        trend: _GrowthTrendNew.flat,
      );
    }
    return _MonthGrowthSummaryNew(
      text: context.t.strings.legacy.msg_vs_last_month_increase_memo_count,
      trend: _GrowthTrendNew.up,
    );
  }

  final delta = current - previous;
  if (delta == 0) {
    return _MonthGrowthSummaryNew(
      text: context.t.strings.legacy.msg_vs_last_month_same_memo_count,
      trend: _GrowthTrendNew.flat,
    );
  }

  return _MonthGrowthSummaryNew(
    text: delta > 0
        ? context.t.strings.legacy.msg_vs_last_month_increase_memo_count
        : context.t.strings.legacy.msg_vs_last_month_decrease_memo_count,
    trend: delta > 0 ? _GrowthTrendNew.up : _GrowthTrendNew.down,
  );
}

List<DateTime> _deriveMonths(Map<DateTime, int> dailyCounts) {
  final today = DateTime.now();
  var earliest = DateTime(today.year, today.month);
  var latest = earliest;
  for (final d in dailyCounts.keys) {
    final local = d.toLocal();
    final month = DateTime(local.year, local.month);
    if (month.isBefore(earliest)) earliest = month;
    if (month.isAfter(latest)) latest = month;
  }

  final months = <DateTime>[];
  var cursor = latest;
  while (!cursor.isBefore(earliest)) {
    months.add(cursor);
    cursor = DateTime(cursor.year, cursor.month - 1);
  }
  return months;
}

bool _sameMonth(DateTime a, DateTime b) =>
    a.year == b.year && a.month == b.month;

BoxDecoration _buildCalendarSectionDecoration(
  Color card, {
  required bool isDark,
}) {
  return BoxDecoration(
    color: isDark
        ? Color.alphaBlend(Colors.white.withValues(alpha: 0.02), card)
        : Color.alphaBlend(Colors.white.withValues(alpha: 0.3), card),
    borderRadius: BorderRadius.circular(24),
    border: Border.all(
      color: isDark
          ? Colors.white.withValues(alpha: 0.05)
          : Colors.black.withValues(alpha: 0.03),
    ),
  );
}

String _formatCalendarMonthTitle(BuildContext context, DateTime month) {
  final localeTag = Localizations.localeOf(context).toLanguageTag();
  try {
    return DateFormat.yMMMM(localeTag).format(month);
  } catch (_) {
    return _formatMonth(month);
  }
}

String _formatSelectedDayTitle(BuildContext context, DateTime day) {
  final localeTag = Localizations.localeOf(context).toLanguageTag();
  try {
    return DateFormat.yMMMMd(localeTag).format(day);
  } catch (_) {
    return DateFormat('yyyy-MM-dd').format(day);
  }
}

List<String> _calendarWeekdayLabels(BuildContext context) {
  final localizations = MaterialLocalizations.of(context);
  final weekdays = localizations.narrowWeekdays;
  final firstDay = localizations.firstDayOfWeekIndex;
  return List<String>.generate(
    7,
    (index) => weekdays[(firstDay + index) % weekdays.length],
    growable: false,
  );
}

List<_CalendarDayData> _buildCalendarMonthDays(
  BuildContext context,
  DateTime month,
  Map<DateTime, int> dailyCounts,
) {
  final localizations = MaterialLocalizations.of(context);
  final firstDayOfMonth = DateTime(month.year, month.month, 1);
  final weekdayIndex = firstDayOfMonth.weekday % DateTime.daysPerWeek;
  final leadingDays =
      (weekdayIndex - localizations.firstDayOfWeekIndex + 7) % 7;
  final gridStart = DateTime(month.year, month.month, 1 - leadingDays);
  final today = DateTime.now();
  final normalizedToday = DateTime(today.year, today.month, today.day);
  final maxCount = dailyCounts.values.fold<int>(
    0,
    (max, value) => math.max(max, value),
  );

  return List<_CalendarDayData>.generate(42, (index) {
    final day = DateTime(
      gridStart.year,
      gridStart.month,
      gridStart.day + index,
    );
    final isCurrentMonth = _sameMonth(day, month);
    final count = isCurrentMonth ? (dailyCounts[day] ?? 0) : 0;
    return _CalendarDayData(
      day: day,
      count: count,
      intensity: _resolveCalendarIntensity(count: count, maxCount: maxCount),
      isCurrentMonth: isCurrentMonth,
      isToday: DateUtils.isSameDay(day, normalizedToday),
    );
  }, growable: false);
}

int _resolveCalendarIntensity({required int count, required int maxCount}) {
  if (count <= 0 || maxCount <= 0) return 0;
  if (count >= maxCount) return 6;
  final ratio = count / maxCount;
  return (ratio * 6).ceil().clamp(1, 6);
}

Color _calendarCellFill({
  required int intensity,
  required bool isCurrentMonth,
  required bool isDark,
}) {
  if (!isCurrentMonth) {
    return Colors.transparent;
  }
  if (intensity <= 0) {
    return isDark ? const Color(0xFF2B2B2B) : const Color(0xFFF7F3EE);
  }
  const lightAlphas = <double>[0.16, 0.24, 0.34, 0.46, 0.60, 0.78];
  const darkAlphas = <double>[0.22, 0.30, 0.40, 0.54, 0.68, 0.84];
  final alpha = isDark ? darkAlphas[intensity - 1] : lightAlphas[intensity - 1];
  return MemoFlowPalette.primary.withValues(alpha: alpha);
}

Color _calendarCellTextColor({
  required Color textMain,
  required Color textMuted,
  required int intensity,
  required bool isCurrentMonth,
}) {
  if (!isCurrentMonth) {
    return textMuted.withValues(alpha: 0.38);
  }
  if (intensity >= 4) {
    return Colors.white;
  }
  if (intensity > 0) {
    return textMain;
  }
  return textMuted.withValues(alpha: 0.88);
}

String _buildCalendarDayTooltip(
  BuildContext context, {
  required DateTime day,
  required int count,
}) {
  final dateLabel = DateFormat('yyyy-MM-dd').format(day);
  return context.t.strings.stats.dateMemoCount(
    date: dateLabel,
    count: _formatNumber(count),
  );
}

List<int> _toMonthSeries(DateTime selected, Map<DateTime, int> counts) {
  final daysInMonth = DateTime(selected.year, selected.month + 1, 0).day;
  final list = List<int>.filled(daysInMonth, 0);
  for (final entry in counts.entries) {
    final local = entry.key.toLocal();
    if (local.year != selected.year || local.month != selected.month) continue;
    final idx = local.day - 1;
    if (idx >= 0 && idx < list.length) {
      list[idx] += entry.value;
    }
  }
  return list;
}

int _currentStreakDays(Map<DateTime, int> dailyCounts) {
  final todayLocal = DateTime.now();
  var day = DateTime(todayLocal.year, todayLocal.month, todayLocal.day);
  var streak = 0;
  while (true) {
    final c = dailyCounts[day] ?? 0;
    if (c <= 0) break;
    streak++;
    day = day.subtract(const Duration(days: 1));
  }
  return streak;
}

int _longestStreakDays(Map<DateTime, int> dailyCounts) {
  if (dailyCounts.isEmpty) return 0;
  final days = dailyCounts.keys.toList()..sort();

  var longest = 0;
  var streak = 0;
  DateTime? previous;
  for (final day in days) {
    final count = dailyCounts[day] ?? 0;
    if (count <= 0) continue;

    if (previous != null && day.difference(previous).inDays == 1) {
      streak += 1;
    } else {
      streak = 1;
    }
    if (streak > longest) longest = streak;
    previous = day;
  }
  return longest;
}

int _averageCharsPerNaturalDay({
  required int totalChars,
  required int naturalDays,
}) {
  if (totalChars <= 0 || naturalDays <= 0) return 0;
  return (totalChars / naturalDays).round();
}

String _formatHourRange(int? hour) {
  if (hour == null || hour < 0 || hour > 23) return '--';
  final start = hour.toString().padLeft(2, '0');
  return '$start:00';
}

({int weekday, int count})? _mostActiveWeekday(Map<DateTime, int> dailyCounts) {
  if (dailyCounts.isEmpty) return null;
  final totals = List<int>.filled(7, 0);
  for (final entry in dailyCounts.entries) {
    final count = entry.value;
    if (count <= 0) continue;
    final weekday = entry.key.toLocal().weekday;
    if (weekday >= 1 && weekday <= 7) {
      totals[weekday - 1] += count;
    }
  }

  var bestWeekday = -1;
  var bestCount = 0;
  for (var i = 0; i < totals.length; i++) {
    final value = totals[i];
    if (value > bestCount) {
      bestWeekday = i + 1;
      bestCount = value;
    }
  }
  if (bestWeekday < 1 || bestCount <= 0) return null;
  return (weekday: bestWeekday, count: bestCount);
}

String _weekdayLabel(BuildContext context, int? weekday) {
  switch (weekday) {
    case DateTime.monday:
      return context.t.strings.legacy.msg_weekday_monday;
    case DateTime.tuesday:
      return context.t.strings.legacy.msg_weekday_tuesday;
    case DateTime.wednesday:
      return context.t.strings.legacy.msg_weekday_wednesday;
    case DateTime.thursday:
      return context.t.strings.legacy.msg_weekday_thursday;
    case DateTime.friday:
      return context.t.strings.legacy.msg_weekday_friday;
    case DateTime.saturday:
      return context.t.strings.legacy.msg_weekday_saturday;
    case DateTime.sunday:
      return context.t.strings.legacy.msg_weekday_sunday;
    default:
      return '--';
  }
}

String _formatMonth(DateTime month) =>
    '${month.year}-${month.month.toString().padLeft(2, '0')}';

String _formatNumber(int n) {
  final s = n.toString();
  final buf = StringBuffer();
  for (var i = 0; i < s.length; i++) {
    final idxFromEnd = s.length - i;
    buf.write(s[i]);
    if (idxFromEnd > 1 && idxFromEnd % 3 == 1) {
      buf.write(',');
    }
  }
  return buf.toString();
}
