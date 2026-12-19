import 'package:dio/dio.dart';

import '../models/instance_profile.dart';
import '../models/memo.dart';
import 'memo_api_discovery.dart';
import 'memo_api_facade.dart';
import 'memo_api_version.dart';
import 'memo_login_dispatch.dart';
import 'memos_api.dart';

class MemoApiProbeFailure {
  const MemoApiProbeFailure({
    required this.version,
    required this.step,
    required this.endpoint,
    required this.statusCode,
    required this.reason,
  });

  final MemoApiVersion version;
  final String step;
  final String endpoint;
  final int? statusCode;
  final String reason;

  String toDiagnosticLine() {
    final statusLabel = statusCode == null ? '-' : statusCode.toString();
    return '[${version.versionString}] step=$step endpoint=$endpoint status=$statusLabel reason=$reason';
  }
}

class MemoApiVersionProbeReport {
  const MemoApiVersionProbeReport({
    required this.version,
    required this.passed,
    required this.failures,
    this.deferredCleanup = const MemoApiProbeDeferredCleanup(),
  });

  final MemoApiVersion version;
  final bool passed;
  final List<MemoApiProbeFailure> failures;
  final MemoApiProbeDeferredCleanup deferredCleanup;
}

class MemoApiProbeDeferredCleanup {
  const MemoApiProbeDeferredCleanup({this.memoUid, this.attachmentName});

  final String? memoUid;
  final String? attachmentName;

  bool get hasPending =>
      (memoUid ?? '').trim().isNotEmpty ||
      (attachmentName ?? '').trim().isNotEmpty;
}

class MemoApiProbeSummary {
  const MemoApiProbeSummary({required this.reports});

  final List<MemoApiVersionProbeReport> reports;

  List<MemoApiVersion> get passedVersions => reports
      .where((report) => report.passed)
      .map((report) => report.version)
      .toList(growable: false);

  bool get hasSuccess => passedVersions.isNotEmpty;

  String buildDiagnostics() {
    final buffer = StringBuffer();
    for (final report in reports) {
      final status = report.passed ? 'PASS' : 'FAIL';
      buffer.writeln('${report.version.versionString}: $status');
      for (final failure in report.failures) {
        buffer.writeln('  ${failure.toDiagnosticLine()}');
      }
    }
    return buffer.toString().trim();
  }
}

class MemoApiProbeService {
  const MemoApiProbeService();

  Future<MemoApiProbeSummary> probeAll({
    required Uri baseUrl,
    required String personalAccessToken,
    required String probeMemoNotice,
    List<MemoApiVersion> versions = kMemoApiVersionsProbeOrder,
  }) async {
    final reports = <MemoApiVersionProbeReport>[];
    if (versions.isEmpty) return MemoApiProbeSummary(reports: reports);
    final discovery = discoverMemoApiProfile(baseUrl);
    for (final version in versions) {
      reports.add(
        await _probeSingle(
          baseUrl: baseUrl,
          personalAccessToken: personalAccessToken,
          version: version,
          probeMemoNotice: probeMemoNotice,
          discovery: discovery,
        ),
      );
    }
    return MemoApiProbeSummary(reports: reports);
  }

  Future<MemoApiVersionProbeReport> probeSingle({
    required Uri baseUrl,
    required String personalAccessToken,
    required MemoApiVersion version,
    required String probeMemoNotice,
    bool deferCleanup = false,
    InstanceProfile? discoveredProfile,
    bool v030LoginReadsValidated = false,
  }) => _probeSingle(
    baseUrl: baseUrl,
    personalAccessToken: personalAccessToken,
    version: version,
    probeMemoNotice: probeMemoNotice,
    deferCleanup: deferCleanup,
    v030LoginReadsValidated: v030LoginReadsValidated,
    discovery: discoveredProfile == null
        ? discoverMemoApiProfile(baseUrl)
        : Future.value(discoveredProfile),
  );

  Future<MemoApiVersionProbeReport> _probeSingle({
    required Uri baseUrl,
    required String personalAccessToken,
    required MemoApiVersion version,
    required String probeMemoNotice,
    required Future<InstanceProfile> discovery,
    bool deferCleanup = false,
    bool v030LoginReadsValidated = false,
  }) async {
    // The discovery step below still reports a failed discovery.
    final reportedVersion = await discovery
        .then<String?>((profile) => profile.version)
        .catchError((Object _) => null);
    final api = MemoApiFacade.authenticated(
      baseUrl: baseUrl,
      personalAccessToken: personalAccessToken,
      version: version,
      serverVersion: reportedVersion,
    );

    final failures = <MemoApiProbeFailure>[];
    String? createdMemoUid;
    String? createdAttachmentName;
    var deferredCleanup = const MemoApiProbeDeferredCleanup();
    final forceDeleteMemo = _supportsForceDeleteMemo(version);
    final seed = DateTime.now().toUtc().microsecondsSinceEpoch;
    final memoId = '$kMemoApiProbeMemoIdPrefix$seed';
    final contentPrefix = '[MemoFlow Probe ${version.versionString}]';
    final normalizedProbeMemoNotice = probeMemoNotice.trim();
    final createContent = normalizedProbeMemoNotice.isEmpty
        ? '$contentPrefix create'
        : '$contentPrefix create\n$normalizedProbeMemoNotice';
    final updateContent = normalizedProbeMemoNotice.isEmpty
        ? '$contentPrefix update'
        : '$contentPrefix update\n$normalizedProbeMemoNotice';
    final plainTextOnly = version.requiresVerifiedLogin;
    // The calendar pilot creates private text and never edits: its probe
    // creates one private memo, reads it back and removes it.
    final createOnly = version.isCalendarTextPilot;
    // The calendar memo id is chosen here, so a memo the server may have
    // stored without a usable answer can still be removed.
    var createOutcomeUnknown = false;
    // Set when the server stored the memo under a name of its own choosing.
    String? strayMemoName;

    Future<void> deleteProbeMemo(String memoUid) => _runStep(
      failures: failures,
      version: version,
      step: 'delete_memo',
      endpointHint: _endpointHint(version: version, step: 'delete_memo'),
      action: () async {
        // The probe removes its own memo also when the login it runs in has
        // just been stopped.
        await withoutMemoLoginDispatchGate(
          () => createOnly
              ? api.deleteProbeMemo(memoUid: memoUid)
              : api.deleteMemo(memoUid: memoUid, force: forceDeleteMemo),
        );
        createdMemoUid = null;
      },
    );

    try {
      await _runStep(
        failures: failures,
        version: version,
        step: 'discover_version',
        endpointHint: createOnly
            ? 'api/instance/profile'
            : 'api/v1/instance/profile or api/v1/status',
        action: () async {
          resolveDiscoveredMemoApiVersion(
            await discovery,
            selectedVersion: version,
          );
        },
      );
      if (!(plainTextOnly && v030LoginReadsValidated)) {
        await _runStep(
          failures: failures,
          version: version,
          step: 'current_user',
          endpointHint: _endpointHint(version: version, step: 'current_user'),
          action: () async {
            await api.getCurrentUser();
          },
        );

        await _runStep(
          failures: failures,
          version: version,
          step: 'list_memos_normal',
          endpointHint: _endpointHint(
            version: version,
            step: 'list_memos_normal',
          ),
          action: () async {
            await api.listMemos(pageSize: 1, state: 'NORMAL');
          },
        );
      }

      await _runStep(
        failures: failures,
        version: version,
        step: 'list_memos_archived',
        endpointHint: _endpointHint(
          version: version,
          step: 'list_memos_archived',
        ),
        action: () async {
          await api.listMemos(pageSize: 1, state: 'ARCHIVED');
        },
      );

      await _runStep(
        failures: failures,
        version: version,
        step: 'create_memo',
        endpointHint: _endpointHint(version: version, step: 'create_memo'),
        action: () async {
          final Memo memo;
          try {
            memo = await api.createMemo(
              memoId: memoId,
              content: createContent,
              visibility: 'PRIVATE',
              pinned: false,
            );
          } catch (error) {
            // A request that was never sent stored nothing.
            createOutcomeUnknown =
                createOnly &&
                !_isDefiniteRefusal(error) &&
                !isWithheldMemoLoginRequest(error);
            if (createOnly && error is UnconfirmedMemoCreateException) {
              final stored = error.storedName?.trim() ?? '';
              if (stored.isNotEmpty && stored != 'memos/$memoId') {
                strayMemoName = stored;
              }
            }
            rethrow;
          }
          createdMemoUid = memo.uid;
          if (createdMemoUid == null || createdMemoUid!.trim().isEmpty) {
            throw const FormatException('create_memo returned empty uid');
          }
        },
      );

      final memoUid = createdMemoUid!;
      if (!createOnly) {
        await _runStep(
          failures: failures,
          version: version,
          step: 'update_memo',
          endpointHint: _endpointHint(version: version, step: 'update_memo'),
          action: () async {
            await api.updateMemo(memoUid: memoUid, content: updateContent);
          },
        );
      }

      if (plainTextOnly) {
        final expectedContent = createOnly ? createContent : updateContent;
        await _runStep(
          failures: failures,
          version: version,
          step: 'read_memo',
          endpointHint: _endpointHint(version: version, step: 'read_memo'),
          action: () async {
            final memo = await api.getMemo(memoUid: memoUid);
            if (memo.uid != memoUid || memo.content != expectedContent) {
              throw FormatException(
                createOnly
                    ? 'Memo readback did not match the created memo'
                    : 'Memo readback did not match the update',
              );
            }
          },
        );
      } else {
        await _runStep(
          failures: failures,
          version: version,
          step: 'archive_memo',
          endpointHint: _endpointHint(version: version, step: 'archive_memo'),
          action: () async {
            await api.updateMemo(memoUid: memoUid, state: 'ARCHIVED');
          },
        );

        await _runStep(
          failures: failures,
          version: version,
          step: 'attachment_upload',
          endpointHint: _endpointHint(
            version: version,
            step: 'attachment_upload',
          ),
          action: () async {
            final attachment = await api.createAttachment(
              attachmentId: 'probe-file-$seed',
              filename: 'probe.txt',
              mimeType: 'text/plain',
              bytes: _probeFileBytes,
            );
            createdAttachmentName = attachment.name;
            if (createdAttachmentName == null ||
                createdAttachmentName!.trim().isEmpty) {
              throw const FormatException(
                'attachment_upload returned empty name',
              );
            }
          },
        );

        final attachmentName = createdAttachmentName!;
        await _runStep(
          failures: failures,
          version: version,
          step: 'attachment_bind',
          endpointHint: _endpointHint(
            version: version,
            step: 'attachment_bind',
          ),
          action: () async {
            await api.setMemoAttachments(
              memoUid: memoUid,
              attachmentNames: <String>[attachmentName],
            );
          },
        );

        await _runStep(
          failures: failures,
          version: version,
          step: 'attachment_list',
          endpointHint: _endpointHint(
            version: version,
            step: 'attachment_list',
          ),
          action: () async {
            final expectedUid = _attachmentUidFromName(attachmentName);
            if (version == MemoApiVersion.v021) {
              final memo = await api.getMemo(memoUid: memoUid);
              final exists = memo.attachments.any(
                (item) =>
                    item.name == attachmentName ||
                    item.uid == expectedUid ||
                    _attachmentUidFromName(item.name) == expectedUid,
              );
              if (!exists) {
                throw const FormatException(
                  'attachment missing from memo response',
                );
              }
              return;
            }

            final list = await api.listMemoAttachments(memoUid: memoUid);
            final exists = list.any(
              (item) =>
                  item.name == attachmentName ||
                  item.uid == expectedUid ||
                  _attachmentUidFromName(item.name) == expectedUid,
            );
            if (!exists) {
              throw const FormatException(
                'attachment missing from list response',
              );
            }
          },
        );

        await _runStep(
          failures: failures,
          version: version,
          step: 'attachment_get',
          endpointHint: _endpointHint(version: version, step: 'attachment_get'),
          action: () async {
            final uid = _attachmentUidFromName(attachmentName);
            if (uid.isEmpty) {
              throw const FormatException('attachment uid is empty');
            }
            await api.getAttachment(attachmentUid: uid);
          },
        );

        await _runStep(
          failures: failures,
          version: version,
          step: 'attachment_delete',
          endpointHint: _endpointHint(
            version: version,
            step: 'attachment_delete',
          ),
          action: () async {
            await withoutMemoLoginDispatchGate(
              () => api.deleteAttachment(attachmentName: attachmentName),
            );
            createdAttachmentName = null;
          },
        );

        await _runStep(
          failures: failures,
          version: version,
          step: 'explore',
          endpointHint: _endpointHint(version: version, step: 'explore'),
          action: () async {
            await api.listExploreMemos(pageSize: 1, state: 'NORMAL');
          },
        );
      }
      if (!plainTextOnly && !deferCleanup) await deleteProbeMemo(memoUid);
    } on _ProbeStop {
      // Stop at first failed required step.
    } finally {
      if (plainTextOnly) {
        // The text-only probe needs no sync or attachment checks. Always delete
        // its own memo before handing control back to the login flow.
        final memoUid = _normalizeDeferredValue(createdMemoUid);
        if (memoUid != null) {
          try {
            await deleteProbeMemo(memoUid);
          } on _ProbeStop {
            // The delete failure is already in the report.
          }
        } else if (createOutcomeUnknown) {
          try {
            await withoutMemoLoginDispatchGate(
              () => api.deleteProbeMemo(memoUid: memoId),
            );
            // The memo was under the requested id after all.
            strayMemoName = null;
          } catch (error) {
            // Not found: the server stored nothing.
            if (!(error is DioException && error.response?.statusCode == 404)) {
              failures.add(
                _failureFromError(
                  version: version,
                  step: 'delete_memo',
                  endpointHint: _endpointHint(
                    version: version,
                    step: 'delete_memo',
                  ),
                  error: error,
                ),
              );
            }
          }
        }
        final stray = strayMemoName;
        if (stray != null) {
          // Outside the probe prefix: never deleted from here, only named.
          final shown = stray.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ');
          failures.add(
            MemoApiProbeFailure(
              version: version,
              step: 'delete_memo',
              endpoint: _endpointHint(version: version, step: 'delete_memo'),
              statusCode: null,
              reason:
                  'The server stored the probe memo as '
                  '"${shown.length > 120 ? shown.substring(0, 120) : shown}" '
                  'instead of the requested id. It was not deleted and may '
                  'remain on the server as a private memo.',
            ),
          );
        }
      } else if (deferCleanup) {
        deferredCleanup = MemoApiProbeDeferredCleanup(
          memoUid: _normalizeDeferredValue(createdMemoUid),
          attachmentName: _normalizeDeferredValue(createdAttachmentName),
        );
      } else {
        if (createdAttachmentName != null &&
            createdAttachmentName!.isNotEmpty) {
          try {
            await withoutMemoLoginDispatchGate(
              () =>
                  api.deleteAttachment(attachmentName: createdAttachmentName!),
            );
          } catch (_) {}
        }
        if (createdMemoUid != null && createdMemoUid!.isNotEmpty) {
          try {
            await withoutMemoLoginDispatchGate(
              () => api.deleteMemo(
                memoUid: createdMemoUid!,
                force: forceDeleteMemo,
              ),
            );
          } catch (_) {}
        }
      }
    }

    return MemoApiVersionProbeReport(
      version: version,
      passed: failures.isEmpty,
      failures: failures,
      deferredCleanup: deferredCleanup,
    );
  }

  /// The server answered with a 4xx status that says it stored nothing.
  /// 408, 409 and 429 can follow a stored memo (a timeout, a repeated
  /// request, a limiter behind the write), so they are not definite.
  bool _isDefiniteRefusal(Object error) {
    if (error is! DioException) return false;
    final status = error.response?.statusCode;
    return status != null &&
        status >= 400 &&
        status < 500 &&
        status != 408 &&
        status != 409 &&
        status != 429;
  }

  Future<void> _runStep({
    required List<MemoApiProbeFailure> failures,
    required MemoApiVersion version,
    required String step,
    required String endpointHint,
    required Future<void> Function() action,
  }) async {
    try {
      await action();
    } catch (error) {
      failures.add(
        _failureFromError(
          version: version,
          step: step,
          endpointHint: endpointHint,
          error: error,
        ),
      );
      throw const _ProbeStop();
    }
  }

  MemoApiProbeFailure _failureFromError({
    required MemoApiVersion version,
    required String step,
    required String endpointHint,
    required Object error,
  }) {
    if (error is DioException) {
      final path = error.requestOptions.path.trim();
      final endpoint = path.isEmpty ? endpointHint : path;
      final statusCode = error.response?.statusCode;
      final reason = _readDioReason(error);
      return MemoApiProbeFailure(
        version: version,
        step: step,
        endpoint: endpoint,
        statusCode: statusCode,
        reason: reason,
      );
    }

    return MemoApiProbeFailure(
      version: version,
      step: step,
      endpoint: endpointHint,
      statusCode: null,
      reason: error.toString(),
    );
  }

  String _readDioReason(DioException error) {
    final data = error.response?.data;
    if (data is Map) {
      final message = data['message'] ?? data['error'] ?? data['detail'];
      if (message is String && message.trim().isNotEmpty) {
        return message.trim();
      }
    }
    if (data is String && data.trim().isNotEmpty) {
      return data.trim();
    }
    final message = (error.message ?? '').trim();
    if (message.isNotEmpty) return message;
    return error.type.name;
  }

  String _endpointHint({
    required MemoApiVersion version,
    required String step,
  }) {
    if (version.isCalendarTextPilot) {
      // 26.x serves the unversioned prefix (upstream-facts.md §5).
      return switch (step) {
        'current_user' => 'api/auth/me',
        'list_memos_normal' ||
        'list_memos_archived' ||
        'create_memo' => 'api/memos',
        'read_memo' || 'delete_memo' => 'api/memos/{uid}',
        _ => 'api',
      };
    }
    switch (step) {
      case 'current_user':
        return switch (version) {
          MemoApiVersion.v021 => 'api/v2/auth/status',
          MemoApiVersion.v022 ||
          MemoApiVersion.v023 ||
          MemoApiVersion.v024 => 'api/v1/auth/status',
          MemoApiVersion.v025 => 'api/v1/auth/sessions/current',
          MemoApiVersion.v026 ||
          MemoApiVersion.v027 ||
          MemoApiVersion.v028 ||
          MemoApiVersion.v029 ||
          MemoApiVersion.v030 ||
          MemoApiVersion.v031 => 'api/v1/auth/me',
          MemoApiVersion.v2610 || MemoApiVersion.v26113 => '',
        };
      case 'list_memos_normal':
      case 'list_memos_archived':
      case 'create_memo':
        return version == MemoApiVersion.v021 ? 'api/v1/memo' : 'api/v1/memos';
      case 'update_memo':
      case 'archive_memo':
      case 'read_memo':
      case 'delete_memo':
        return version == MemoApiVersion.v021
            ? 'api/v1/memo/{id}'
            : 'api/v1/memos/{uid}';
      case 'attachment_upload':
        return switch (version) {
          MemoApiVersion.v021 => 'api/v1/resource',
          MemoApiVersion.v022 ||
          MemoApiVersion.v023 ||
          MemoApiVersion.v024 => 'api/v1/resources',
          MemoApiVersion.v025 ||
          MemoApiVersion.v026 ||
          MemoApiVersion.v027 ||
          MemoApiVersion.v028 ||
          MemoApiVersion.v029 ||
          MemoApiVersion.v030 ||
          MemoApiVersion.v031 => 'api/v1/attachments',
          MemoApiVersion.v2610 || MemoApiVersion.v26113 => '',
        };
      case 'attachment_bind':
      case 'attachment_list':
        return switch (version) {
          MemoApiVersion.v021 => 'api/v1/memo/{id}',
          MemoApiVersion.v022 ||
          MemoApiVersion.v023 ||
          MemoApiVersion.v024 => 'api/v1/memos/{uid}/resources',
          MemoApiVersion.v025 ||
          MemoApiVersion.v026 ||
          MemoApiVersion.v027 ||
          MemoApiVersion.v028 ||
          MemoApiVersion.v029 ||
          MemoApiVersion.v030 ||
          MemoApiVersion.v031 => 'api/v1/memos/{uid}/attachments',
          MemoApiVersion.v2610 || MemoApiVersion.v26113 => '',
        };
      case 'attachment_get':
      case 'attachment_delete':
        return switch (version) {
          MemoApiVersion.v021 => 'api/v1/resource/{id}',
          MemoApiVersion.v022 ||
          MemoApiVersion.v023 ||
          MemoApiVersion.v024 => 'api/v1/resources/{uid}',
          MemoApiVersion.v025 ||
          MemoApiVersion.v026 ||
          MemoApiVersion.v027 ||
          MemoApiVersion.v028 ||
          MemoApiVersion.v029 ||
          MemoApiVersion.v030 ||
          MemoApiVersion.v031 => 'api/v1/attachments/{uid}',
          MemoApiVersion.v2610 || MemoApiVersion.v26113 => '',
        };
      case 'explore':
        return version == MemoApiVersion.v021
            ? 'api/v1/memo/all'
            : 'api/v1/memos';
      default:
        return 'api/v1';
    }
  }

  bool _supportsForceDeleteMemo(MemoApiVersion version) {
    return switch (version) {
      MemoApiVersion.v025 ||
      MemoApiVersion.v026 ||
      MemoApiVersion.v027 ||
      MemoApiVersion.v028 ||
      MemoApiVersion.v029 ||
      MemoApiVersion.v030 ||
      MemoApiVersion.v031 => true,
      MemoApiVersion.v2610 || MemoApiVersion.v26113 => false,
      MemoApiVersion.v021 ||
      MemoApiVersion.v022 ||
      MemoApiVersion.v023 ||
      MemoApiVersion.v024 => false,
    };
  }

  String? _normalizeDeferredValue(String? raw) {
    final value = (raw ?? '').trim();
    return value.isEmpty ? null : value;
  }

  String _attachmentUidFromName(String name) {
    final trimmed = name.trim();
    if (trimmed.startsWith('attachments/')) {
      return trimmed.substring('attachments/'.length);
    }
    if (trimmed.startsWith('resources/')) {
      return trimmed.substring('resources/'.length);
    }
    return trimmed;
  }

  static const List<int> _probeFileBytes = <int>[
    0x4D,
    0x65,
    0x6D,
    0x6F,
    0x46,
    0x6C,
    0x6F,
    0x77,
    0x20,
    0x41,
    0x50,
    0x49,
    0x20,
    0x70,
    0x72,
    0x6F,
    0x62,
    0x65,
    0x2E,
  ];
}

class _ProbeStop implements Exception {
  const _ProbeStop();
}
