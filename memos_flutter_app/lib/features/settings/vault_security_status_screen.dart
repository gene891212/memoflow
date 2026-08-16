// ignore_for_file: use_build_context_synchronously

part of 'webdav_sync_screen.dart';

class VaultSecurityStatusScreen extends ConsumerStatefulWidget {
  const VaultSecurityStatusScreen({super.key});

  @override
  ConsumerState<VaultSecurityStatusScreen> createState() =>
      _VaultSecurityStatusScreenState();
}

class _VaultSecurityStatusScreenState
    extends ConsumerState<VaultSecurityStatusScreen> {
  WebDavSyncMeta? _remoteMeta;
  WebDavVaultState _vaultState = WebDavVaultState.defaults;
  WebDavExportStatus? _exportStatus;
  final _timeFormat = DateFormat('yyyy-MM-dd HH:mm');
  bool _loading = true;
  bool _loadingInFlight = false;
  bool _reminderShown = false;

  @override
  void initState() {
    super.initState();
    _loadStatus();
  }

  Future<void> _loadStatus() async {
    if (_loadingInFlight) return;
    _loadingInFlight = true;
    setState(() => _loading = true);
    try {
      final meta = await ref
          .read(desktopSyncFacadeProvider)
          .fetchWebDavSyncMeta();
      final exportStatus = await ref
          .read(desktopSyncFacadeProvider)
          .fetchWebDavExportStatus();
      final vaultState = await ref
          .read(webDavVaultStateRepositoryProvider)
          .read();
      if (!mounted) return;
      setState(() {
        _remoteMeta = meta;
        _vaultState = vaultState;
        _exportStatus = exportStatus;
        _loading = false;
      });
      _maybeShowCleanupReminder();
    } on SyncError catch (error) {
      _handleLoadError(error);
    } catch (error) {
      _handleLoadError(error);
    } finally {
      _loadingInFlight = false;
    }
  }

  void _handleLoadError(Object error) {
    if (!mounted) return;
    setState(() => _loading = false);
    if (kDebugMode) {
      debugPrint(
        'Vault status load failed: ${LogSanitizer.sanitizeText(error.toString())}',
      );
    }
    final message = error is SyncError
        ? presentSyncError(language: context.appLanguage, error: error)
        : context.t.strings.vaultSecurityStatus.webdavRequestFailed;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        action: SnackBarAction(
          label: context.t.strings.vaultSecurityStatus.retry,
          onPressed: _loadStatus,
        ),
      ),
    );
  }

  void _maybeShowCleanupReminder() {
    if (_reminderShown) return;
    final meta = _remoteMeta;
    if (meta != null && meta.deprecatedFiles.isNotEmpty) {
      final remindAfterRaw = meta.deprecatedRemindAfter ?? '';
      final remindAfter = DateTime.tryParse(remindAfterRaw);
      if (remindAfter != null &&
          !DateTime.now().toUtc().isBefore(remindAfter)) {
        _reminderShown = true;
        WidgetsBinding.instance.addPostFrameCallback((_) async {
          if (!mounted) return;
          final confirm =
              await showDialog<bool>(
                context: context,
                builder: (context) => AlertDialog(
                  title: Text(
                    context.t.strings.vaultSecurityStatus.cleanRemotePlaintext,
                  ),
                  content: Text(
                    context.t.strings.vaultSecurityStatus.legacyPlaintextFilesWereDetected,
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => context.safePop(false),
                      child: Text(context.t.strings.vaultSecurityStatus.cancel),
                    ),
                    FilledButton(
                      onPressed: () => context.safePop(true),
                      child: Text(context.t.strings.vaultSecurityStatus.confirm),
                    ),
                  ],
                ),
              ) ??
              false;
          if (confirm) {
            await _handleCleanRemotePlain();
          }
        });
        return;
      }
    }

    final exportStatus = _exportStatus;
    if (exportStatus == null || !exportStatus.plainDeprecated) return;
    final remindAfterRaw = exportStatus.plainRemindAfter ?? '';
    final remindAfter = DateTime.tryParse(remindAfterRaw);
    if (remindAfter == null) return;
    if (DateTime.now().toUtc().isBefore(remindAfter)) return;
    _reminderShown = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final confirm =
          await showDialog<bool>(
            context: context,
            builder: (context) => AlertDialog(
              title: Text(
                context.t.strings.vaultSecurityStatus.cleanExportPlaintext,
              ),
              content: Text(
                context.t.strings.vaultSecurityStatus.legacyPlaintextExportWasDetected,
              ),
              actions: [
                TextButton(
                  onPressed: () => context.safePop(false),
                  child: Text(context.t.strings.vaultSecurityStatus.cancel),
                ),
                FilledButton(
                  onPressed: () => context.safePop(true),
                  child: Text(context.t.strings.vaultSecurityStatus.confirm),
                ),
              ],
            ),
          ) ??
          false;
      if (confirm) {
        await _handleCleanExportPlain();
      }
    });
  }

  Future<void> _handleCleanRemotePlain() async {
    final cleaned = await ref
        .read(desktopSyncFacadeProvider)
        .cleanWebDavDeprecatedPlainFiles();
    if (!mounted) return;
    if (cleaned == null) {
      showTopToast(
        context,
        context.t.strings.vaultSecurityStatus.noPlaintextFilesDetected,
      );
      return;
    }
    await _loadStatus();
    showTopToast(
      context,
      context.t.strings.vaultSecurityStatus.remotePlaintextCleaned,
    );
  }

  Future<void> _handleCleanExportPlain() async {
    final result = await ref
        .read(desktopSyncFacadeProvider)
        .cleanWebDavPlainExport();
    if (!mounted) return;
    if (result == WebDavExportCleanupStatus.blocked) {
      showTopToast(
        context,
        context.t.strings.vaultSecurityStatus.completeAnEncryptedExportUpload,
      );
      return;
    }
    if (result == WebDavExportCleanupStatus.notFound) {
      showTopToast(
        context,
        context.t.strings.vaultSecurityStatus.noPlaintextExportDetected,
      );
      return;
    }
    await _loadStatus();
    showTopToast(
      context,
      context.t.strings.vaultSecurityStatus.plaintextExportCleaned,
    );
  }

  Future<String?> _promptVaultPassword({required String title}) async {
    var password = '';
    final confirmed =
        await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: Text(title),
            content: TextField(
              autofocus: true,
              obscureText: true,
              decoration: InputDecoration(
                hintText: context.t.strings.vaultSecurityStatus.enterVaultPassword,
              ),
              onChanged: (value) => password = value,
              onSubmitted: (_) => dialogContext.safePop(true),
            ),
            actions: [
              TextButton(
                onPressed: () => dialogContext.safePop(false),
                child: Text(context.t.strings.vaultSecurityStatus.cancel),
              ),
              FilledButton(
                onPressed: () => dialogContext.safePop(true),
                child: Text(context.t.strings.vaultSecurityStatus.confirm),
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed) return null;
    password = password.trim();
    if (password.isEmpty) return null;
    return password;
  }

  Future<bool> _verifyVaultPassword(String password) async {
    try {
      final settings = ref.read(webDavSettingsProvider);
      final accountKey = ref.read(appSessionProvider).valueOrNull?.currentKey;
      if (accountKey == null || accountKey.trim().isEmpty) return false;
      final vaultService = ref.read(webDavVaultServiceProvider);
      final config = await vaultService.loadConfig(
        settings: settings,
        accountKey: accountKey,
      );
      if (config == null) return false;
      await vaultService.resolveMasterKey(password, config);
      return true;
    } on SyncError catch (error) {
      if (!mounted) return false;
      final message = presentSyncError(
        language: context.appLanguage,
        error: error,
      );
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
      return false;
    } catch (e) {
      if (!mounted) return false;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(e.toString())));
      return false;
    }
  }

  Future<void> _handleViewRecoveryCode() async {
    final password = await _promptVaultPassword(
      title: context.t.strings.vaultSecurityStatus.verifyVaultPassword,
    );
    if (!mounted || password == null) return;
    final verified = await _verifyVaultPassword(password);
    if (!mounted || !verified) return;

    final recovery = await ref
        .read(webDavVaultRecoveryRepositoryProvider)
        .read();
    if (!mounted) return;
    if (recovery == null || recovery.trim().isEmpty) {
      showTopToast(
        context,
        context.t.strings.vaultSecurityStatus.recoveryCodeIsNotStored,
      );
      return;
    }

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(context.t.strings.vaultSecurityStatus.vaultRecoveryCode),
        content: SelectableText(
          recovery,
          style: const TextStyle(
            fontFamily: 'monospace',
            fontSize: 15,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.5,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: recovery));
              if (!dialogContext.mounted) return;
              ScaffoldMessenger.of(dialogContext).showSnackBar(
                SnackBar(
                  content: Text(
                    context.t.strings.vaultSecurityStatus.recoveryCodeCopied,
                  ),
                ),
              );
            },
            child: Text(context.t.strings.vaultSecurityStatus.copy),
          ),
          FilledButton(
            onPressed: () => dialogContext.safePop(),
            child: Text(context.t.strings.vaultSecurityStatus.ok),
          ),
        ],
      ),
    );
  }

  Future<void> _handleBackupTest() async {
    final mode = await showDialog<_BackupTestMode>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.t.strings.vaultSecurityStatus.backupRestoreTest),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(context.t.strings.vaultSecurityStatus.quickVerify),
              subtitle: Text(
                context.t.strings.vaultSecurityStatus.decryptIndexAndSnapshotWithout,
              ),
              onTap: () => Navigator.of(context).pop(_BackupTestMode.quick),
            ),
            ListTile(
              title: Text(
                context.t.strings.vaultSecurityStatus.fullRestoreAdvanced,
              ),
              subtitle: Text(
                context.t.strings.vaultSecurityStatus.decryptAllObjectsWithTemporary,
              ),
              onTap: () => Navigator.of(context).pop(_BackupTestMode.deep),
            ),
          ],
        ),
      ),
    );
    if (!mounted || mode == null) return;

    String? password;
    final stored = await ref.read(webDavVaultPasswordRepositoryProvider).read();
    if (stored != null && stored.trim().isNotEmpty) {
      password = stored;
    } else {
      password = await _promptVaultPassword(
        title: context.t.strings.vaultSecurityStatus.enterVaultPassword,
      );
    }
    if (!mounted || password == null || password.trim().isEmpty) return;

    final error = await ref
        .read(desktopSyncFacadeProvider)
        .verifyWebDavBackup(
          password: password,
          deep: mode == _BackupTestMode.deep,
        );
    if (!mounted) return;
    if (error == null) {
      showTopToast(
        context,
        context.t.strings.vaultSecurityStatus.backupVerifiedSuccessfully,
      );
      return;
    }
    final message = presentSyncError(
      language: context.appLanguage,
      error: error,
    );
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  void _setLocalPlainCache(bool value) {
    ref.read(webDavSettingsProvider.notifier).setVaultKeepPlainCache(value);
    setState(() {});
  }

  Future<void> _handleClearLocalPlainCache() async {
    if (!mounted) return;
    _setLocalPlainCache(false);
    showTopToast(
      context,
      context.t.strings.vaultSecurityStatus.localPlaintextCacheCleared,
    );
  }

  String _formatTimeLabel(String? raw) {
    if (raw == null || raw.trim().isEmpty) {
      return context.t.strings.vaultSecurityStatus.notRecorded;
    }
    final parsed = DateTime.tryParse(raw);
    if (parsed == null) return raw;
    return _timeFormat.format(parsed.toLocal());
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(webDavSettingsProvider);
    final localLibrary = ref.watch(currentLocalLibraryProvider);
    final vaultEnabled = settings.vaultEnabled;
    final deprecatedCount = _remoteMeta?.deprecatedFiles.length ?? 0;
    final hasLocalPlainCache = settings.vaultKeepPlainCache;
    final recoveryVerified = _vaultState.recoveryVerified;
    final exportStatus = _exportStatus;
    final exportPathAvailable =
        localLibrary == null &&
        (settings.backupMirrorTreeUri.trim().isNotEmpty ||
            settings.backupMirrorRootPath.trim().isNotEmpty);
    final exportPlainDetected = exportStatus?.plainDetected ?? false;
    final exportPlainDeprecated = exportStatus?.plainDeprecated ?? false;
    final statusEntries = <_StatusEntry>[
      _StatusEntry(
        label: context.t.strings.vaultSecurityStatus.vaultEnabled,
        value: vaultEnabled
            ? context.t.strings.vaultSecurityStatus.yes
            : context.t.strings.vaultSecurityStatus.no,
        status: vaultEnabled ? _StatusKind.good : _StatusKind.warn,
      ),
      _StatusEntry(
        label: context.t.strings.vaultSecurityStatus.recoveryCode,
        value: recoveryVerified
            ? context.t.strings.vaultSecurityStatus.verified
            : context.t.strings.vaultSecurityStatus.notVerified,
        status: recoveryVerified ? _StatusKind.good : _StatusKind.warn,
      ),
      _StatusEntry(
        label: context.t.strings.vaultSecurityStatus.remotePlaintext,
        value: deprecatedCount == 0
            ? context.t.strings.vaultSecurityStatus.notDetected
            : context.t.strings.vaultSecurityStatus.deprecatedDetected(count: deprecatedCount),
        status: deprecatedCount == 0 ? _StatusKind.good : _StatusKind.warn,
      ),
      _StatusEntry(
        label: context.t.strings.vaultSecurityStatus.localPlaintextCache,
        value: hasLocalPlainCache
            ? context.t.strings.vaultSecurityStatus.possible
            : context.t.strings.vaultSecurityStatus.notDetected,
        status: hasLocalPlainCache ? _StatusKind.warn : _StatusKind.good,
      ),
      if (exportPathAvailable) ...[
        _StatusEntry(
          label: context.t.strings.vaultSecurityStatus.exportPlaintext,
          value: exportPlainDetected
              ? exportPlainDeprecated
                    ? context.t.strings.vaultSecurityStatus.detectedLegacy
                    : context.t.strings.vaultSecurityStatus.detected
              : context.t.strings.vaultSecurityStatus.notDetected,
          status: exportPlainDetected ? _StatusKind.warn : _StatusKind.good,
        ),
        _StatusEntry(
          label: context.t.strings.vaultSecurityStatus.lastExport,
          value: _formatTimeLabel(exportStatus?.lastExportSuccessAt),
          status: (exportStatus?.lastExportSuccessAt ?? '').isNotEmpty
              ? _StatusKind.good
              : _StatusKind.warn,
        ),
        _StatusEntry(
          label: context.t.strings.vaultSecurityStatus.lastUpload,
          value: _formatTimeLabel(exportStatus?.lastUploadSuccessAt),
          status: (exportStatus?.lastUploadSuccessAt ?? '').isNotEmpty
              ? _StatusKind.good
              : _StatusKind.warn,
        ),
      ],
    ];

    return SettingsPage(
      title: Text(context.t.strings.vaultSecurityStatus.vaultSecurityStatus),
      children: [
        SettingsSection(
          children: [
            for (final entry in statusEntries) _VaultStatusRow(entry: entry),
            if (_loading)
              _VaultLoadingRow(
                label: context.t.strings.vaultSecurityStatus.checking,
              ),
          ],
        ),
        const SizedBox(height: 12),
        SettingsSection(
          children: [
            SettingsToggleRow(
              label: context.t.strings.vaultSecurityStatus.keepLocalPlaintextTemporarily,
              description: context.t.strings.vaultSecurityStatus.forTransitionOnlyTurnOff,
              value: hasLocalPlainCache,
              onChanged: vaultEnabled ? _setLocalPlainCache : null,
            ),
          ],
        ),
        const SizedBox(height: 16),
        Wrap(
          spacing: 10,
          runSpacing: 8,
          children: [
            _VaultActionButton(
              label: context.t.strings.vaultSecurityStatus.viewRecoveryCode,
              icon: Icons.visibility_outlined,
              onPressed: vaultEnabled ? _handleViewRecoveryCode : null,
            ),
            _VaultActionButton(
              label: context.t.strings.vaultSecurityStatus.cleanRemotePlaintext,
              icon: Icons.delete_outline,
              onPressed: deprecatedCount == 0 ? null : _handleCleanRemotePlain,
            ),
            if (exportPathAvailable)
              _VaultActionButton(
                label: context.t.strings.vaultSecurityStatus.cleanExportPlaintext,
                icon: Icons.delete_sweep_outlined,
                onPressed: exportPlainDetected ? _handleCleanExportPlain : null,
              ),
            _VaultActionButton(
              label: context.t.strings.vaultSecurityStatus.cleanLocalPlaintext,
              icon: Icons.cleaning_services_outlined,
              onPressed: hasLocalPlainCache
                  ? _handleClearLocalPlainCache
                  : null,
            ),
            _VaultActionButton(
              label: context.t.strings.vaultSecurityStatus.backupRestoreTest,
              icon: Icons.shield_outlined,
              onPressed: vaultEnabled ? _handleBackupTest : null,
              variant: PlatformPrimaryActionVariant.filled,
            ),
          ],
        ),
      ],
    );
  }
}

class _StatusEntry {
  const _StatusEntry({
    required this.label,
    required this.value,
    required this.status,
  });

  final String label;
  final String value;
  final _StatusKind status;
}

enum _StatusKind { good, warn }

class _VaultStatusRow extends StatelessWidget {
  const _VaultStatusRow({required this.entry});

  final _StatusEntry entry;

  @override
  Widget build(BuildContext context) {
    final isGood = entry.status == _StatusKind.good;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final statusColor = isGood
        ? (isDark ? const Color(0xFF66BB6A) : const Color(0xFF2E7D32))
        : (isDark ? const Color(0xFFFFD54F) : const Color(0xFFF9A825));

    return PlatformListSectionRow(
      leading: Icon(
        isGood ? Icons.check_circle : Icons.warning_amber_rounded,
        color: statusColor,
        size: 18,
      ),
      title: SettingsRowTitle(entry.label),
      subtitle: SettingsRowDescription(entry.value),
      denseOnDesktop: false,
    );
  }
}

class _VaultLoadingRow extends StatelessWidget {
  const _VaultLoadingRow({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return PlatformListSectionRow(
      leading: const SizedBox(
        width: 18,
        height: 18,
        child: CircularProgressIndicator(strokeWidth: 2),
      ),
      title: SettingsRowDescription(label),
      denseOnDesktop: false,
    );
  }
}

class _VaultActionButton extends StatelessWidget {
  const _VaultActionButton({
    required this.label,
    required this.icon,
    required this.onPressed,
    this.variant = PlatformPrimaryActionVariant.outlined,
  });

  final String label;
  final IconData icon;
  final VoidCallback? onPressed;
  final PlatformPrimaryActionVariant variant;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(minWidth: 184, maxWidth: 280),
      child: SettingsAction(
        label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        icon: Icon(icon, size: 18),
        onPressed: onPressed,
        variant: variant,
      ),
    );
  }
}

enum _BackupTestMode { quick, deep }
