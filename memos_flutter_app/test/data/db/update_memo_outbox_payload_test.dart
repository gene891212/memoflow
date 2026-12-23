import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/db/update_memo_outbox_payload.dart';
import 'package:memos_flutter_app/data/models/memo_location.dart';

void main() {
  const p = UpdateMemoOutboxPayload.build;

  test('a text edit records content as the only intent', () {
    final payload = p(
      uid: 'a',
      content: 'body',
      contentChanged: true,
      visibility: 'PRIVATE',
      updateTimeSec: 7,
    ).cast<String, dynamic>();
    expect(payload, {
      'uid': 'a',
      'intent_format': 1,
      'content': 'body',
      'content_changed': true,
      'visibility': 'PRIVATE',
      'visibility_changed': false,
      'update_time': 7,
    });
    expect(UpdateMemoOutboxPayload.recordsIntents(payload), isTrue);
    expect(UpdateMemoOutboxPayload.intendsContent(payload), isTrue);
    expect(UpdateMemoOutboxPayload.intendsVisibility(payload), isFalse);
    expect(UpdateMemoOutboxPayload.intendsPinned(payload), isFalse);
  });

  test('every payload that carries a flag names its format', () {
    for (final payload in [
      p(uid: 'a', content: 'body'),
      p(uid: 'a', visibility: 'PRIVATE'),
      p(uid: 'a', pinned: true),
      p(uid: 'a', content: 'body', pinned: true, pinnedChanged: true),
    ]) {
      expect(payload, containsPair('intent_format', 1), reason: '$payload');
    }
    expect(
      p(uid: 'a', pinned: true).cast<String, dynamic>(),
      containsPair('pinned_changed', false),
    );
  });

  test('metadata-only pin keeps its pre-intent shape', () {
    expect(p(uid: 'a', pinned: true, pinnedChanged: true, updateTimeSec: 1), {
      'uid': 'a',
      'pinned': true,
      'update_time': 1,
    });
  });

  test('location clear is explicit, untouched location is absent', () {
    const before = MemoLocation(placeholder: 'x', latitude: 1, longitude: 2);
    final clear = p(
      uid: 'a',
      locationChanged: true,
      includeLocationBaseline: true,
      locationBeforeEdit: before,
    );
    expect(clear, containsPair('location', null));
    expect(clear, containsPair('location_before_edit', before.toJson()));
    expect(p(uid: 'a'), isNot(contains('location')));
  });

  test('payloads without flags keep sending what they carry', () {
    final legacy = <String, dynamic>{
      'uid': 'a',
      'content': 'body',
      'visibility': 'PUBLIC',
      'pinned': true,
    };
    expect(UpdateMemoOutboxPayload.recordsIntents(legacy), isFalse);
    expect(UpdateMemoOutboxPayload.intendsContent(legacy), isTrue);
    expect(UpdateMemoOutboxPayload.intendsVisibility(legacy), isTrue);
    expect(UpdateMemoOutboxPayload.intendsPinned(legacy), isTrue);
    // Only some flags: an unflagged value is still treated as intended.
    final partial = {...legacy, 'intent_format': 1, 'content_changed': true};
    expect(UpdateMemoOutboxPayload.intendsVisibility(partial), isTrue);
    expect(UpdateMemoOutboxPayload.intendsPinned(partial), isTrue);
    expect(
      UpdateMemoOutboxPayload.intendsContent({
        ...partial,
        'content_changed': false,
      }),
      isFalse,
    );
  });

  test('flags of the previous build do not decide what is sent', () {
    // That build wrote the flags but sent every value of the task.
    final previousBuild = <String, dynamic>{
      'uid': 'a',
      'content': 'body',
      'content_changed': false,
      'visibility': 'PUBLIC',
      'visibility_changed': false,
      'pinned': true,
      'pinned_changed': false,
    };
    expect(UpdateMemoOutboxPayload.recordsIntents(previousBuild), isFalse);
    expect(UpdateMemoOutboxPayload.intendsContent(previousBuild), isTrue);
    expect(UpdateMemoOutboxPayload.intendsVisibility(previousBuild), isTrue);
    expect(UpdateMemoOutboxPayload.intendsPinned(previousBuild), isTrue);
    final unsent = UpdateMemoOutboxPayload.unsentFields(previousBuild);
    expect(
      [unsent.content, unsent.visibility, unsent.pinned],
      [true, true, true],
    );

    // Once its values were sent, the flags say what is left.
    final rest = UpdateMemoOutboxPayload.afterMemoWriteAcknowledged(
      {...previousBuild, 'sync_attachments': true},
      contentSent: true,
      visibilitySent: true,
      pinnedSent: true,
      locationSent: false,
      locationAcknowledged: true,
    );
    expect(UpdateMemoOutboxPayload.recordsIntents(rest), isTrue);
    expect(UpdateMemoOutboxPayload.intendsContent(rest), isFalse);
    expect(UpdateMemoOutboxPayload.intendsVisibility(rest), isFalse);
    expect(UpdateMemoOutboxPayload.intendsPinned(rest), isFalse);
    expect(UpdateMemoOutboxPayload.unsentFields(rest).syncAttachments, isTrue);
  });

  test('unsent fields of tasks add up; the later relation list wins', () {
    final first = UpdateMemoOutboxPayload.unsentFields(
      p(
        uid: 'a',
        content: 'body',
        contentChanged: true,
        visibility: 'PRIVATE',
        relations: [
          {'relatedMemoUid': 'old'},
        ],
      ).cast<String, dynamic>(),
    );
    final second = UpdateMemoOutboxPayload.unsentFields(
      p(
        uid: 'a',
        pinned: true,
        pinnedChanged: true,
        state: 'ARCHIVED',
        createTimeSec: 3,
        locationChanged: true,
        relations: [
          {'relatedMemoUid': 'new'},
        ],
        syncAttachments: true,
      ).cast<String, dynamic>(),
    );
    expect(first.isEmpty, isFalse);
    expect(const UpdateMemoUnsentFields().isEmpty, isTrue);
    expect(
      UpdateMemoOutboxPayload.unsentFields({
        'uid': 'a',
        'update_time': 1,
      }).isEmpty,
      isTrue,
    );
    final all = first.followedBy(second);
    expect(
      [
        all.content,
        all.visibility,
        all.pinned,
        all.state,
        all.createTime,
        all.location,
        all.syncAttachments,
      ],
      [true, false, true, true, true, true, true],
    );
    expect(all.relations, [
      {'relatedMemoUid': 'new'},
    ]);
    expect(second.followedBy(first).relations, [
      {'relatedMemoUid': 'old'},
    ]);
  });

  test('a carried snapshot can be turned into a field to send', () {
    final editorSave = p(
      uid: 'a',
      content: 'body',
      visibility: 'PRIVATE',
      visibilityChanged: true,
      pinned: false,
    ).cast<String, dynamic>();
    const content = UpdateMemoSnapshotField.content;
    const visibility = UpdateMemoSnapshotField.visibility;
    expect(UpdateMemoOutboxPayload.carriesUnsent(editorSave, content), isTrue);
    expect(UpdateMemoOutboxPayload.intends(editorSave, content), isFalse);
    expect(
      UpdateMemoOutboxPayload.carriesUnsent(editorSave, visibility),
      isFalse,
    );
    expect(UpdateMemoOutboxPayload.intends(editorSave, visibility), isTrue);

    final sending = UpdateMemoOutboxPayload.sendingCarried(editorSave, content);
    expect(sending, {...editorSave, 'content_changed': true});
    expect(UpdateMemoOutboxPayload.intendsContent(sending), isTrue);

    // Without a snapshot there is nothing to turn on.
    final pin = <String, dynamic>{'uid': 'a', 'pinned': true};
    expect(UpdateMemoOutboxPayload.carriesUnsent(pin, content), isFalse);
    expect(
      UpdateMemoOutboxPayload.carriesUnsent(
        pin,
        UpdateMemoSnapshotField.pinned,
      ),
      isFalse,
    );
  });

  test('a task queued behind another sends only the named fields, with the '
      'values the other carries and without its edit time', () {
    final editorSave = <String, dynamic>{
      ...p(
        uid: 'a',
        content: 'body',
        visibility: 'PUBLIC',
        visibilityChanged: true,
        pinned: true,
        state: 'ARCHIVED',
        createTimeSec: 5,
        updateTimeSec: 9,
        locationChanged: true,
        relations: const [],
        syncAttachments: true,
        hasPendingAttachments: true,
      ),
    };

    expect(
      UpdateMemoOutboxPayload.sendingCarriedAfter(editorSave, {
        UpdateMemoSnapshotField.content,
      }),
      {
        'uid': 'a',
        'intent_format': 1,
        'content': 'body',
        'content_changed': true,
        'visibility': 'PUBLIC',
        'visibility_changed': false,
        'pinned': true,
        'pinned_changed': false,
      },
    );
    // What the other task delivered itself stays on record.
    expect(
      UpdateMemoOutboxPayload.sendingCarriedAfter(
        {
          ...editorSave,
          'acknowledged_fields': ['visibility', 'state'],
        },
        {UpdateMemoSnapshotField.content},
      )['acknowledged_fields'],
      ['visibility'],
    );
    // A field the other task does not carry cannot be sent for it.
    expect(
      UpdateMemoOutboxPayload.sendingCarriedAfter(
        {
          'uid': 'a',
          'intent_format': 1,
          'content': 'x',
          'content_changed': false,
        },
        {UpdateMemoSnapshotField.content, UpdateMemoSnapshotField.pinned},
      ),
      {'uid': 'a', 'intent_format': 1, 'content': 'x', 'content_changed': true},
    );
  });

  test('flags of an earlier build are told apart from no flags', () {
    expect(
      UpdateMemoOutboxPayload.hasFlagsOfEarlierBuild({
        'uid': 'a',
        'content': 'x',
        'content_changed': false,
      }),
      isTrue,
    );
    expect(
      UpdateMemoOutboxPayload.hasFlagsOfEarlierBuild({
        'uid': 'a',
        'pinned': true,
      }),
      isFalse,
    );
    expect(
      UpdateMemoOutboxPayload.hasFlagsOfEarlierBuild(
        p(uid: 'a', content: 'x').cast<String, dynamic>(),
      ),
      isFalse,
    );
  });

  test('an acknowledged write leaves only the unsent work', () {
    final payload = <String, dynamic>{
      'uid': 'a',
      'content': 'body',
      'content_changed': true,
      'visibility': 'PRIVATE',
      'visibility_changed': false,
      'pinned': true,
      'pinned_changed': true,
      'state': 'ARCHIVED',
      'create_time': 1,
      'display_time': 1,
      'update_time': 2,
      'location': null,
      'location_before_edit': null,
      'relations': <Object>[],
      'sync_attachments': true,
    };
    final rest = UpdateMemoOutboxPayload.afterMemoWriteAcknowledged(
      payload,
      contentSent: true,
      visibilitySent: false,
      pinnedSent: true,
      locationSent: true,
      locationAcknowledged: true,
    );
    expect(rest, {
      'uid': 'a',
      'intent_format': 1,
      'content': 'body',
      'content_changed': false,
      'visibility': 'PRIVATE',
      'visibility_changed': false,
      'pinned': true,
      'pinned_changed': false,
      'acknowledged_fields': ['content', 'pinned'],
      'relations': <Object>[],
      'sync_attachments': true,
    });
    // A value this task delivered is not an unsent snapshot; one it only
    // carried still is.
    const content = UpdateMemoSnapshotField.content;
    const visibility = UpdateMemoSnapshotField.visibility;
    const pinned = UpdateMemoSnapshotField.pinned;
    expect(UpdateMemoOutboxPayload.carriesUnsent(rest, content), isFalse);
    expect(UpdateMemoOutboxPayload.carriesUnsent(rest, pinned), isFalse);
    expect(UpdateMemoOutboxPayload.carriesUnsent(rest, visibility), isTrue);
    // A payload acknowledged before deliveries were recorded reads as before.
    final unrecorded = {...rest}..remove('acknowledged_fields');
    expect(UpdateMemoOutboxPayload.carriesUnsent(unrecorded, content), isTrue);
    // A later acknowledgement adds to the record.
    expect(
      UpdateMemoOutboxPayload.afterMemoWriteAcknowledged(
        rest,
        contentSent: false,
        visibilitySent: true,
        pinnedSent: true,
        locationSent: false,
        locationAcknowledged: true,
      )['acknowledged_fields'],
      ['content', 'pinned', 'visibility'],
    );
    for (final intends in [
      UpdateMemoOutboxPayload.intendsContent,
      UpdateMemoOutboxPayload.intendsVisibility,
      UpdateMemoOutboxPayload.intendsPinned,
    ]) {
      expect(intends(rest), isFalse);
    }
    final unconfirmed = UpdateMemoOutboxPayload.afterMemoWriteAcknowledged(
      payload,
      contentSent: true,
      visibilitySent: false,
      pinnedSent: false,
      locationSent: true,
      locationAcknowledged: false,
    );
    expect(unconfirmed, containsPair('location', null));
    expect(unconfirmed['pinned_changed'], true);
    expect(
      UpdateMemoOutboxPayload.afterRelationsAcknowledged(rest),
      isNot(contains('relations')),
    );
  });
}
