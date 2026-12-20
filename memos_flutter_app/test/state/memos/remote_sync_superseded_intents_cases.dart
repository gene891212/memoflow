part of 'remote_sync_unacknowledged_intents_test.dart';

/// The server has no precondition on a memo write. Once it acknowledged a
/// newer value of a field, an older queued value of that field must never be
/// sent: it would silently replace the newer one. "Older" and "newer" are the
/// order of the queue rows, not a clock.

const _supersededBody = 'superseded_memo_body';

/// What the user can do to send a failed task again.
const _retries = ['queue retry', 'card retry'];

extension on _Fixture {
  Future<List<Map<String, dynamic>>> rows() => db.listOutboxByMemoUid('note');

  Future<Map<String, dynamic>> row(int id) async =>
      (await rows()).singleWhere((row) => row['id'] == id);

  /// The user edits the body and the server accepts it.
  Future<void> acceptBodyEdit(String content) async {
    await service.updateMemoContent(await local('note'), content);
    await sync();
    expect(remote['note']!['content'], content);
  }

  Future<void> retry(String how, Map<String, dynamic> row) =>
      how == 'queue retry'
      ? queue.retryItem(queueItem(row))
      : service.retryOutboxErrors(memoUid: 'note');

  /// Every body a request tried to write.
  List<Object?> get bodiesSent => [
    for (final patch in memoPatches)
      if (patch.body case final Map body when body.containsKey('content'))
        body['content'],
  ];

  Future<Object?> localField(String column) async =>
      (await db.getMemoByUid('note'))![column];

  /// Every pin a request tried to write apart from the memo.
  List<Object?> get pinsSentApart => [
    for (final write in writes)
      if (write.path.endsWith('/organizer')) (write.body as Map)['pinned'],
  ];

  /// The user pins or unpins the memo and the server rejects it for good.
  Future<Map<String, dynamic>> failPin(bool pinned) async {
    await service.updateMemo(await local('note'), pinned: pinned);
    await sync();
    final failed = (await rows()).last;
    expect(failed['state'], AppDatabase.outboxStateQuarantined);
    return failed;
  }
}

void _supersededIntentCases() {
  group('an older edit of a field whose newer edit was acknowledged', () {
    for (final v in _recordingFields) {
      for (final how in _retries) {
        test('${v.server} $how: a failed body edit is not sent after a newer '
            'body edit synced', () async {
          final f = await _Fixture.start(v.api, v.server);
          final failed = await f.failBodyEdit('body a');
          await f.acceptBodyEdit('body b');
          f.remote['note']!['content'] = 'other device body';
          f.writes.clear();

          await f.retry(how, failed);
          await f.retry(how, failed);
          await f.sync();

          expect(f.memoPatches, isEmpty);
          expect(f.remote['note']!['content'], 'other device body');
          // The older edit stays on record, unsendable, with what it held.
          final kept = (await f.rows()).single;
          expect(kept['id'], failed['id']);
          expect(kept['state'], AppDatabase.outboxStateQuarantined);
          expect(kept['failure_code'], _supersededBody);
          expect(_payloadOf(kept), _payloadOf(failed));
          // Nothing of this memo is waiting to be sent: the pull adopts the
          // server's body and the older body does not come back.
          expect(await f.localField('content'), 'other device body');
          expect(await f.localField('sync_state'), 0);
        });

        test('${v.server} $how: a failed edit of body and audience still '
            'sends the audience after a newer body edit synced', () async {
          final f = await _Fixture.start(v.api, v.server);
          await f.editBody('note', 'body a', visibility: 'PUBLIC');
          f.failPatchStatus = 400;
          await f.sync();
          final failed = (await f.rows()).single;
          await f.acceptBodyEdit('body b');
          f.remote['note']!['content'] = 'other device body';
          f.writes.clear();

          await f.retry(how, failed);
          await f.sync();

          expect(f.bodiesSent, isEmpty);
          expect(f.remote['note']!['content'], 'other device body');
          expect(f.remote['note']!['visibility'], 'PUBLIC');
          // The body that was not sent stays visible in the queue.
          final kept = (await f.rows()).single;
          expect(kept['failure_code'], _supersededBody);
          expect(kept['state'], AppDatabase.outboxStateQuarantined);
          expect(_payloadOf(kept)['content'], 'body a');
          expect(await f.localField('sync_state'), 0);
        });
      }

      test('${v.server}: nothing is given up while the newer edit is only '
          'queued or was refused', () async {
        final f = await _Fixture.start(v.api, v.server);
        final failed = await f.failBodyEdit('body a');
        await f.service.updateMemoContent(await f.local('note'), 'body b');
        expect(await f.row(failed['id'] as int), failed);

        f.failPatchStatus = 400;
        await f.sync();
        expect(await f.row(failed['id'] as int), failed);
        expect(f.remote['note']!['content'], 'seed body');

        await f.queue.retryItem(f.queueItem(failed));
        await f.sync();

        expect(f.remote['note']!['content'], 'body b');
        expect(await f.rows(), isEmpty);
        expect(await f.localField('sync_state'), 0);
      });

      test('${v.server}: a failed archive is not sent after a newer '
          'unarchive synced', () async {
        final f = await _Fixture.start(v.api, v.server);
        await f.service.updateMemo(await f.local('note'), state: 'ARCHIVED');
        f.failPatchStatus = 400;
        await f.sync();
        final failed = (await f.rows()).single;
        expect(failed['state'], AppDatabase.outboxStateQuarantined);
        await f.service.updateMemo(await f.local('note'), state: 'NORMAL');
        await f.sync();
        f.writes.clear();

        await f.retry('card retry', failed);
        await f.sync();

        expect(f.memoPatches, isEmpty);
        expect(f.remote['note']!['state'], 'NORMAL');
        expect((await f.rows()).single['failure_code'], _supersededBody);
      });
    }

    test('a failed pin is still sent after a newer body edit synced, and '
        'only the pin', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      await f.service.updateMemo(await f.local('note'), pinned: true);
      f.failPatchStatus = 400;
      await f.sync();
      final failed = (await f.rows()).single;
      await f.acceptBodyEdit('body b');
      f.remote['note']!['content'] = 'other device body';
      f.writes.clear();

      await f.retry('card retry', failed);
      await f.sync();

      // The pin's own edit time is older than the one the body edit set.
      expect(_maskOf(f.memoPatches.single), {'pinned'});
      expect(f.remote['note']!['pinned'], true);
      expect(f.remote['note']!['content'], 'other device body');
      expect(await f.rows(), isEmpty);
    });

    test('the older edit is given up when the newer one is acknowledged, '
        'not when the user next looks at it', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      final failed = await f.failBodyEdit('body a');
      f.writes.clear();
      await f.service.updateMemoContent(await f.local('note'), 'body b');
      final held = f.holdNextMemoPatch();
      final syncing = f.sync();
      await f.memoPatchArrived.future;

      // Tapped while the newer edit is on the wire: the older task becomes
      // runnable again and sits in front of the newer one.
      await f.retry('card retry', failed);
      held.complete();
      await syncing;
      await f.sync();

      expect(f.bodiesSent, ['body b']);
      expect(f.remote['note']!['content'], 'body b');
      final kept = (await f.rows()).single;
      expect(kept['id'], failed['id']);
      expect(kept['failure_code'], _supersededBody);
      expect(await f.localField('sync_state'), 0);
    });

    test('a newer body that synced before its relations failed already '
        'gives the older body up', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      f.addRemote('other', 'other body');
      final failed = await f.failBodyEdit('body a');
      await f.editBody('note', 'body b', relations: _relationToOther);
      f.failRelationsStatus = 400;
      await f.sync();
      expect(f.remote['note']!['content'], 'body b');
      expect(
        (await f.rows()).last['state'],
        AppDatabase.outboxStateQuarantined,
      );
      f.failRelationsStatus = null;
      f.writes.clear();

      await f.retry('card retry', failed);
      await f.sync();

      expect(f.bodiesSent, isEmpty);
      expect(f.remote['note']!['content'], 'body b');
      expect(f.relationWrites, 2);
      final kept = (await f.rows()).single;
      expect(kept['id'], failed['id']);
      expect(kept['failure_code'], _supersededBody);
    });

    test('removing what the newer edit had left to do does not bring the '
        'older body back', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      f.addRemote('other', 'other body');
      final failed = await f.failBodyEdit('body a');
      await f.editBody('note', 'body b', relations: _relationToOther);
      f.failRelationsStatus = 400;
      await f.sync();
      final leftover = (await f.rows()).last;
      expect(_payloadOf(leftover).containsKey('relations'), isTrue);
      f.writes.clear();

      await f.queue.deleteItem(f.queueItem(leftover));
      await f.retry('card retry', failed);
      await f.retry('queue retry', failed);
      await f.sync();

      expect(f.memoWrites, isEmpty);
      expect(f.remote['note']!['content'], 'body b');
      expect((await f.rows()).single['failure_code'], _supersededBody);
      expect(await f.localField('sync_state'), 0);
    });

    test('when the app stopped before it recorded the acknowledgement, the '
        'newer edit is sent again and ends up last', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      final failed = await f.failBodyEdit('body a');
      await f.service.updateMemoContent(await f.local('note'), 'body b');
      // The server took the newer body; the app was killed before the
      // answer arrived. Its task is still marked as being sent.
      f.remote['note']!['content'] = 'body b';
      await (await f.db.db).update(
        'outbox',
        {'state': AppDatabase.outboxStateRunning},
        where: 'id = ?',
        whereArgs: [(await f.rows()).last['id']],
      );
      await f.restart();
      f.writes.clear();

      await f.retry('card retry', failed);
      await f.sync();

      // Nothing on the device says the newer body arrived, so the older
      // one goes out first. The newer one follows in queue order.
      expect(f.bodiesSent, ['body a', 'body b']);
      expect(f.remote['note']!['content'], 'body b');
      expect(await f.rows(), isEmpty);
      expect(await f.localField('sync_state'), 0);
    });

    test('rebuilding the failed tasks of a memo leaves the given-up body '
        'out', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      await f.failBodyEdit('body a');
      await f.service.updateMemo(await f.local('note'), pinned: true);
      f.failPatchStatus = 400;
      await f.sync();
      final failedPin = (await f.rows()).last;
      expect(failedPin['state'], AppDatabase.outboxStateQuarantined);
      await f.acceptBodyEdit('body b');
      f.remote['note']!['content'] = 'other device body';
      f.writes.clear();

      await f.queue.retryItem(f.queueItem(failedPin));
      await f.sync();

      expect(_maskOf(f.memoPatches.single)..remove('update_time'), {'pinned'});
      expect(f.remote['note']!['content'], 'other device body');
      expect(f.remote['note']!['pinned'], true);
    });

    test('the given-up edit stays given up across an app restart', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      final failed = await f.failBodyEdit('body a');
      await f.acceptBodyEdit('body b');
      await f.restart();
      f.writes.clear();

      await f.retry('card retry', failed);
      await f.sync();

      expect(f.memoPatches, isEmpty);
      expect(f.remote['note']!['content'], 'body b');
      expect((await f.rows()).single['failure_code'], _supersededBody);
    });

    test('a failed location is not sent after a newer clear synced', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      await f.editBody(
        'note',
        'seed body',
        locationChanged: true,
        location: _here,
      );
      f.failPatchStatus = 400;
      await f.sync();
      final failed = (await f.rows()).single;
      expect(failed['state'], AppDatabase.outboxStateQuarantined);
      await f.editBody('note', 'seed body', locationChanged: true);
      await f.sync();
      f.writes.clear();

      await f.retry('card retry', failed);
      await f.sync();

      expect(f.memoPatches, isEmpty);
      expect(f.remote['note']!.containsKey('location'), isFalse);
      final kept = (await f.rows()).single;
      expect(kept['failure_code'], _supersededBody);
      expect(_payloadOf(kept)['location'], _here.toJson());
    });

    test(
      'failed relations are not written after newer relations synced',
      () async {
        final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
        f.addRemote('other', 'other body');
        await f.editBody('note', 'seed body', relations: _relationToOther);
        f.failRelationsStatus = 400;
        await f.sync();
        final failed = (await f.rows()).single;
        expect(failed['state'], AppDatabase.outboxStateQuarantined);
        f.failRelationsStatus = null;
        await f.editBody('note', 'seed body', relations: const []);
        await f.sync();
        final written = f.relationWrites;
        expect(written, 2);

        await f.retry('card retry', failed);
        await f.sync();

        expect(f.relationWrites, written);
        final kept = (await f.rows()).single;
        expect(kept['failure_code'], _supersededBody);
        expect(_payloadOf(kept)['relations'], _relationToOther);
      },
    );

    test(
      'a failed time adjustment is not sent after a newer one synced',
      () async {
        final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
        await f.service.adjustMemoTime(
          memo: await f.local('note'),
          selectedTime: DateTime.utc(2025, 5, 5),
        );
        f.failPatchStatus = 400;
        await f.sync();
        final failed = (await f.rows()).single;
        await f.service.adjustMemoTime(
          memo: await f.local('note'),
          selectedTime: DateTime.utc(2025, 6, 6),
        );
        await f.sync();
        final accepted = f.remote['note']!['createTime'];
        expect(accepted, contains('2025-06-06'));
        f.writes.clear();

        await f.retry('card retry', failed);
        await f.sync();

        expect(f.memoPatches, isEmpty);
        expect(f.remote['note']!['createTime'], accepted);
        expect((await f.rows()).single['failure_code'], _supersededBody);
      },
    );

    test('a task of the previous app version keeps the fields no newer edit '
        'replaced', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      await (await f.db.db).update(
        'memos',
        {
          'content': 'body a',
          'visibility': 'PUBLIC',
          'pinned': 1,
          'sync_state': 2,
        },
        where: 'uid = ?',
        whereArgs: ['note'],
      );
      final old = await f.db.enqueueOutbox(
        type: 'update_memo',
        payload: {
          'uid': 'note',
          'content': 'body a',
          'visibility': 'PUBLIC',
          'pinned': true,
        },
      );
      await f.db.markOutboxQuarantined(
        old,
        error: 'rejected',
        failureCode: 'http_client_fatal',
        failureKind: 'fatal_immediate',
      );
      await f.acceptBodyEdit('body b');
      f.remote['note']!['content'] = 'other device body';
      f.writes.clear();

      final rows = await f.rows();
      expect(rows, hasLength(2));
      expect(_payloadOf(rows.first), {
        'uid': 'note',
        'intent_format': 1,
        'content': 'body a',
        'content_changed': false,
        'visibility': 'PUBLIC',
        'visibility_changed': true,
        'pinned': true,
        'pinned_changed': true,
        'acknowledged_fields': ['content'],
      });
      expect(rows.first['failure_code'], 'http_client_fatal');
      expect(rows.last['failure_code'], _supersededBody);
      expect(_payloadOf(rows.last)['content'], 'body a');

      await f.retry('card retry', rows.first);
      await f.sync();

      expect(f.bodiesSent, isEmpty);
      expect(f.remote['note']!['content'], 'other device body');
      expect(f.remote['note']!['visibility'], 'PUBLIC');
      expect(f.remote['note']!['pinned'], true);
    });

    test('a task whose format this build cannot read is kept whole and is '
        'not sent', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      const unreadable = <String, Object?>{
        'uid': 'note',
        'intent_format': 2,
        'content': 'body a',
        'content_changed': true,
      };
      final old = await f.db.enqueueOutbox(
        type: 'update_memo',
        payload: unreadable,
      );
      await f.db.markOutboxQuarantined(
        old,
        error: 'rejected',
        failureCode: 'http_client_fatal',
        failureKind: 'fatal_immediate',
      );
      await f.acceptBodyEdit('body b');
      f.writes.clear();

      final kept = (await f.rows()).single;
      expect(_payloadOf(kept), unreadable);
      expect(kept['failure_code'], 'superseded_memo_metadata_review');
      await f.retry('card retry', kept);
      await f.sync();

      expect(f.memoPatches, isEmpty);
      expect(f.remote['note']!['content'], 'body b');
      expect(_payloadOf((await f.rows()).single), unreadable);
    });
  });

  group('what is left of a given-up edit', () {
    test('removing the record sends nothing and leaves the memo synced; the '
        'next change sends only itself', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      final failed = await f.failBodyEdit('body a');
      await f.acceptBodyEdit('body b');
      f.writes.clear();

      await f.queue.deleteItem(f.queueItem(await f.row(failed['id'] as int)));
      await f.sync();

      expect(f.memoWrites, isEmpty);
      expect(await f.rows(), isEmpty);
      expect(await f.localField('sync_state'), 0);
      expect(await f.localField('content'), 'body b');

      await f.service.updateMemo(await f.local('note'), pinned: true);
      await f.sync();
      expect(_maskOf(f.memoPatches.single)..remove('update_time'), {'pinned'});
    });

    test('removing the still sendable rest lets the memo follow the server '
        'again', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      await f.editBody('note', 'body a', visibility: 'PUBLIC');
      f.failPatchStatus = 400;
      await f.sync();
      final failed = (await f.rows()).single;
      await f.acceptBodyEdit('body b');
      expect(await f.localField('sync_state'), isNot(0));
      f.writes.clear();

      await f.queue.deleteItem(f.queueItem(await f.row(failed['id'] as int)));
      await f.sync();

      expect(f.memoWrites, isEmpty);
      expect((await f.rows()).single['failure_code'], _supersededBody);
      expect(await f.localField('sync_state'), 0);
      expect(await f.localField('visibility'), 'PRIVATE');
    });

    test('it does not keep the memo unsynced when an upload whose file is '
        'gone is dropped', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      await f.failBodyEdit('body a');
      await f.acceptBodyEdit('body b');
      f.preprocessor = _AsIs();
      await f.restart();
      await f.db.updateMemoSyncState('note', syncState: 1);
      await f.db.enqueueOutbox(
        type: 'upload_attachment',
        payload: {
          'uid': 'gone',
          'memo_uid': 'note',
          'file_path': 'no-such-directory/gone.png',
          'filename': 'gone.png',
          'mime_type': 'image/png',
        },
      );
      f.writes.clear();

      await f.sync();

      expect(f.writes, isEmpty);
      expect((await f.rows()).single['failure_code'], _supersededBody);
      expect(await f.localField('sync_state'), 0);
    });

    test('a restore discards it with the rest of the queue', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      await f.failBodyEdit('body a');
      await f.acceptBodyEdit('body b');
      f.writes.clear();

      await f.timeline.restoreMemoVersion(
        MemoVersion(
          id: 1,
          memoUid: 'note',
          snapshotTime: DateTime.utc(2026, 1),
          summary: 'old',
          payload: {
            'schema': 1,
            'memo': {
              'uid': 'note',
              'content': 'restored body',
              'visibility': 'PRIVATE',
              'pinned': false,
              'state': 'NORMAL',
              'attachments': const [],
            },
          },
        ),
      );
      expect(_payloadOf((await f.rows()).single)['content'], 'restored body');
      await f.sync();

      expect(f.bodiesSent, ['restored body']);
      expect(f.remote['note']!['content'], 'restored body');
      expect(await f.rows(), isEmpty);
    });
  });

  group('a pull while an older edit is parked', () {
    test('does not replace a field whose edit is still to be sent', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.0');
      await f.editBody('note', 'body a', visibility: 'PUBLIC');
      f.failPatchStatus = 400;
      await f.sync();
      await f.acceptBodyEdit('body b');
      f.remote['note']!['visibility'] = 'PROTECTED'; // another device
      f.remote['note']!['content'] = 'other device body';

      // Edited there later than here.
      f.remote['note']!['updateTime'] = '2027-01-01T00:00:00Z';

      await f.sync();

      expect(await f.localField('visibility'), 'PUBLIC');
      expect(await f.localField('content'), 'body b');
      expect(await f.localField('sync_state'), isNot(0));
      expect(f.remote['note']!['visibility'], 'PROTECTED');
      // Nor is the local memo set aside as a copy.
      expect(await f.db.listMemos(limit: 10), hasLength(1));
    });
  });

  group('the guarded families keep their own rules', () {
    test('0.31.0: an older body edit after a newer one synced', () async {
      final f = await _Fixture.start(MemoApiVersion.v031, '0.31.0');
      final failed = await f.failBodyEdit('body a');
      await f.acceptBodyEdit('body b');
      f.writes.clear();

      final kept = (await f.rows()).single;
      expect(kept['id'], failed['id']);
      expect(kept['failure_code'], _supersededBody);
      expect(kept['failure_kind'], 'superseded_review_only');
      expect(
        kept['last_error'],
        'A newer edit to this memo has already synced. This edit is retained '
        'for manual review.',
      );
      await f.retry('queue retry', kept);
      await f.sync();

      expect(f.memoPatches, isEmpty);
      expect(f.remote['note']!['content'], 'body b');
    });
  });
}

/// 0.22 and 0.23 write a pin through a request of its own. When that request
/// fails after the rest of the edit arrived, the pin has not been
/// acknowledged, whatever became of the rest.
void _unwrittenPinCases() {
  const fatal = 'http_client_fatal';
  group('a pin the server did not take', () {
    for (final v in _pinApart.take(2)) {
      test('${v.server}: next to a body that arrived, it gives no older pin '
          'up, and retrying sends the pin', () async {
        final f = await _Fixture.start(v.api, v.server);
        f.failOrganizerStatus = 400;
        final on = await f.failPin(true);
        final off = await f.failPin(false);
        f.writes.clear();

        await f.editBody('note', 'new body', pinned: true);
        await f.sync();

        expect(f.bodiesSent, ['new body']);
        expect(f.pinsSentApart, [true]);
        expect(f.remote['note']!['content'], 'new body');
        expect(f.remote['note']!['pinned'], false);
        // The older pins are still to be sent, and so is this one.
        expect((await f.row(on['id'] as int))['failure_code'], fatal);
        expect((await f.row(off['id'] as int))['failure_code'], fatal);
        // Only their edit times are older than the one the body set.
        expect(
          _payloadOf(await f.row(on['id'] as int)),
          _payloadOf(on)..remove('update_time'),
        );
        expect(
          _payloadOf(await f.row(off['id'] as int)),
          _payloadOf(off)..remove('update_time'),
        );
        // A pull leaves the local pin alone.
        await f.sync();
        expect(await f.localField('pinned'), 1);
        expect(await f.localField('sync_state'), isNot(0));

        f.failOrganizerStatus = null;
        f.writes.clear();
        await f.retry('queue retry', on);
        await f.sync();

        // The body arrived before; only the pin goes out.
        expect(f.bodiesSent, isEmpty);
        expect(f.pinsSentApart, [true]);
        expect(f.remote['note']!['pinned'], true);
        expect(f.remote['note']!['content'], 'new body');
        expect(await f.localField('pinned'), 1);
        expect(await f.localField('sync_state'), 0);
        expect(await f.rows(), isEmpty);
      });

      test('${v.server}: next to a body that arrived, it stays queued on its '
          'own and nothing is sent again until the user retries', () async {
        final f = await _Fixture.start(v.api, v.server);
        f.failOrganizerStatus = 400;
        await f.editBody('note', 'new body', pinned: true);
        await f.sync();

        expect(f.bodiesSent, ['new body']);
        expect(f.pinsSentApart, [true]);
        final kept = (await f.rows()).single;
        expect(kept['state'], AppDatabase.outboxStateQuarantined);
        expect(kept['failure_code'], fatal);
        expect(UpdateMemoOutboxPayload.intendsContent(_payloadOf(kept)), false);
        expect(UpdateMemoOutboxPayload.intendsPinned(_payloadOf(kept)), true);
        f.writes.clear();
        await f.sync();
        await f.sync();
        expect(f.memoWrites, isEmpty);
        expect(await f.localField('pinned'), 1);
        expect(await f.localField('sync_state'), isNot(0));

        f.remote['note']!['content'] = 'other device body';
        f.failOrganizerStatus = null;
        for (final how in _retries) {
          await f.retry(how, kept);
        }
        await f.sync();

        expect(f.bodiesSent, isEmpty);
        expect(f.pinsSentApart, [true]);
        expect(f.remote['note']!['pinned'], true);
        expect(f.remote['note']!['content'], 'other device body');
        expect(await f.rows(), isEmpty);
        expect(await f.localField('sync_state'), 0);
      });

      test('${v.server}: it holds back nothing queued after it', () async {
        final f = await _Fixture.start(v.api, v.server);
        f.failOrganizerStatus = 400;
        await f.editBody('note', 'new body', pinned: true);
        await f.editBody('note', 'new body', visibility: 'PUBLIC');
        await f.sync();

        // As before: the body, the pin attempt, and the audience of the
        // task behind it.
        expect(f.bodiesSent, ['new body']);
        expect(f.remote['note']!['visibility'], 'PUBLIC');
        expect(f.remote['note']!['pinned'], false);
        expect(await f.localField('pinned'), 1);
        expect(await f.localField('sync_state'), isNot(0));

        f.failOrganizerStatus = null;
        f.writes.clear();
        await f.retry('queue retry', (await f.rows()).first);
        await f.sync();

        expect(f.memoPatches, isEmpty);
        expect(f.pinsSentApart, [true]);
        expect(f.remote['note']!['pinned'], true);
        expect(await f.rows(), isEmpty);
        expect(await f.localField('sync_state'), 0);
      });
    }

    for (final v in _pinApart.take(2)) {
      test('${v.server}: a task of an earlier build, which sends the pin '
          'whether or not it changed, completes as before and gives no older '
          'pin up', () async {
        final f = await _Fixture.start(v.api, v.server);
        f.failOrganizerStatus = 400;
        final on = await f.failPin(true);
        await f.db.enqueueOutbox(
          type: 'update_memo',
          payload: {
            'uid': 'note',
            'content': 'whole note body',
            'visibility': 'PRIVATE',
            'pinned': true,
          },
        );
        f.writes.clear();
        await f.sync();

        expect(f.bodiesSent, ['whole note body']);
        expect(f.pinsSentApart, [true]);
        final kept = (await f.rows()).single;
        expect(kept['id'], on['id']);
        expect(kept['failure_code'], fatal);
        expect(UpdateMemoOutboxPayload.intendsPinned(_payloadOf(kept)), true);
        expect(await f.localField('sync_state'), isNot(0));
      });
    }

    for (final v in _pinApart.take(2)) {
      test('${v.server}: an answer to the pin that the app cannot read is '
          'not a refusal: the edit completes as before and gives no older '
          'pin up', () async {
        final f = await _Fixture.start(v.api, v.server);
        f.failOrganizerStatus = 400;
        final off = await f.failPin(false);
        f
          ..failOrganizerStatus = null
          ..organizerAnswersUnreadably = true;
        f.writes.clear();

        await f.editBody('note', 'new body', pinned: true);
        await f.sync();

        expect(f.bodiesSent, ['new body']);
        expect(f.pinsSentApart, [true]);
        expect(f.remote['note']!['pinned'], true);
        // Nothing of the edit is left, as before pins were tracked.
        expect((await f.rows()).map((row) => row['id']), [off['id']]);
        // It is not known to have arrived either: the older pin stays owed.
        expect((await f.row(off['id'] as int))['failure_code'], fatal);
        f.writes.clear();
        await f.sync();
        expect(
          f.writes.where((write) => !write.path.contains('/auth/')),
          isEmpty,
        );
      });
    }

    test('when the server was unreachable for the pin alone, the queue is '
        'not held up and the pin waits for the user', () async {
      final f = await _Fixture.start(MemoApiVersion.v023, '0.23.0');
      f.addRemote('other', 'other body');
      await f.seedLocal('other', 'other body');
      f.failOrganizerStatus = 503;
      await f.editBody('note', 'new body', pinned: true);
      await f.service.updateMemoContent(await f.local('other'), 'other new');
      await f.sync();

      expect(f.remote['note']!['content'], 'new body');
      expect(f.remote['other']!['content'], 'other new');
      final kept = (await f.rows()).single;
      expect(kept['state'], AppDatabase.outboxStateQuarantined);
      expect(UpdateMemoOutboxPayload.intendsPinned(_payloadOf(kept)), true);
      f.writes.clear();
      await f.makeRetryRunnable();
      await f.sync();
      expect(f.memoWrites, isEmpty);

      f.failOrganizerStatus = null;
      await f.retry('card retry', kept);
      await f.sync();

      expect(f.memoPatches, isEmpty);
      expect(f.pinsSentApart, [true]);
      expect(f.remote['note']!['pinned'], true);
      expect(await f.rows(), isEmpty);
    });

    for (final v in _pinApart) {
      test('${v.server}: a pin that arrived next to a body gives the older '
          'pin up', () async {
        final f = await _Fixture.start(v.api, v.server);
        f.failOrganizerStatus = 400;
        final on = await f.failPin(true);
        f.failOrganizerStatus = null;
        await f.editBody('note', 'new body', pinned: false);
        await f.sync();
        expect(f.remote['note']!['content'], 'new body');
        f.remote['note']!['pinned'] = false;
        f.writes.clear();

        for (final how in _retries) {
          await f.retry(how, on);
        }
        await f.sync();

        expect(f.memoWrites, isEmpty);
        expect(f.remote['note']!['pinned'], false);
        expect((await f.rows()).single['failure_code'], _supersededBody);
        expect(await f.localField('sync_state'), 0);
      });

      test('${v.server}: pin, unpin, pin: the two refused ones are not sent '
          'after the third arrived', () async {
        final f = await _Fixture.start(v.api, v.server);
        f.failOrganizerStatus = 400;
        final on = await f.failPin(true);
        final off = await f.failPin(false);
        f.failOrganizerStatus = null;
        await f.service.updateMemo(await f.local('note'), pinned: true);
        await f.sync();
        expect(f.remote['note']!['pinned'], true);
        f.writes.clear();

        await f.retry('card retry', off);
        await f.retry('queue retry', off);
        await f.sync();

        expect(f.memoWrites, isEmpty);
        expect(f.remote['note']!['pinned'], true);
        expect(await f.localField('pinned'), 1);
        // Neither had anything else to send; both stay on record.
        final kept = await f.rows();
        expect(kept.map((row) => row['failure_code']), [
          _supersededBody,
          _supersededBody,
        ]);
        expect(kept.map((row) => row['id']), [on['id'], off['id']]);
        expect(await f.localField('sync_state'), 0);
      });
    }
  });
}

/// Retrying an upload rebuilds the tasks of its memo. An edit that was given
/// up is not one of them, and says nothing is owed for the memo's fields.
void _attachmentRetryCases() {
  group('retrying an upload of a memo whose older edit was given up', () {
    Future<_Fixture> parked(({MemoApiVersion api, String server}) v) async {
      final f = await _Fixture.start(v.api, v.server);
      f.preprocessor = _AsIs();
      await f.restart();
      await f.service.appendThirdPartyShareAttachment(
        memo: await f.local('note'),
        updatedContent: 'body a',
        updatedAttachments: const [
          {
            'name': 'attachments/att1',
            'filename': 'a.bin',
            'type': 'application/octet-stream',
            'size': 3,
            'externalLink': 'file:///no-such-directory/a.bin',
          },
        ],
        stagedUploadPayload: const {
          'uid': 'att1',
          'memo_uid': 'note',
          'file_path': 'no-such-directory/a.bin',
          'filename': 'a.bin',
          'mime_type': 'application/octet-stream',
          'file_size': 3,
        },
      );
      f.failPatchStatus = 400;
      await f.sync();
      f.failPatchStatus = null;
      expect((await f.rows()).map((row) => row['type']), [
        'update_memo',
        'upload_attachment',
      ]);
      await f.acceptBodyEdit('body b');
      expect((await f.rows()).first['failure_code'], _supersededBody);
      return f;
    }

    Map<String, dynamic> upload(List<Map<String, dynamic>> rows) =>
        rows.singleWhere((row) => row['type'] == 'upload_attachment');

    for (final v in _unguarded) {
      test('${v.server}: sends no field of the memo, so what another device '
          'changed stays', () async {
        final f = await parked(v);
        f.remote['note']!
          ..['pinned'] = true
          ..['visibility'] = 'PUBLIC'
          ..['content'] = 'other device body';
        await f.sync();
        f.writes.clear();

        await f.queue.retryItem(f.queueItem(upload(await f.rows())));
        final rebuilt = (await f.rows()).singleWhere(
          (row) =>
              row['type'] == 'update_memo' &&
              row['failure_code'] != _supersededBody,
        );
        final owed = UpdateMemoOutboxPayload.unsentFields(_payloadOf(rebuilt));
        expect([
          owed.content,
          owed.visibility,
          owed.pinned,
          owed.state,
        ], everyElement(isFalse));
        expect([owed.location, owed.createTime], everyElement(isFalse));
        expect(owed.relations, isNull);
        await f.sync();

        expect(f.memoWrites, isEmpty);
        expect(f.remote['note']!['pinned'], true);
        expect(f.remote['note']!['visibility'], 'PUBLIC');
        expect(f.remote['note']!['content'], 'other device body');
      });
    }

    test('removing the upload instead leaves the memo synced, and the next '
        'change sends only itself', () async {
      final f = await parked(_unguarded.first);
      await f.queue.deleteItem(f.queueItem(upload(await f.rows())));
      f.remote['note']!['visibility'] = 'PUBLIC';
      await f.sync();
      f.writes.clear();

      await f.service.updateMemo(await f.local('note'), pinned: true);
      await f.sync();

      expect(_maskOf(f.memoPatches.single)..remove('update_time'), {'pinned'});
      expect(f.remote['note']!['visibility'], 'PUBLIC');
      expect((await f.rows()).single['failure_code'], _supersededBody);
    });
  });
}

void _serverFamilyCases() {
  group('which queue rules a server gets', () {
    test('a version that names no supported family gets the guarded '
        'rules, and so does 0.31 where location changes are sent to it', () {
      for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
        debugDefaultTargetPlatformOverride = platform;
        for (final recording in [
          '0.21.0',
          '0.25.0',
          '0.30.0',
          ' 0.30 ',
          // The calendar releases record field intents on every platform.
          '26.10.2',
          '26.11.3',
          '27.1.0',
        ]) {
          expect(
            keepsGuardedMemoQueueRules(recording),
            isFalse,
            reason: '$recording on ${platform.name}',
          );
        }
        // 0.31 keeps the guarded rules where location changes are sent to
        // it: those rules confirm and recover a queued location.
        for (final v031 in ['0.31.0', '0.31.4']) {
          expect(
            keepsGuardedMemoQueueRules(v031),
            platform != TargetPlatform.android,
            reason: '$v031 on ${platform.name}',
          );
        }
        for (final guarded in [
          // No family: not evidence of an older server.
          '0.30.1',
          '0.20.0',
          '26.11.19-dev.abc1234',
          'unknown',
          '',
          null,
        ]) {
          expect(
            keepsGuardedMemoQueueRules(guarded),
            isTrue,
            reason: '$guarded on ${platform.name}',
          );
        }
      }
    });

    test('retrying and restoring agree on a version that names no '
        'supported family', () async {
      final f = await _Fixture.start(MemoApiVersion.v030, '0.30.1');
      // The sync worker asks the same question of the version its client
      // routes with, which always names the client's family.
      expect(f.controller.api.effectiveServerVersion, '0.30.0');
      final held = await f.failBodyEdit('body a');

      // Retrying: the task itself, never a rebuilt one.
      expect(await f.service.retryOutboxErrorsFromCard(memoUid: 'note'), 0);
      await f.queue.retryItem(f.queueItem(held));
      expect((await f.rows()).single['id'], held['id']);

      // Restoring: the snapshot of the build before field intents.
      await f.timeline.restoreMemoVersion(
        MemoVersion(
          id: 1,
          memoUid: 'note',
          snapshotTime: DateTime.utc(2026, 1),
          summary: 'old',
          payload: {
            'schema': 1,
            'memo': {
              'uid': 'note',
              'content': 'restored body',
              'visibility': 'PRIVATE',
              'pinned': false,
              'state': 'NORMAL',
              'attachments': const [],
            },
          },
        ),
      );
      expect(
        _payloadOf((await f.rows()).single).containsKey('intent_format'),
        isFalse,
      );
    });
  });
}

class _ImageHost extends ImageBedSettingsRepository {
  _ImageHost(this.settings)
    : super(const FlutterSecureStorage(), accountKey: 'fixture');

  ImageBedSettings settings;

  @override
  Future<ImageBedSettings> read() async => settings;

  @override
  Future<void> write(ImageBedSettings settings) async =>
      this.settings = settings;
}

class _AsIs implements AttachmentPreprocessor {
  @override
  Future<AttachmentPreprocessResult> preprocess(
    AttachmentPreprocessRequest request,
  ) async => AttachmentPreprocessResult(
    filePath: request.filePath,
    filename: request.filename,
    mimeType: request.mimeType,
    size: 3,
  );
}

void _imageHostCases(TestSupport Function() support) {
  group('an inline image that goes to an image host', () {
    const hosted = 'https://img.example.test/hosted.png';

    /// A fixture whose images go to a host that stores them as [hosted],
    /// with the upload of an inline image of 'note' queued. Returns the
    /// uploads the host received and the image's local URL.
    Future<({_Fixture f, List<String> uploads, String localUrl})> start({
      required String Function(String localUrl) content,
    }) async {
      final uploads = <String>[];
      final host = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => host.close(force: true));
      host.listen((request) async {
        await request.drain<void>();
        uploads.add('${request.method} ${request.uri.path}');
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
      final file = await _Fixture.file(support(), 'inline.png');
      final localUrl = Uri.file(file.path).toString();
      final f = await _Fixture.start(
        MemoApiVersion.v030,
        '0.30.0',
        content: content(localUrl),
      );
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
      await f.db.enqueueOutbox(
        type: 'upload_attachment',
        payload: {
          'uid': 'inline-image',
          'memo_uid': 'note',
          'file_path': file.path,
          'filename': 'inline.png',
          'mime_type': 'image/png',
          'share_inline_image': true,
          'share_inline_local_url': localUrl,
        },
      );
      return (f: f, uploads: uploads, localUrl: localUrl);
    }

    test('is uploaded there, and the body is sent once with the hosted link '
        'and nothing else', () async {
      final t = await start(content: (localUrl) => 'look ![]($localUrl)');
      final f = t.f;

      await f.sync();

      expect(t.uploads, ['POST /api/v1/upload']);
      // No attachment is created or bound on the memo server.
      expect(f.writes, hasLength(1));
      final patch = f.memoPatches.single;
      expect(_maskOf(patch), {'content', 'update_time'});
      expect((patch.body as Map)['content'], 'look ![]($hosted)');
      expect(f.remote['note']!['content'], 'look ![]($hosted)');
      expect(await f.localField('content'), 'look ![]($hosted)');
      expect(await f.localField('sync_state'), 0);
      expect(await f.rows(), isEmpty);
    });

    test('gives up an older failed body edit, which would put the local '
        'link back', () async {
      final t = await start(content: (localUrl) => 'look ![]($localUrl)');
      final f = t.f;
      final upload = (await f.rows()).single;
      // The upload waits while the body edit is refused.
      await f.db.markOutboxQuarantined(
        upload['id'] as int,
        error: 'offline',
        failureCode: 'http_client_fatal',
        failureKind: 'fatal_immediate',
      );
      await f.service.updateMemoContent(
        await f.local('note'),
        'look again ![](${t.localUrl})',
      );
      f.failPatchStatus = 400;
      await f.sync();
      final failed = (await f.rows()).singleWhere(
        (row) => row['type'] == 'update_memo',
      );
      expect(failed['state'], AppDatabase.outboxStateQuarantined);
      f.writes.clear();

      await f.db.retryOutboxItem(upload['id'] as int);
      await f.sync();
      expect(f.remote['note']!['content'], 'look again ![]($hosted)');
      await f.service.retryOutboxErrors(memoUid: 'note');
      await f.sync();

      expect(f.bodiesSent, ['look again ![]($hosted)']);
      expect(f.remote['note']!['content'], 'look again ![]($hosted)');
      expect((await f.rows()).single['failure_code'], _supersededBody);
    });
  });
}
