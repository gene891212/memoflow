import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memos_api.dart';

import 'support/fake_memos_rest_server.dart';

const _uploadFamilies = <String>[
  '0.31.0',
  '26.10.0',
  '26.11.1',
  '26.11.2',
  '26.11.3',
];

class _Session {
  _Session(this.totalSize, this.metadata, this.uid);

  final int totalSize;
  final Map<String, dynamic> metadata;
  final String uid;
  final bytes = <int>[];
  List<int>? lastChunk;
  bool complete = false;
}

FakeReply _status(int code, String message, int httpStatus) =>
    FakeReply({'code': code, 'message': message}, status: httpStatus);

/// `attachments:upload` as upstream `attachment_upload.go` and
/// `upload_session.go` implement it (identical in v0.31.0 and 26.11.3): at
/// most [maxChunkSize] data bytes in one call, at most 4 MiB in one request.
class _UploadServer {
  _UploadServer(this.reported, this.maxChunkSize);

  static const requestLimit = 4 << 20;

  final String reported;
  final int maxChunkSize;
  late final FakeMemosRestServer server;
  final sessions = <String, _Session>{};

  /// Numbers (1-based) of the upload calls whose answer never arrives.
  final lostResponses = <int>{};

  /// Refuses the next start as an exceeded storage quota.
  bool quotaExceeded = false;
  var _calls = 0;

  static Future<_UploadServer> start(
    String reported, {
    int maxChunkSize = 4,
  }) async {
    final fake = _UploadServer(reported, maxChunkSize);
    fake.server = await FakeMemosRestServer.start(reported, fake._handle);
    return fake;
  }

  String get path => '${server.prefix}/attachments:upload';

  Object? _handle(RecordedRequest request) {
    if (request.route != 'attachments:upload' || request.method != 'POST') {
      return null;
    }
    _calls++;
    if (request.rawBody.length > requestLimit) {
      return _status(8, 'request too large', HttpStatus.tooManyRequests);
    }
    final body = request.jsonBody;
    final data = base64Decode((body['data'] as String?) ?? '');
    if (data.length > maxChunkSize) {
      return _status(
        8,
        'upload chunk exceeds the limit',
        HttpStatus.tooManyRequests,
      );
    }
    final offset = int.parse('${body['writeOffset'] ?? 0}');
    final finish = body['finishWrite'] == true;
    final String id;
    final _Session session;
    if (body['spec'] is Map) {
      final spec = (body['spec'] as Map).cast<String, dynamic>();
      if (spec['attachment'] is! Map) {
        return _status(3, 'spec.attachment is required', 400);
      }
      if (offset != 0) {
        return _status(11, 'write_offset must be 0 for a new upload', 400);
      }
      final total = int.parse('${spec['totalSize'] ?? 0}');
      if (data.length > total) {
        return _status(3, 'data exceeds total_size', 400);
      }
      if (quotaExceeded) {
        return _status(8, 'storage quota exceeded', HttpStatus.tooManyRequests);
      }
      id = 'upload-${sessions.length + 1}';
      session = sessions[id] = _Session(
        total,
        (spec['attachment'] as Map).cast<String, dynamic>(),
        (spec['attachmentId'] as String?) ?? 'generated',
      );
    } else if (body['uploadId'] is String) {
      id = body['uploadId'] as String;
      final known = sessions[id];
      if (known == null) {
        return _status(5, 'upload not found or expired', HttpStatus.notFound);
      }
      session = known;
    } else {
      return _status(3, 'spec or upload_id is required', 400);
    }

    final last = session.lastChunk;
    if (data.isEmpty) {
      if (finish && offset != session.bytes.length) {
        return _status(11, 'write_offset must equal committed_size', 400);
      }
    } else if (last != null &&
        offset + data.length == session.bytes.length &&
        _sameBytes(last, data)) {
      // A lost response retried: accepted without appending twice.
    } else if (session.complete) {
      return _status(9, 'upload is already complete', 400);
    } else if (offset != session.bytes.length) {
      return _status(11, 'write_offset must equal committed_size', 400);
    } else if (data.length > session.totalSize - session.bytes.length) {
      return _status(3, 'data exceeds total_size', 400);
    } else {
      session.bytes.addAll(data);
      session.lastChunk = data;
    }
    if (!session.complete && finish) {
      if (session.bytes.length != session.totalSize) {
        return _status(9, 'upload is incomplete', 400);
      }
      session.complete = true;
    }
    if (lostResponses.remove(_calls)) return const FakeReply.dropConnection();
    return {
      'uploadId': id,
      'committedSize': '${session.bytes.length}',
      'maxChunkSize': maxChunkSize,
      if (session.complete)
        'attachment': {
          'name': 'attachments/${session.uid}',
          'filename': session.metadata['filename'],
          'type': session.metadata['type'],
          'size': '${session.totalSize}',
        },
    };
  }

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

List<int> _file(int length) => [for (var i = 0; i < length; i++) i % 251];

Future<List<int>> Function(int, int) _reader(List<int> file) =>
    (offset, length) async => file.sublist(offset, offset + length);

void main() {
  for (final reported in _uploadFamilies) {
    group('$reported chunked upload', () {
      late _UploadServer fake;
      late FakeMemosRestServer server;
      late MemosApi api;
      setUp(() async {
        fake = await _UploadServer.start(reported);
        server = fake.server;
        api = server.api(writes: const MemosPilotWrites(chunkedUpload: true));
        addTearDown(server.close);
      });

      test(
        'sends the file in chunks no larger than the server allows',
        () async {
          final file = _file(10);
          final progress = <String>[];
          final started = <String>[];

          final attachment = await api.uploadAttachmentChunked(
            attachmentId: 'file-1',
            filename: 'a.bin',
            mimeType: 'application/octet-stream',
            totalSize: file.length,
            readChunk: _reader(file),
            memoUid: 'one',
            onUploadStarted: started.add,
            onSendProgress: (sent, total) => progress.add('$sent/$total'),
          );

          expect(api.supportsChunkedAttachmentUpload, isTrue);
          expect(attachment.name, 'attachments/file-1');
          expect(attachment.size, 10);
          expect(fake.sessions['upload-1']!.bytes, file);
          expect(started, ['upload-1']);
          expect(progress, ['4/10', '8/10', '10/10']);
          expect(server.lines, List.filled(4, 'POST ${fake.path}'));
          expect(server.requests.every((r) => r.query.isEmpty), isTrue);
          expect(server.requests.first.jsonBody, {
            'spec': {
              'attachment': {
                'filename': 'a.bin',
                'type': 'application/octet-stream',
                'memo': 'memos/one',
              },
              'attachmentId': 'file-1',
              'totalSize': 10,
            },
            'writeOffset': 0,
          });
          expect(
            [for (final r in server.requests.skip(1)) r.jsonBody],
            [
              {
                'uploadId': 'upload-1',
                'writeOffset': 0,
                'data': base64Encode(file.sublist(0, 4)),
              },
              {
                'uploadId': 'upload-1',
                'writeOffset': 4,
                'data': base64Encode(file.sublist(4, 8)),
              },
              {
                'uploadId': 'upload-1',
                'writeOffset': 8,
                'data': base64Encode(file.sublist(8, 10)),
                'finishWrite': true,
              },
            ],
          );
          expect(server.goneRequests, isEmpty);
        },
      );

      test('creates an empty file in one call', () async {
        final attachment = await api.uploadAttachmentChunked(
          attachmentId: 'empty',
          filename: 'empty.txt',
          mimeType: 'text/plain',
          totalSize: 0,
          readChunk: (_, _) async => fail('nothing to read'),
        );

        expect(attachment.name, 'attachments/empty');
        expect(server.requests.single.jsonBody, {
          'spec': {
            'attachment': {'filename': 'empty.txt', 'type': 'text/plain'},
            'attachmentId': 'empty',
            'totalSize': 0,
          },
          'writeOffset': 0,
          'finishWrite': true,
        });
      });

      test('resends a chunk whose answer was lost without writing it '
          'twice', () async {
        final file = _file(10);
        // Call 1 starts the upload; calls 2 and 4 are chunks.
        fake.lostResponses.addAll({2, 4});

        final attachment = await api.uploadAttachmentChunked(
          attachmentId: 'file-1',
          filename: 'a.bin',
          mimeType: 'application/octet-stream',
          totalSize: file.length,
          readChunk: _reader(file),
        );

        expect(attachment.size, 10);
        expect(fake.sessions['upload-1']!.bytes, file);
        expect(
          [for (final r in server.requests.skip(1)) r.jsonBody['writeOffset']],
          [0, 0, 4, 4, 8],
        );
      });

      test('gives up when the same chunk fails twice and can resume '
          'later', () async {
        final file = _file(10);
        fake.lostResponses.addAll({3, 4});
        String? uploadId;

        await expectLater(
          api.uploadAttachmentChunked(
            attachmentId: 'file-1',
            filename: 'a.bin',
            mimeType: 'application/octet-stream',
            totalSize: file.length,
            readChunk: _reader(file),
            onUploadStarted: (id) => uploadId = id,
          ),
          throwsA(isA<DioException>()),
        );
        expect(uploadId, 'upload-1');
        expect(fake.sessions['upload-1']!.bytes, file.sublist(0, 8));
        server.requests.clear();

        final attachment = await api.uploadAttachmentChunked(
          attachmentId: 'file-1',
          filename: 'a.bin',
          mimeType: 'application/octet-stream',
          totalSize: file.length,
          readChunk: _reader(file),
          resumeUploadId: uploadId,
        );

        expect(attachment.name, 'attachments/file-1');
        expect(fake.sessions.keys, ['upload-1']);
        expect(fake.sessions['upload-1']!.bytes, file);
        expect(
          [for (final r in server.requests) r.jsonBody],
          [
            // Asks how far the server got; nothing is written.
            {'uploadId': 'upload-1', 'writeOffset': 0},
            {
              'uploadId': 'upload-1',
              'writeOffset': 8,
              'data': base64Encode(file.sublist(8, 10)),
              'finishWrite': true,
            },
          ],
        );
      });

      test('resuming a finished upload returns its attachment without '
          'sending data', () async {
        final file = _file(6);
        await api.uploadAttachmentChunked(
          attachmentId: 'file-1',
          filename: 'a.bin',
          mimeType: 'application/octet-stream',
          totalSize: file.length,
          readChunk: _reader(file),
        );
        server.requests.clear();

        final attachment = await api.uploadAttachmentChunked(
          attachmentId: 'file-1',
          filename: 'a.bin',
          mimeType: 'application/octet-stream',
          totalSize: file.length,
          readChunk: (_, _) async => fail('nothing to read'),
          resumeUploadId: 'upload-1',
        );

        expect(attachment.name, 'attachments/file-1');
        expect(server.requests.single.jsonBody, {
          'uploadId': 'upload-1',
          'writeOffset': 0,
        });
      });

      test('finishes an upload whose bytes all arrived before the '
          'interruption', () async {
        final file = _file(4);
        fake.sessions['upload-1'] = _Session(4, {
          'filename': 'a.bin',
          'type': 'application/octet-stream',
        }, 'file-1')..bytes.addAll(file);

        final attachment = await api.uploadAttachmentChunked(
          attachmentId: 'file-1',
          filename: 'a.bin',
          mimeType: 'application/octet-stream',
          totalSize: file.length,
          readChunk: (_, _) async => fail('nothing to read'),
          resumeUploadId: 'upload-1',
        );

        expect(attachment.size, 4);
        expect(server.requests.last.jsonBody, {
          'uploadId': 'upload-1',
          'writeOffset': 4,
          'finishWrite': true,
        });
      });

      test('starts over when the server no longer has the upload', () async {
        final file = _file(5);
        final started = <String>[];

        final attachment = await api.uploadAttachmentChunked(
          attachmentId: 'file-1',
          filename: 'a.bin',
          mimeType: 'application/octet-stream',
          totalSize: file.length,
          readChunk: _reader(file),
          resumeUploadId: 'expired',
          onUploadStarted: started.add,
        );

        expect(attachment.size, 5);
        expect(started, ['upload-1']);
        expect(fake.sessions['upload-1']!.bytes, file);
        expect(server.requests.first.jsonBody, {
          'uploadId': 'expired',
          'writeOffset': 0,
        });
        expect(server.requests[1].jsonBody.containsKey('spec'), isTrue);
      });

      test('a resumed upload of a different size is not continued', () async {
        fake.sessions['upload-1'] = _Session(4, {
          'filename': 'a.bin',
          'type': 'application/octet-stream',
        }, 'file-1')..bytes.addAll(_file(8));

        await expectLater(
          api.uploadAttachmentChunked(
            attachmentId: 'file-1',
            filename: 'a.bin',
            mimeType: 'application/octet-stream',
            totalSize: 6,
            readChunk: _reader(_file(6)),
            resumeUploadId: 'upload-1',
          ),
          throwsStateError,
        );

        expect(server.requests, hasLength(1));
      });

      test('an upload id that belongs to another attachment is not '
          'returned as this one', () async {
        fake.sessions['upload-1'] = _Session(4, {
          'filename': 'other.bin',
          'type': 'application/octet-stream',
        }, 'other-file')..bytes.addAll(_file(4));

        await expectLater(
          api.uploadAttachmentChunked(
            attachmentId: 'file-1',
            filename: 'a.bin',
            mimeType: 'application/octet-stream',
            totalSize: 4,
            readChunk: _reader(_file(4)),
            resumeUploadId: 'upload-1',
          ),
          throwsStateError,
        );
      });

      test('stops before sending when the file is shorter than '
          'announced', () async {
        await expectLater(
          api.uploadAttachmentChunked(
            attachmentId: 'file-1',
            filename: 'a.bin',
            mimeType: 'application/octet-stream',
            totalSize: 10,
            readChunk: (offset, length) async => _file(length - 1),
          ),
          throwsStateError,
        );

        expect(server.requests, hasLength(1));
        expect(fake.sessions['upload-1']!.bytes, isEmpty);
      });

      test('a refused start reaches the caller and nothing else is '
          'sent', () async {
        fake.quotaExceeded = true;

        await expectLater(
          api.uploadAttachmentChunked(
            attachmentId: 'file-1',
            filename: 'a.bin',
            mimeType: 'application/octet-stream',
            totalSize: 10,
            readChunk: _reader(_file(10)),
          ),
          throwsA(
            isA<DioException>().having(
              (error) => error.response?.statusCode,
              'status',
              HttpStatus.tooManyRequests,
            ),
          ),
        );

        expect(server.requests, hasLength(1));
      });
    });
  }

  test('26.11.3 keeps every request of a 5 MiB file within 2 MiB of data '
      'and 4 MiB in all', () async {
    final fake = await _UploadServer.start('26.11.3', maxChunkSize: 2 << 20);
    addTearDown(fake.server.close);
    final api = fake.server.api(
      writes: const MemosPilotWrites(chunkedUpload: true),
    );
    final file = _file(5 << 20);

    final attachment = await api.uploadAttachmentChunked(
      attachmentId: 'big',
      filename: 'big.bin',
      mimeType: 'application/octet-stream',
      totalSize: file.length,
      readChunk: _reader(file),
    );

    expect(attachment.size, 5 << 20);
    expect(fake.sessions['upload-1']!.bytes, file);
    expect(
      [for (final r in fake.server.requests.skip(1)) r.jsonBody['writeOffset']],
      [0, 2 << 20, 4 << 20],
    );
    expect(
      fake.server.requests.every(
        (r) => r.rawBody.length <= _UploadServer.requestLimit,
      ),
      isTrue,
    );
  });

  test('a server that reports no chunk size gets 2 MiB chunks', () async {
    final fake = await _UploadServer.start('0.31.0', maxChunkSize: 0);
    addTearDown(fake.server.close);
    expect(MemosApi.defaultAttachmentUploadChunkBytes, 2 << 20);
    // The fake refuses any data when it reports 0, so only the size of the
    // first chunk request is observed.
    await expectLater(
      fake.server
          .api(writes: const MemosPilotWrites(chunkedUpload: true))
          .uploadAttachmentChunked(
            attachmentId: 'big',
            filename: 'big.bin',
            mimeType: 'application/octet-stream',
            totalSize: 3 << 20,
            readChunk: _reader(_file(3 << 20)),
          ),
      throwsA(isA<DioException>()),
    );
    final chunk = fake.server.requests[1].jsonBody['data'] as String;
    expect(base64Decode(chunk), hasLength(2 << 20));
  });

  test('0.30.0 has no chunked upload', () async {
    final fake = await _UploadServer.start('0.30.0');
    addTearDown(fake.server.close);
    final api = fake.server.api();

    expect(api.supportsChunkedAttachmentUpload, isFalse);
    await expectLater(
      api.uploadAttachmentChunked(
        attachmentId: 'file-1',
        filename: 'a.bin',
        mimeType: 'application/octet-stream',
        totalSize: 4,
        readChunk: _reader(_file(4)),
      ),
      throwsUnsupportedError,
    );
    expect(fake.server.requests, isEmpty);
  });

  for (final reported in kCalendarFixtureServerVersions) {
    test('$reported refuses a chunked upload while the pilot gate is '
        'shut', () async {
      final fake = await _UploadServer.start(reported);
      addTearDown(fake.server.close);

      await expectLater(
        fake.server
            .api(writes: const MemosPilotWrites())
            .uploadAttachmentChunked(
              attachmentId: 'file-1',
              filename: 'a.bin',
              mimeType: 'application/octet-stream',
              totalSize: 4,
              readChunk: _reader(_file(4)),
            ),
        throwsUnsupportedError,
      );
      expect(fake.server.requests, isEmpty);
    });
  }
}
