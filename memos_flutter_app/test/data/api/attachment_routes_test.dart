import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memos_api.dart';
import 'package:memos_flutter_app/data/models/server_setting.dart';

import 'support/fake_memos_rest_server.dart';

Map<String, Object?> _attachment(String uid) => {
  'name': 'attachments/$uid',
  'filename': '$uid.txt',
  'type': 'text/plain',
  'size': '3',
};

/// Attachment routes as each release serves them: the same shapes under
/// `/api/v1` (0.30, 0.31) and `/api` (26.x). Limits: 0.30 / 0.31 expose
/// `upload_size_limit_mb` in the STORAGE setting; 26.x expose the limits in
/// effect for one user at `users/{user}/usage`.
class _AttachmentServer {
  _AttachmentServer(this.reported);

  final String reported;
  late final FakeMemosRestServer server;
  Object? usage = <String, Object?>{
    'name': 'users/demo/usage',
    'memoCount': '12',
    'storageBytes': '2048',
    'limits': {
      'memoCount': '1000',
      'memoContentBytes': '8192',
      'storageBytes': '1073741824',
      'uploadBytes': '1048576',
    },
    'limitIndex': 1,
  };

  static Future<_AttachmentServer> start(String reported) async {
    final fake = _AttachmentServer(reported);
    fake.server = await FakeMemosRestServer.start(reported, fake._handle);
    return fake;
  }

  Object? _handle(RecordedRequest request) {
    final route = request.route!;
    if (route == 'auth/me') {
      return {
        'user': {'name': 'users/demo', 'username': 'demo'},
      };
    }
    if (route == 'users/demo/usage' && server.isCalendar) return usage;
    if (route == 'instance/settings/STORAGE' && !server.isCalendar) {
      return {
        'name': 'instance/settings/STORAGE',
        'storageSetting': {'uploadSizeLimitMb': '32'},
      };
    }
    if (route == 'attachments' && request.method == 'POST') {
      return _attachment(request.query['attachmentId']!);
    }
    if (route.startsWith('attachments/')) {
      return request.method == 'DELETE'
          ? <String, Object?>{}
          : _attachment(route.substring('attachments/'.length));
    }
    if (route == 'memos/one/attachments') {
      return request.method == 'GET'
          ? {
              'attachments': [_attachment('file-1'), _attachment('file-2')],
            }
          : <String, Object?>{};
    }
    return null;
  }
}

void main() {
  for (final reported in kFixtureServerVersions) {
    group('$reported attachments', () {
      late _AttachmentServer fake;
      late FakeMemosRestServer server;
      late MemosApi api;
      setUp(() async {
        fake = await _AttachmentServer.start(reported);
        server = fake.server;
        api = server.api(writes: const MemosPilotWrites(attachments: true));
        addTearDown(server.close);
      });

      test('uploads a small file inline', () async {
        final attachment = await api.createAttachment(
          attachmentId: 'file-1',
          filename: 'file-1.txt',
          mimeType: 'text/plain',
          bytes: const [1, 2, 3],
          memoUid: 'one',
        );

        expect(attachment.name, 'attachments/file-1');
        expect(attachment.size, 3);
        final request = server.requests.single;
        expect(request.line, 'POST ${server.prefix}/attachments');
        expect(request.query, {'attachmentId': 'file-1'});
        expect(request.jsonBody, {
          'filename': 'file-1.txt',
          'type': 'text/plain',
          'content': base64Encode(const [1, 2, 3]),
          'memo': 'memos/one',
        });
        expect(server.goneRequests, isEmpty);
      });

      test('reads one attachment and the attachments of a memo', () async {
        final one = await api.getAttachment(attachmentUid: 'file-1');
        final listed = await api.listMemoAttachments(memoUid: 'one');

        expect(one.filename, 'file-1.txt');
        expect(listed.map((a) => a.name), [
          'attachments/file-1',
          'attachments/file-2',
        ]);
        expect(server.lines, [
          'GET ${server.prefix}/attachments/file-1',
          'GET ${server.prefix}/memos/one/attachments',
        ]);
      });

      test('binds the full attachment list of a memo', () async {
        await api.setMemoAttachments(
          memoUid: 'one',
          attachmentNames: const ['attachments/file-2', 'attachments/file-1'],
        );
        await api.setMemoAttachments(memoUid: 'one', attachmentNames: const []);

        expect(server.lines, [
          'PATCH ${server.prefix}/memos/one/attachments',
          'PATCH ${server.prefix}/memos/one/attachments',
        ]);
        expect(server.requests.first.query, isEmpty);
        expect(server.requests.first.jsonBody, {
          'name': 'memos/one',
          'attachments': [
            {'name': 'attachments/file-2'},
            {'name': 'attachments/file-1'},
          ],
        });
        expect(server.requests.last.jsonBody, {
          'name': 'memos/one',
          'attachments': <Object?>[],
        });
      });

      test('deletes an attachment', () async {
        await api.deleteAttachment(attachmentName: 'attachments/file-1');

        final request = server.requests.single;
        expect(request.line, 'DELETE ${server.prefix}/attachments/file-1');
        expect(request.rawBody, isEmpty);
        expect(server.goneRequests, isEmpty);
      });

      test('reads the upload size limit from the place this release '
          'keeps it', () async {
        final limit = await api.getAttachmentUploadSizeLimit();

        expect(limit.isKnown, isTrue);
        expect(limit.isUnlimited, isFalse);
        if (server.isCalendar) {
          expect(limit.bytes, 1048576);
          expect(limit.source, AttachmentUploadSizeLimitSource.userUsageLimits);
          expect(server.lines, [
            'GET /api/auth/me',
            'GET /api/users/demo/usage',
          ]);
        } else {
          expect(limit.bytes, 32 * 1024 * 1024);
          expect(
            limit.source,
            AttachmentUploadSizeLimitSource.instanceStorageSetting,
          );
          expect(server.lines, ['GET /api/v1/instance/settings/STORAGE']);
        }
        expect(server.goneRequests, isEmpty);
      });
    });
  }

  for (final reported in kCalendarFixtureServerVersions) {
    group('$reported usage limits', () {
      late _AttachmentServer fake;
      late FakeMemosRestServer server;
      setUp(() async {
        fake = await _AttachmentServer.start(reported);
        server = fake.server;
        addTearDown(server.close);
      });

      test('reads the usage and the limits in effect for the user', () async {
        final usage = await server.api().getUserUsage(userName: 'users/demo');

        expect(usage.memoCount, 12);
        expect(usage.storageBytes, 2048);
        expect(usage.limits.memoCount, 1000);
        expect(usage.limits.memoContentBytes, 8192);
        expect(usage.limits.storageBytes, 1073741824);
        expect(usage.limits.uploadBytes, 1048576);
        expect(server.lines, ['GET /api/users/demo/usage']);
        expect(server.requests.single.query, isEmpty);
      });

      for (final (label, limits) in <(String, Object?)>[
        ('unset', <String, Object?>{}),
        ('zero', {'uploadBytes': '0', 'storageBytes': 0}),
        ('missing', null),
      ]) {
        test('an $label upload limit means unlimited', () async {
          fake.usage = {
            'name': 'users/demo/usage',
            'memoCount': '1',
            'storageBytes': '0',
            if (limits != null) 'limits': limits,
          };
          final api = server.api();

          final usage = await api.getUserUsage(userName: 'users/demo');
          final limit = await api.getAttachmentUploadSizeLimit();

          expect(usage.limits.uploadBytes, isNull);
          expect(usage.limits.storageBytes, isNull);
          expect(limit.isUnlimited, isTrue);
          expect(limit.isKnown, isFalse);
          expect(limit.isUnknown, isFalse);
          expect(limit.bytes, isNull);
          expect(limit.unknownReason, isNull);
          expect(limit.source, AttachmentUploadSizeLimitSource.userUsageLimits);
        });
      }

      for (final (status, reason) in [
        (
          HttpStatus.forbidden,
          AttachmentUploadSizeLimitUnknownReason.permissionDenied,
        ),
        (
          HttpStatus.notFound,
          AttachmentUploadSizeLimitUnknownReason.endpointUnavailable,
        ),
        (
          HttpStatus.internalServerError,
          AttachmentUploadSizeLimitUnknownReason.requestFailed,
        ),
      ]) {
        test(
          'a $status answer leaves the limit unknown, not unlimited',
          () async {
            fake.usage = FakeReply({
              'code': 2,
              'message': 'no',
            }, status: status);

            final limit = await server.api().getAttachmentUploadSizeLimit();

            expect(limit.isUnknown, isTrue);
            expect(limit.isUnlimited, isFalse);
            expect(limit.unknownReason, reason);
          },
        );
      }

      test('an answer that is not a usage object leaves the limit '
          'unknown', () async {
        fake.usage = [1, 2, 3];

        final limit = await server.api().getAttachmentUploadSizeLimit();

        expect(limit.isUnknown, isTrue);
        expect(
          limit.unknownReason,
          AttachmentUploadSizeLimitUnknownReason.invalidResponse,
        );
      });

      test('does not ask the removed instance settings routes', () async {
        final api = server.api();

        final settings = await api.getServerSettings();
        final memoLimit = await api.updateServerMemoContentLimitBytes(4096);
        final uploadLimit = await api.updateServerAttachmentUploadLimitMiB(8);

        for (final value in [
          settings.memoContentLimitBytes,
          settings.attachmentUploadLimitMiB,
          memoLimit,
          uploadLimit,
        ]) {
          expect(value.supported, isFalse);
          expect(
            value.unavailableReason,
            ServerSettingUnavailableReason.unsupportedVersion,
          );
        }
        expect(server.requests, isEmpty);
      });

      test('refuses attachment writes while the pilot gate is '
          'shut', () async {
        final api = server.api(writes: const MemosPilotWrites());

        await expectLater(
          api.createAttachment(
            attachmentId: 'file-1',
            filename: 'file-1.txt',
            mimeType: 'text/plain',
            bytes: const [1],
          ),
          throwsUnsupportedError,
        );
        await expectLater(
          api.setMemoAttachments(memoUid: 'one', attachmentNames: const []),
          throwsUnsupportedError,
        );
        await expectLater(
          api.deleteAttachment(attachmentName: 'attachments/file-1'),
          throwsUnsupportedError,
        );
        expect(server.requests, isEmpty);
      });
    });
  }

  for (final reported in ['0.30.0', '0.31.0']) {
    test('$reported has no per-user usage', () async {
      final fake = await _AttachmentServer.start(reported);
      addTearDown(fake.server.close);

      await expectLater(
        fake.server.api().getUserUsage(userName: 'users/demo'),
        throwsUnsupportedError,
      );
      expect(fake.server.requests, isEmpty);
    });
  }
}
