part of 'remote_sync_unacknowledged_intents_test.dart';

/// The tasks of a memo leave the last word on "synced" to each other: an edit
/// that queued uploads leaves it to the last upload, and an upload leaves it
/// to an edit that is still queued. Whatever order they finish in, once all
/// of them went through the memo is synced, carries no error and follows the
/// server again, and no queued edit waits for an upload that is gone.

/// Where the pin is written apart from the memo and a refusal is not an
/// error of the memo write.
final _pinRefusedQuietly = _pinApart.take(2).toList(growable: false);

extension on _Fixture {
  /// One save in the editor: the body, the pin and new files to upload.
  ///
  /// With [alsoDeleting], an attachment of the memo is removed in the same
  /// save; its delete is queued before the uploads, or after them with
  /// [deleteLast].
  Future<void> saveWithUploads(
    TestSupport support,
    String content, {
    bool? pinned,
    List<String> uploads = const ['a.bin'],
    String mimeType = 'application/octet-stream',
    Attachment? alsoDeleting,
    bool deleteLast = false,
  }) async {
    final draft = await local('note');
    final files = [
      for (final name in uploads) await _Fixture.file(support, name),
    ];
    await service.saveEditedMemo(
      existing: draft,
      uid: 'note',
      content: content,
      visibility: draft.visibility,
      pinned: pinned ?? draft.pinned,
      state: draft.state,
      createTime: draft.createTime,
      now: DateTime.utc(2026, 11),
      tags: const [],
      attachments: [
        for (final attachment in draft.attachments)
          if (attachment.name != alsoDeleting?.name) attachment.toJson(),
        for (final (index, name) in uploads.indexed)
          {
            'name': 'attachments/$name',
            'filename': name,
            'type': mimeType,
            'size': 3,
            'externalLink': Uri.file(files[index].path).toString(),
          },
      ],
      location: draft.location,
      locationChanged: false,
      relationCount: draft.relationCount,
      hasPrimaryChanges: content != draft.content,
      attachmentsToDelete: [
        if (alsoDeleting != null && !deleteLast) alsoDeleting,
      ],
      includeRelations: false,
      relations: const [],
      shouldSyncAttachments: true,
      hasPendingAttachments: true,
      pendingAttachments: const [],
    );
    // What the save queues for each new file once it is staged.
    for (final (index, name) in uploads.indexed) {
      await db.enqueueOutbox(
        type: 'upload_attachment',
        payload: {
          'uid': name,
          'memo_uid': 'note',
          'file_path': files[index].path,
          'filename': name,
          'mime_type': mimeType,
          'file_size': 3,
        },
      );
    }
    if (alsoDeleting != null && deleteLast) {
      await db.enqueueOutbox(
        type: 'delete_attachment',
        payload: {'attachment_name': alsoDeleting.name, 'memo_uid': 'note'},
      );
    }
  }

  /// The attachment names of each list the server was told to attach to
  /// the memo.
  List<List<String>> get listsBound => [
    for (final write in writes)
      if (write.method == 'PATCH' &&
          (write.path.endsWith('/attachments') ||
              write.path.endsWith('/resources')))
        [
          for (final item
              in ((write.body as Map)['attachments'] ??
                      (write.body as Map)['resources'])
                  as List)
            (item as Map)['name'] as String,
        ],
  ];

  /// What the user does to give up the upload of [name] in the sync queue.
  Future<void> removeUploadOf(String name) async {
    final row = (await uploads()).singleWhere(
      (row) => _payloadOf(row)['uid'] == name,
    );
    await service.deleteSyncQueueItem(
      outboxId: row['id'] as int,
      memoUid: 'note',
      attachmentUid: name,
    );
  }

  /// Every request that changes something on the server.
  List<_Write> get changesSent => [
    for (final write in writes)
      if (!write.path.contains('/auth/')) write,
  ];

  Future<List<Map<String, dynamic>>> updates() async => [
    for (final row in await rows())
      if (row['type'] == 'update_memo') row,
  ];

  Future<List<Map<String, dynamic>>> uploads() async => [
    for (final row in await rows())
      if (row['type'] == 'upload_attachment') row,
  ];

  /// Nothing of 'note' is queued but records kept for review: the memo is
  /// synced and shows no error of a task that is gone.
  Future<void> expectSettled() async {
    expect(
      await db.hasPendingOutboxTaskForMemo('note', includeReviewOnly: false),
      isFalse,
      reason: 'still queued: ${await rows()}',
    );
    expect(await localField('sync_state'), 0);
    expect(await localField('last_error'), isNull);
  }

  /// No queued edit leaves "synced" to an upload when none is queued.
  Future<void> expectNoEditWaitsForAnUploadThatIsGone() async {
    if ((await uploads()).isNotEmpty) return;
    for (final row in await updates()) {
      expect(
        _payloadOf(row),
        isNot(contains(UpdateMemoOutboxPayload.hasPendingAttachmentsKey)),
        reason: 'no upload is queued for task ${row['id']}',
      );
    }
  }

  /// Another device changes the memo. The settled memo takes that over, and
  /// the next save in the editor sends the body alone.
  Future<void> expectFollowsServerAndSendsOnlyTheNextChange() async {
    await expectSettled();
    remote['note']!
      ..['content'] = 'other device body'
      ..['visibility'] = 'PUBLIC';
    await sync();
    expect(await localField('content'), 'other device body');
    expect(await localField('visibility'), 'PUBLIC');
    writes.clear();

    await editBody('note', 'my next body');
    await sync();

    // 0.22 sends the edit time under two names.
    expect(
      _maskOf(memoPatches.single)..removeAll({'update_time', 'display_ts'}),
      {'content'},
    );
    expect(pinsSentApart, isEmpty);
    expect(remote['note']!['content'], 'my next body');
    expect(remote['note']!['visibility'], 'PUBLIC');
    await expectSettled();
  }
}

void _settledQueueCases(TestSupport Function() support) {
  group('once every task of a memo went through, the memo is synced', () {
    /// A fixture whose uploads reach the server.
    Future<_Fixture> start(({MemoApiVersion api, String server}) v) async {
      final f = await _Fixture.start(v.api, v.server);
      f.preprocessor = _AsIs();
      await f.restart();
      return f;
    }

    /// One save changed body and pin and added [uploads]. The body arrived
    /// and the pin was refused: the edit stays queued for the pin alone.
    Future<_Fixture> pinRefused(
      ({MemoApiVersion api, String server}) v, {
      List<String> uploads = const ['a.bin'],
      int? uploadStatus,
      String? uploadRefusedOf,
    }) async {
      final f = await start(v);
      f
        ..failOrganizerStatus = 400
        ..failUploadStatus = uploadStatus
        ..failUploadOf = uploadRefusedOf;
      await f.saveWithUploads(
        support(),
        'new body',
        pinned: true,
        uploads: uploads,
      );
      await f.sync();
      expect(f.bodiesSent, ['new body']);
      expect(f.pinsSentApart, [true]);
      expect(f.remote['note']!['pinned'], false);
      expect(await f.localField('sync_state'), isNot(0));
      return f;
    }

    /// The pin alone is left of the task.
    void expectOwesOnlyThePin(Map<String, dynamic> row) {
      final payload = _payloadOf(row);
      final owed = UpdateMemoOutboxPayload.unsentFields(payload);
      expect(owed.pinned, isTrue);
      expect([owed.content, owed.visibility, owed.state], everyElement(false));
      expect(
        payload,
        isNot(contains(UpdateMemoOutboxPayload.syncAttachmentsKey)),
      );
      expect(
        payload,
        isNot(contains(UpdateMemoOutboxPayload.hasPendingAttachmentsKey)),
      );
    }

    for (final v in _pinRefusedQuietly) {
      for (final how in _retries) {
        test('${v.server} $how: a pin that was refused next to an upload '
            'that went through', () async {
          final f = await pinRefused(v);
          expect(f.uploadsSent, hasLength(1));
          expect(f.attachmentWrites, 1);
          final waiting = (await f.rows()).single;
          expectOwesOnlyThePin(waiting);
          f.failOrganizerStatus = null;
          f.writes.clear();

          await f.retry(how, waiting);
          await f.sync();

          expect(f.pinsSentApart, [true]);
          expect(f.memoPatches, isEmpty);
          expect(f.uploadsSent, isEmpty);
          expect(f.remote['note']!['pinned'], true);
          await f.expectFollowsServerAndSendsOnlyTheNextChange();
        });
      }

      test('${v.server}: the refused pin is not retried and the user unpins '
          'instead', () async {
        final f = await pinRefused(v);
        f.failOrganizerStatus = null;
        f.writes.clear();

        await f.service.updateMemo(await f.local('note'), pinned: false);
        await f.sync();

        expect(f.pinsSentApart, [false]);
        expect(f.memoPatches, isEmpty);
        expect(f.attachmentWrites, 1);
        expect(f.remote['note']!['pinned'], false);
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });

      test('${v.server}: the upload is refused as well, and both go through '
          'on a card retry', () async {
        final f = await pinRefused(v, uploadStatus: 400);
        expect(f.attachmentWrites, 0);
        // The upload is still queued: the edit rightly waits for it.
        expect(
          _payloadOf((await f.updates()).single)['has_pending_attachments'],
          true,
        );
        f
          ..failOrganizerStatus = null
          ..failUploadStatus = null;
        f.writes.clear();

        await f.service.retryOutboxErrorsFromCard(memoUid: 'note');
        await f.sync();

        expect(f.pinsSentApart, [true]);
        expect(f.memoPatches, isEmpty);
        expect(f.uploadsSent, hasLength(1));
        expect(f.attachmentWrites, 1);
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });

      test('${v.server}: the upload has to wait for the server and goes '
          'through before the pin is retried', () async {
        final f = await pinRefused(v, uploadStatus: 503);
        f.failUploadStatus = null;
        await f.makeRetryRunnable();
        await f.sync();
        expect(f.uploadsSent, hasLength(2));
        expect(f.attachmentWrites, 1);
        expectOwesOnlyThePin((await f.rows()).single);
        expect(await f.localField('sync_state'), isNot(0));
        f.failOrganizerStatus = null;
        f.writes.clear();

        await f.service.retryOutboxErrorsFromCard(memoUid: 'note');
        await f.sync();

        expect(f.pinsSentApart, [true]);
        expect(f.changesSent, hasLength(1));
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });

      test('${v.server}: two uploads go through', () async {
        final f = await pinRefused(v, uploads: const ['a.bin', 'b.bin']);
        expect(f.uploadsSent, hasLength(2));
        expect(f.attachmentWrites, 1);
        expectOwesOnlyThePin((await f.rows()).single);
        f.failOrganizerStatus = null;
        f.writes.clear();

        await f.service.retryOutboxErrorsFromCard(memoUid: 'note');
        await f.sync();

        expect(f.pinsSentApart, [true]);
        expect(f.changesSent, hasLength(1));
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });

      test('${v.server}: of two uploads the second is refused, and goes '
          'through on a card retry', () async {
        final f = await pinRefused(
          v,
          uploads: const ['a.bin', 'b.bin'],
          uploadStatus: 400,
          uploadRefusedOf: 'b.bin',
        );
        expect(f.attachmentWrites, 0);
        expect((await f.uploads()).single['state'], isNot(0));
        expect(
          _payloadOf((await f.updates()).single)['has_pending_attachments'],
          true,
        );
        f
          ..failOrganizerStatus = null
          ..failUploadStatus = null;
        f.writes.clear();

        await f.service.retryOutboxErrorsFromCard(memoUid: 'note');
        await f.sync();

        expect(f.pinsSentApart, [true]);
        expect(f.uploadsSent, hasLength(1));
        expect(f.attachmentWrites, 1);
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });

      test('${v.server}: the upload is refused as well; the user unpins and '
          'then removes the upload', () async {
        final f = await pinRefused(v, uploadStatus: 400);
        f.failOrganizerStatus = null;
        f.writes.clear();
        await f.service.updateMemo(await f.local('note'), pinned: false);
        await f.sync();
        expect(f.pinsSentApart, [false]);
        // The refused pin is given up; the edit still waits for its upload.
        expect(
          _payloadOf((await f.updates()).first)['has_pending_attachments'],
          true,
        );
        expect(await f.localField('sync_state'), isNot(0));

        await f.queue.deleteItem(f.queueItem((await f.uploads()).single));

        expect(f.changesSent, hasLength(1));
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });

      test('${v.server}: the upload is refused as well; the user unpins and '
          'the upload goes through when it is sent again alone', () async {
        final f = await pinRefused(v, uploadStatus: 400);
        f
          ..failOrganizerStatus = null
          ..failUploadStatus = null;
        f.writes.clear();
        await f.service.updateMemo(await f.local('note'), pinned: false);
        await f.sync();
        expect(await f.localField('sync_state'), isNot(0));

        await f.db.retryOutboxItem((await f.uploads()).single['id'] as int);
        await f.sync();

        expect(f.pinsSentApart, [false]);
        expect(f.uploadsSent, hasLength(1));
        expect(f.attachmentWrites, 1);
        expect(f.memoPatches, isEmpty);
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });

      test('${v.server}: the app is closed and opened again between every '
          'step', () async {
        final f = await start(v);
        f.failOrganizerStatus = 400;
        await f.saveWithUploads(support(), 'new body', pinned: true);
        await f.restart();
        await f.sync();
        await f.restart();
        expectOwesOnlyThePin((await f.rows()).single);
        f.failOrganizerStatus = null;
        f.writes.clear();

        await f.service.retryOutboxErrorsFromCard(memoUid: 'note');
        await f.restart();
        await f.sync();
        await f.restart();

        expect(f.pinsSentApart, [true]);
        expect(f.changesSent, hasLength(1));
        expect(f.remote['note']!['pinned'], true);
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });

      test('${v.server}: the file of the upload is gone, so the upload is '
          'dropped', () async {
        final f = await start(v);
        f.failOrganizerStatus = 400;
        await f.saveWithUploads(support(), 'new body', pinned: true);
        final upload = (await f.uploads()).single;
        await File(_payloadOf(upload)['file_path'] as String).delete();
        await f.sync();
        expect(f.uploadsSent, isEmpty);
        expectOwesOnlyThePin((await f.rows()).single);
        f.failOrganizerStatus = null;
        f.writes.clear();

        await f.service.retryOutboxErrorsFromCard(memoUid: 'note');
        await f.sync();

        expect(f.pinsSentApart, [true]);
        expect(f.changesSent, hasLength(1));
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });

      test('${v.server}: of two uploads the first went through and the '
          'second is given up while the pin still waits: the edit that '
          'waited attaches the first', () async {
        final f = await pinRefused(
          v,
          uploads: const ['a.bin', 'b.bin'],
          uploadStatus: 400,
          uploadRefusedOf: 'b.bin',
        );
        expect(f.listsBound, isEmpty);
        await f.removeUploadOf('b.bin');
        expect(await f.rows(), hasLength(1));
        f
          ..failOrganizerStatus = null
          ..failUploadStatus = null;
        f.writes.clear();

        await f.service.retryOutboxErrorsFromCard(memoUid: 'note');
        await f.sync();

        expect(f.pinsSentApart, [true]);
        expect(f.uploadsSent, isEmpty);
        expect(f.listsBound, hasLength(1));
        expect(f.listsBound.single.single, endsWith('/stored-a.bin'));
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });

      test('${v.server}: the user removes the refused upload from the '
          'queue', () async {
        final f = await pinRefused(v, uploadStatus: 400);
        await f.queue.deleteItem(f.queueItem((await f.uploads()).single));
        expectOwesOnlyThePin((await f.rows()).single);
        f.failOrganizerStatus = null;
        f.writes.clear();

        await f.service.retryOutboxErrorsFromCard(memoUid: 'note');
        await f.sync();

        expect(f.pinsSentApart, [true]);
        expect(f.changesSent, hasLength(1));
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });

      test('${v.server}: a later save adds another upload while the pin '
          'waits', () async {
        final f = await pinRefused(v);
        f.writes.clear();

        await f.saveWithUploads(
          support(),
          'later body',
          uploads: const ['c.bin'],
        );
        await f.sync();

        expect(f.bodiesSent, ['later body']);
        expect(f.pinsSentApart, isEmpty);
        expect(f.uploadsSent, hasLength(1));
        expectOwesOnlyThePin((await f.rows()).single);
        expect(await f.localField('sync_state'), isNot(0));
        f.failOrganizerStatus = null;
        f.writes.clear();

        await f.service.retryOutboxErrorsFromCard(memoUid: 'note');
        await f.sync();

        expect(f.pinsSentApart, [true]);
        expect(f.changesSent, hasLength(1));
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });

      for (final deleteLast in [false, true]) {
        test('${v.server}: the save also removes an attachment, whose delete '
            'is queued ${deleteLast ? 'after' : 'before'} the '
            'upload', () async {
          final f = await start(v);
          const old = Attachment(
            name: 'resources/old',
            filename: 'old.bin',
            type: 'application/octet-stream',
            size: 3,
            externalLink: '',
          );
          await f.seedLocal('note', 'seed body', attachments: [old.toJson()]);
          f.failOrganizerStatus = 400;
          await f.saveWithUploads(
            support(),
            'new body',
            pinned: true,
            alsoDeleting: old,
            deleteLast: deleteLast,
          );
          expect((await f.rows()).map((row) => row['type']), [
            'update_memo',
            if (!deleteLast) 'delete_attachment',
            'upload_attachment',
            if (deleteLast) 'delete_attachment',
          ]);
          await f.sync();
          expectOwesOnlyThePin((await f.rows()).single);
          f.failOrganizerStatus = null;
          f.writes.clear();

          await f.service.retryOutboxErrorsFromCard(memoUid: 'note');
          await f.sync();

          expect(f.pinsSentApart, [true]);
          expect(f.changesSent, hasLength(1));
          await f.expectFollowsServerAndSendsOnlyTheNextChange();
        });
      }

      test('${v.server}: the image goes to an image host, which queues an '
          'edit of the body', () async {
        const hosted = 'https://img.example.test/hosted.png';
        final host = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => host.close(force: true));
        host.listen((request) async {
          await request.drain<void>();
          request.response
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode({
                'status': true,
                'data': {
                  'links': {'url': hosted},
                },
              }),
            );
          await request.response.close();
        });
        final f = await _Fixture.start(v.api, v.server);
        f.imageHost = _ImageHost(
          ImageBedSettings.defaults.copyWith(
            enabled: true,
            baseUrl: 'http://127.0.0.1:${host.port}',
            retryCount: 0,
            authToken: 'fixture-only',
          ),
        );
        f.preprocessor = _AsIs();
        await f.restart();
        f.failOrganizerStatus = 400;
        await f.saveWithUploads(
          support(),
          'new body',
          pinned: true,
          uploads: const ['a.png'],
          mimeType: 'image/png',
        );
        await f.sync();
        expect(f.uploadsSent, isEmpty, reason: 'the host stores the image');
        expect(f.remote['note']!['content'], contains(hosted));
        expectOwesOnlyThePin((await f.rows()).single);
        f.failOrganizerStatus = null;
        f.writes.clear();

        await f.service.retryOutboxErrorsFromCard(memoUid: 'note');
        await f.sync();

        expect(f.pinsSentApart, [true]);
        expect(f.changesSent, hasLength(1));
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });
    }

    for (final v in [..._unguarded, ..._pinRefusedQuietly]) {
      test('${v.server}: an edit and its upload go through in the order they '
          'were queued', () async {
        final f = await start(v);
        await f.saveWithUploads(support(), 'new body');
        await f.sync();

        expect(f.bodiesSent, ['new body']);
        expect(f.uploadsSent, hasLength(1));
        expect(f.attachmentWrites, 1);
        expect(await f.rows(), isEmpty);
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });

      test('${v.server}: of two uploads the first went through and the '
          'second is given up by the user: the first is attached', () async {
        final f = await start(v);
        f
          ..failUploadStatus = 400
          ..failUploadOf = 'b.bin';
        await f.saveWithUploads(
          support(),
          'new body',
          uploads: const ['a.bin', 'b.bin'],
        );
        await f.sync();
        expect(f.bodiesSent, ['new body']);
        expect(f.listsBound, isEmpty);
        expect((await f.uploads()).single['state'], isNot(0));
        f.writes.clear();

        await f.removeUploadOf('b.bin');
        await f.sync();

        expect(f.uploadsSent, isEmpty);
        expect(f.listsBound, hasLength(1));
        expect(f.listsBound.single.single, endsWith('/stored-a.bin'));
        expect(await f.rows(), isEmpty);
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });

      test('${v.server}: of two uploads the first went through and the file '
          'of the second is gone: the first is attached', () async {
        final f = await start(v);
        await f.saveWithUploads(
          support(),
          'new body',
          uploads: const ['a.bin', 'b.bin'],
        );
        final second = (await f.uploads()).last;
        await File(_payloadOf(second)['file_path'] as String).delete();

        await f.sync();

        expect(f.uploadsSent, hasLength(1));
        expect(f.listsBound, hasLength(1));
        expect(f.listsBound.single.single, endsWith('/stored-a.bin'));
        expect(await f.rows(), isEmpty);
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });

      test('${v.server}: of three uploads the first went through and the '
          'user gives up the other two: the first is attached once', () async {
        final f = await start(v);
        f.failUploadStatus = 400;
        f.failUploadOf = 'b.bin';
        await f.saveWithUploads(
          support(),
          'new body',
          uploads: const ['a.bin', 'b.bin', 'c.bin'],
        );
        final third = (await f.uploads()).last;
        await f.db.markOutboxQuarantined(
          third['id'] as int,
          error: 'refused before',
          failureCode: 'http_400',
          failureKind: 'non_retryable',
        );
        await f.sync();
        expect(f.listsBound, isEmpty);
        expect(await f.uploads(), hasLength(2));
        f.writes.clear();

        await f.removeUploadOf('b.bin');
        await f.sync();
        expect(f.listsBound, isEmpty);
        await f.removeUploadOf('c.bin');
        await f.sync();

        expect(f.uploadsSent, isEmpty);
        expect(f.listsBound, hasLength(1));
        expect(f.listsBound.single.single, endsWith('/stored-a.bin'));
        expect(await f.rows(), isEmpty);
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });

      test('${v.server}: the only upload is given up, and no attachment '
          'list is written', () async {
        final f = await start(v);
        f.failUploadStatus = 400;
        await f.saveWithUploads(support(), 'new body');
        await f.sync();
        f.writes.clear();

        await f.removeUploadOf('a.bin');
        await f.sync();

        expect(f.changesSent, isEmpty);
        expect(await f.rows(), isEmpty);
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });

      test('${v.server}: the edit is refused, the user removes its upload '
          'and retries the edit', () async {
        final f = await start(v);
        f.failPatchStatus = 400;
        await f.saveWithUploads(support(), 'new body');
        await f.sync();
        expect((await f.rows()).map((row) => row['state']), [
          AppDatabase.outboxStateQuarantined,
          AppDatabase.outboxStateQuarantined,
        ]);
        await f.queue.deleteItem(f.queueItem((await f.uploads()).single));
        await f.expectNoEditWaitsForAnUploadThatIsGone();
        f.writes.clear();

        await f.service.retryOutboxErrorsFromCard(memoUid: 'note');
        await f.sync();

        expect(f.bodiesSent, ['new body']);
        expect(f.uploadsSent, isEmpty);
        expect(f.attachmentWrites, 0);
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });

      test('${v.server}: the edit is refused and its upload is retried '
          'alone, which sends the edit again in front of it', () async {
        final f = await start(v);
        f.failPatchStatus = 400;
        await f.saveWithUploads(support(), 'new body');
        await f.sync();
        f.writes.clear();

        await f.queue.retryItem(f.queueItem((await f.uploads()).single));
        await f.sync();

        expect(f.bodiesSent, ['new body']);
        expect(f.uploadsSent, hasLength(1));
        expect(f.attachmentWrites, 1);
        expect(await f.rows(), isEmpty);
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });

      test('${v.server}: the edit was given up for a newer one, and the '
          'upload it left behind goes through on a card retry', () async {
        final f = await start(v);
        f.failPatchStatus = 400;
        await f.saveWithUploads(support(), 'body a');
        await f.sync();
        f.failPatchStatus = null;
        await f.acceptBodyEdit('body b');
        expect(await f.localField('sync_state'), isNot(0));
        expect((await f.uploads()).single['state'], isNot(0));
        f.writes.clear();

        await f.service.retryOutboxErrorsFromCard(memoUid: 'note');
        await f.sync();

        expect(f.bodiesSent, isEmpty);
        expect(f.uploadsSent, hasLength(1));
        expect(f.remote['note']!['content'], 'body b');
        await f.expectNoEditWaitsForAnUploadThatIsGone();
        await f.expectFollowsServerAndSendsOnlyTheNextChange();
      });
    }

    test('0.30.0: a retry that queues the time adjustment last, behind the '
        'upload', () async {
      final f = await start(_unguarded.first);
      await f.service.adjustMemoTime(
        memo: await f.local('note'),
        selectedTime: DateTime.utc(2025, 5, 5),
      );
      f.failPatchStatus = 400;
      await f.sync();
      final failed = (await f.rows()).single;
      f.failPatchStatus = null;
      await f.saveWithUploads(support(), 'new body');
      for (final row in await f.rows()) {
        await f.db.markOutboxQuarantined(
          row['id'] as int,
          error: 'rejected',
          failureCode: 'http_client_fatal',
          failureKind: 'fatal_immediate',
        );
      }
      f.writes.clear();

      await f.queue.retryItem(f.queueItem(failed));
      expect((await f.rows()).map((row) => row['type']), [
        'update_memo',
        'upload_attachment',
        'update_memo',
      ]);
      await f.sync();

      expect(
        [
          for (final patch in f.memoPatches)
            _maskOf(patch)..remove('update_time'),
        ],
        [
          {'content'},
          {'create_time'},
        ],
      );
      expect(f.uploadsSent, hasLength(1));
      expect(await f.rows(), isEmpty);
      await f.expectFollowsServerAndSendsOnlyTheNextChange();
    });
  });
}
