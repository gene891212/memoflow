import 'dart:convert';

import '../models/memo_location.dart';

/// Payload format of a queued `update_memo` task.
///
/// A task records, per field, whether the user intended to change it. Keys:
///
/// * `content`, `visibility`, `pinned` may hold a snapshot of the pre-edit
///   value (the audience snapshot is needed to guard queued text on servers
///   whose audience can change underneath). The matching `*_changed` flag says
///   whether the field is part of the write.
/// * `intent_format` accompanies flags computed under these rules. A flagged
///   payload without it was queued by an earlier build, which sent every
///   value such a task carried whatever its flags said; a later task could
///   therefore rely on it. Such a payload keeps being sent whole.
/// * `acknowledged_fields` names the snapshots this task itself delivered.
///   Their values stay to guard the local draft while a later step of the
///   task is pending; they are not values still waiting to be sent.
/// * `state`, `create_time`/`display_time`, `update_time`, `location`,
///   `relations` are written only when intended. `location: null` is an
///   explicit clear; an absent key leaves the remote location untouched.
/// * `sync_attachments` rebinds the attachment list after the memo write;
///   `has_pending_attachments` defers that to the queued uploads.
/// * `content_before_edit` accompanies a body the user changed: the text the
///   edit started from. A body is not sent over a text the server changed
///   since (another device edited it); a task without it was queued by an
///   earlier build or by a path that knows no such text.
///
/// `update_time` is the local edit time of an accompanying change. It is never
/// a reason to send a request by itself.
final class UpdateMemoOutboxPayload {
  const UpdateMemoOutboxPayload._();

  static const String uidKey = 'uid';
  static const String intentFormatKey = 'intent_format';
  static const int intentFormat = 1;
  static const String contentKey = 'content';
  static const String contentChangedKey = 'content_changed';
  static const String contentBeforeEditKey = 'content_before_edit';
  static const String visibilityKey = 'visibility';
  static const String visibilityChangedKey = 'visibility_changed';
  static const String pinnedKey = 'pinned';
  static const String pinnedChangedKey = 'pinned_changed';
  static const String acknowledgedFieldsKey = 'acknowledged_fields';
  static const String stateKey = 'state';
  static const String createTimeKey = 'create_time';
  static const String displayTimeKey = 'display_time';
  static const String updateTimeKey = 'update_time';
  static const String locationKey = 'location';
  static const String locationBeforeEditKey = 'location_before_edit';
  static const String relationsKey = 'relations';
  static const String syncAttachmentsKey = 'sync_attachments';
  static const String hasPendingAttachmentsKey = 'has_pending_attachments';

  /// Also written by older builds; kept here so readers use one spelling.
  static const List<String> createTimeAliases = ['create_time', 'createTime'];
  static const List<String> displayTimeAliases = [
    'display_time',
    'displayTime',
  ];
  static const List<String> updateTimeAliases = ['update_time', 'updateTime'];

  /// Builds an explicit-intent payload.
  ///
  /// [content] and [visibility] are written as snapshots with their flags.
  /// [pinned] is written only when given; its flag is omitted for a
  /// metadata-only write (no [content]), where a present pin is the target.
  /// Every other field is written only when it is intended.
  static Map<String, Object?> build({
    required String uid,
    String? content,
    bool contentChanged = false,
    String? contentBeforeEdit,
    String? visibility,
    bool visibilityChanged = false,
    bool? pinned,
    bool pinnedChanged = false,
    String? state,
    int? createTimeSec,
    int? updateTimeSec,
    bool locationChanged = false,
    MemoLocation? location,
    bool includeLocationBaseline = false,
    MemoLocation? locationBeforeEdit,
    List<Map<String, dynamic>>? relations,
    bool syncAttachments = false,
    bool hasPendingAttachments = false,
  }) {
    // A metadata-only pin carries no flag and keeps its earlier shape.
    final flagsPinned = pinned != null && (content != null || !pinnedChanged);
    return <String, Object?>{
      uidKey: uid,
      if (content != null || visibility != null || flagsPinned)
        intentFormatKey: intentFormat,
      if (content != null) contentKey: content,
      if (content != null) contentChangedKey: contentChanged,
      if (content != null && contentChanged && contentBeforeEdit != null)
        contentBeforeEditKey: contentBeforeEdit,
      if (visibility != null) visibilityKey: visibility,
      if (visibility != null) visibilityChangedKey: visibilityChanged,
      if (pinned != null) pinnedKey: pinned,
      if (flagsPinned) pinnedChangedKey: pinnedChanged,
      if (state != null) stateKey: state,
      if (createTimeSec != null) createTimeKey: createTimeSec,
      if (createTimeSec != null) displayTimeKey: createTimeSec,
      if (locationChanged) locationKey: location?.toJson(),
      if (locationChanged && includeLocationBaseline)
        locationBeforeEditKey: locationBeforeEdit?.toJson(),
      if (relations != null) relationsKey: relations,
      if (syncAttachments) syncAttachmentsKey: true,
      if (hasPendingAttachments) hasPendingAttachmentsKey: true,
      if (updateTimeSec != null) updateTimeKey: updateTimeSec,
    };
  }

  /// Whether [payload]'s flags say which of its fields are still to be sent.
  static bool recordsIntents(Map<String, dynamic> payload) =>
      payload[intentFormatKey] == intentFormat;

  /// Whether [payload] carries a body or an audience and names no intent
  /// format: the snapshot of a build before field intents, or one written
  /// for a queue that keeps the guarded rules. A metadata-only write (a
  /// pin, a state, a time) never names a format and is not one.
  static bool isSnapshotWithoutFormat(Map<String, dynamic> payload) =>
      !payload.containsKey(intentFormatKey) &&
      (payload.containsKey(contentKey) || payload.containsKey(visibilityKey));

  static bool _flagged(
    Map<String, dynamic> payload,
    String valueKey,
    String flagKey,
  ) {
    if (!payload.containsKey(valueKey)) return false;
    // An earlier build's payload: its flags never decided what was sent.
    if (!recordsIntents(payload)) return true;
    // A metadata-only write names its target without a flag.
    if (!payload.containsKey(flagKey)) return true;
    return payload[flagKey] == true;
  }

  static bool intendsContent(Map<String, dynamic> payload) =>
      payload[contentKey] is String &&
      _flagged(payload, contentKey, contentChangedKey);

  static bool intendsVisibility(Map<String, dynamic> payload) =>
      payload[visibilityKey] is String &&
      _flagged(payload, visibilityKey, visibilityChangedKey);

  static bool intendsPinned(Map<String, dynamic> payload) =>
      payload[pinnedKey] is bool &&
      _flagged(payload, pinnedKey, pinnedChangedKey);

  /// The payload that remains after the memo write for [payload] was
  /// acknowledged. Sent fields stop being intents; snapshots stay so that a
  /// still-pending relation or attachment step keeps the local draft guarded.
  /// [locationAcknowledged] is false when a location was sent but its result
  /// could not be confirmed; then the location intent is kept.
  ///
  /// The result's flags say what is still unsent, also when [payload] came
  /// from an earlier build: every value such a payload carried was sent.
  /// [pinnedOwed] says the pin was to be written and was not; some servers
  /// write it apart from the rest of the memo.
  static Map<String, dynamic> afterMemoWriteAcknowledged(
    Map<String, dynamic> payload, {
    required bool contentSent,
    required bool visibilitySent,
    required bool pinnedSent,
    bool pinnedOwed = false,
    required bool locationSent,
    required bool locationAcknowledged,
  }) {
    final next = Map<String, dynamic>.from(payload);
    next[intentFormatKey] = intentFormat;
    if (contentSent) next[contentChangedKey] = false;
    if (visibilitySent) next[visibilityChangedKey] = false;
    if (pinnedSent) next[pinnedChangedKey] = false;
    if (pinnedOwed) next[pinnedChangedKey] = true;
    final acknowledged = <String>{
      ..._acknowledgedFields(payload),
      if (contentSent) contentKey,
      if (visibilitySent) visibilityKey,
      if (pinnedSent) pinnedKey,
    };
    if (acknowledged.isNotEmpty) {
      next[acknowledgedFieldsKey] = acknowledged.toList(growable: false);
    }
    next.remove(stateKey);
    for (final key in [
      ...createTimeAliases,
      ...displayTimeAliases,
      ...updateTimeAliases,
    ]) {
      next.remove(key);
    }
    if (locationSent && locationAcknowledged) {
      next.remove(locationKey);
      next.remove(locationBeforeEditKey);
    }
    return next;
  }

  /// The payload that remains after its relation write was acknowledged.
  static Map<String, dynamic> afterRelationsAcknowledged(
    Map<String, dynamic> payload,
  ) => Map<String, dynamic>.from(payload)..remove(relationsKey);

  /// The payload that remains after its attachment list was acknowledged.
  static Map<String, dynamic> afterAttachmentsAcknowledged(
    Map<String, dynamic> payload,
  ) => Map<String, dynamic>.from(payload)..remove(syncAttachmentsKey);

  /// The payload that remains once no upload of its memo is queued any
  /// more, or null when [payload] did not wait for one.
  ///
  /// A task that queued uploads leaves the attachment list, and marking the
  /// memo synced, to the last of them. With no upload queued, both keys
  /// would name work that nothing is going to do: the list was bound by the
  /// upload that went through, or the uploads were given up.
  ///
  /// With [attachmentListOwed], a file of the memo reached the server and
  /// the upload that was to write the list was given up: the list stays
  /// with this task.
  static Map<String, dynamic>? afterUploadsLeftQueue(
    Map<String, dynamic> payload, {
    bool attachmentListOwed = false,
  }) {
    final format = payload[intentFormatKey];
    if (payload[hasPendingAttachmentsKey] != true ||
        (format != null && format != intentFormat)) {
      return null;
    }
    final next = Map<String, dynamic>.from(payload)
      ..remove(hasPendingAttachmentsKey);
    if (!attachmentListOwed) next.remove(syncAttachmentsKey);
    return next;
  }

  /// A task that writes the attachment list of [uid] and nothing else.
  static Map<String, Object?> attachmentListOnly(String uid) =>
      <String, Object?>{
        uidKey: uid,
        intentFormatKey: intentFormat,
        syncAttachmentsKey: true,
      };

  /// The fields [payload] has not delivered yet. A payload of an earlier
  /// build owes every value it carries.
  static UpdateMemoUnsentFields unsentFields(Map<String, dynamic> payload) {
    final relations = payload[relationsKey];
    return UpdateMemoUnsentFields(
      content: intendsContent(payload),
      visibility: intendsVisibility(payload),
      pinned: intendsPinned(payload),
      state: payload[stateKey] is String,
      createTime: createTimeAliases.any(payload.containsKey),
      location: payload.containsKey(locationKey),
      relations: payload.containsKey(relationsKey)
          ? [
              if (relations is List)
                for (final relation in relations)
                  if (relation is Map) relation.cast<String, dynamic>(),
            ]
          : null,
      syncAttachments: payload[syncAttachmentsKey] == true,
    );
  }

  /// Whether [payload] carries flags of an earlier build. Such a payload is
  /// sent whole, and what it owes cannot be told from its flags.
  static bool hasFlagsOfEarlierBuild(Map<String, dynamic> payload) =>
      !recordsIntents(payload) &&
      snapshotFields.any((field) => payload.containsKey(field.flagKey));

  /// The snapshots the task of [payload] delivered itself.
  static Iterable<String> _acknowledgedFields(Map<String, dynamic> payload) {
    final fields = payload[acknowledgedFieldsKey];
    return fields is List ? fields.whereType<String>() : const [];
  }

  /// Whether [payload] carries a value of [field] that no request of its
  /// task has sent or is to send.
  static bool carriesUnsent(
    Map<String, dynamic> payload,
    UpdateMemoSnapshotField field,
  ) =>
      payload.containsKey(field.valueKey) &&
      !_flagged(payload, field.valueKey, field.flagKey) &&
      !_acknowledgedFields(payload).contains(field.valueKey);

  /// Whether [payload] is to send [field].
  static bool intends(
    Map<String, dynamic> payload,
    UpdateMemoSnapshotField field,
  ) => switch (field) {
    UpdateMemoSnapshotField.content => intendsContent(payload),
    UpdateMemoSnapshotField.visibility => intendsVisibility(payload),
    UpdateMemoSnapshotField.pinned => intendsPinned(payload),
  };

  /// [payload] sending the value of [field] it already carries.
  static Map<String, dynamic> sendingCarried(
    Map<String, dynamic> payload,
    UpdateMemoSnapshotField field,
  ) => Map<String, dynamic>.from(payload)..[field.flagKey] = true;

  /// A task to queue behind [payload] when its row can no longer change what
  /// is sent: it sends [fields] with the values [payload] carries and nothing
  /// else.
  ///
  /// The edit time of [payload] is left out. Tasks queued between the two
  /// may set a later one, which this task must not set back; no server
  /// family needs the time for the write to be valid.
  static Map<String, Object?> sendingCarriedAfter(
    Map<String, dynamic> payload,
    Set<UpdateMemoSnapshotField> fields,
  ) {
    final acknowledged = [
      for (final field in snapshotFields)
        if (payload.containsKey(field.valueKey) &&
            _acknowledgedFields(payload).contains(field.valueKey))
          field.valueKey,
    ];
    return <String, Object?>{
      uidKey: payload[uidKey],
      intentFormatKey: intentFormat,
      for (final field in snapshotFields)
        if (payload.containsKey(field.valueKey)) ...{
          field.valueKey: payload[field.valueKey],
          field.flagKey: fields.contains(field),
        },
      if (fields.contains(UpdateMemoSnapshotField.content) &&
          payload[contentBeforeEditKey] is String)
        contentBeforeEditKey: payload[contentBeforeEditKey],
      if (acknowledged.isNotEmpty) acknowledgedFieldsKey: acknowledged,
    };
  }

  static const List<UpdateMemoSnapshotField> snapshotFields =
      UpdateMemoSnapshotField.values;

  /// The values of [fields] as [payload] carries them: what a request that
  /// delivered those fields for the task of [payload] wrote.
  static Map<String, dynamic> valuesOf(
    Map<String, dynamic> payload,
    Iterable<UpdateMemoField> fields,
  ) => <String, dynamic>{
    for (final field in fields)
      for (final key in field.valueKeys)
        if (payload.containsKey(key)) key: payload[key],
  };

  /// What becomes of the task of [payload] once the server acknowledged
  /// [delivered] (see [valuesOf]) from a task queued after it. The server now
  /// holds a newer value of those fields; this task's value of them must
  /// never be sent, because no server family checks what a write replaces.
  /// The other fields of [payload] are not affected.
  ///
  /// A body, audience or pin that is given up stays in the payload as a
  /// snapshot that is not to be sent, exactly as after the task's own
  /// acknowledgement: while the task's other fields wait, it keeps guarding
  /// the local draft against a pull. Any other field loses its keys.
  ///
  /// Null when [payload] is not to send any of those fields.
  static UpdateMemoSuperseded? supersededBy(
    Map<String, dynamic> payload,
    Map<String, dynamic> delivered,
  ) {
    final format = payload[intentFormatKey];
    if (format != null && format != intentFormat) {
      // Its flags may mean something else: which fields it owes is unknown.
      return UpdateMemoField.values.any(
            (field) =>
                field._isIn(delivered) && field.keys.any(payload.containsKey),
          )
          ? const UpdateMemoSuperseded.unreadable()
          : null;
    }
    final shared = [
      for (final field in UpdateMemoField.values)
        if (field._isIn(delivered) && field._isOwedBy(payload)) field,
    ];
    if (shared.isEmpty) return null;
    final remaining = Map<String, dynamic>.from(payload);
    final givenUp = <String, dynamic>{uidKey: payload[uidKey]};
    final notToSend = <String>{};
    var differs = false;
    for (final field in shared) {
      for (final key in field.keys) {
        if (payload.containsKey(key)) givenUp[key] = payload[key];
      }
      differs =
          differs ||
          (field.isUserValue &&
              jsonEncode(field._valueIn(payload)) !=
                  jsonEncode(field._valueIn(delivered)));
      final snapshot = field._snapshot;
      if (snapshot == null) {
        field.keys.forEach(remaining.remove);
      } else {
        remaining[snapshot.flagKey] = false;
        notToSend.add(snapshot.valueKey);
      }
    }
    if (notToSend.isNotEmpty) {
      if (!recordsIntents(payload)) {
        // An earlier build's payload sends every snapshot it carries. From
        // here on its flags say so.
        for (final snapshot in snapshotFields) {
          if (remaining.containsKey(snapshot.valueKey) &&
              !notToSend.contains(snapshot.valueKey)) {
            remaining[snapshot.flagKey] = true;
          }
        }
        remaining[intentFormatKey] = intentFormat;
      }
      remaining[acknowledgedFieldsKey] = <String>{
        ..._acknowledgedFields(payload),
        ...notToSend,
      }.toList(growable: false);
    }
    return UpdateMemoSuperseded._(
      remaining: remaining,
      givenUp: givenUp,
      sendsNothing: unsentFields(remaining).isEmpty,
      differs: differs,
    );
  }
}

/// A field a queued `update_memo` task can write, with the payload keys that
/// belong to it.
enum UpdateMemoField {
  content(
    [UpdateMemoOutboxPayload.contentKey],
    otherKeys: [
      UpdateMemoOutboxPayload.contentChangedKey,
      UpdateMemoOutboxPayload.contentBeforeEditKey,
    ],
  ),
  visibility(
    [UpdateMemoOutboxPayload.visibilityKey],
    otherKeys: [UpdateMemoOutboxPayload.visibilityChangedKey],
  ),
  pinned(
    [UpdateMemoOutboxPayload.pinnedKey],
    otherKeys: [UpdateMemoOutboxPayload.pinnedChangedKey],
  ),
  state([UpdateMemoOutboxPayload.stateKey]),
  createTime([
    ...UpdateMemoOutboxPayload.createTimeAliases,
    ...UpdateMemoOutboxPayload.displayTimeAliases,
  ]),

  /// The edit time that accompanies another field. An older one is not sent
  /// after a newer one; it is not something the user would look for.
  updateTime(UpdateMemoOutboxPayload.updateTimeAliases, isUserValue: false),
  location(
    [UpdateMemoOutboxPayload.locationKey],
    otherKeys: [UpdateMemoOutboxPayload.locationBeforeEditKey],
  ),
  relations([UpdateMemoOutboxPayload.relationsKey]),

  /// Binds the memo's current local attachment list: the value is not in the
  /// payload, and a later binding wrote the same or a newer list.
  attachments([UpdateMemoOutboxPayload.syncAttachmentsKey], isUserValue: false);

  const UpdateMemoField(
    this.valueKeys, {
    List<String> otherKeys = const [],
    this.isUserValue = true,
  }) : _otherKeys = otherKeys;

  /// The keys that hold the value.
  final List<String> valueKeys;
  final List<String> _otherKeys;

  /// Whether a value of this field that was not sent is kept for the user to
  /// see.
  final bool isUserValue;

  /// Every payload key of the field.
  Iterable<String> get keys => valueKeys.followedBy(_otherKeys);

  UpdateMemoSnapshotField? get _snapshot => switch (this) {
    content => UpdateMemoSnapshotField.content,
    visibility => UpdateMemoSnapshotField.visibility,
    pinned => UpdateMemoSnapshotField.pinned,
    _ => null,
  };

  bool _isIn(Map<String, dynamic> delivered) => this == attachments
      ? delivered[UpdateMemoOutboxPayload.syncAttachmentsKey] == true
      : valueKeys.any(delivered.containsKey);

  bool _isOwedBy(Map<String, dynamic> payload) => switch (this) {
    content => UpdateMemoOutboxPayload.intendsContent(payload),
    visibility => UpdateMemoOutboxPayload.intendsVisibility(payload),
    pinned => UpdateMemoOutboxPayload.intendsPinned(payload),
    state => payload[UpdateMemoOutboxPayload.stateKey] is String,
    createTime => valueKeys.any((key) => payload[key] != null),
    updateTime || location || relations => valueKeys.any(payload.containsKey),
    attachments => payload[UpdateMemoOutboxPayload.syncAttachmentsKey] == true,
  };

  Object? _valueIn(Map<String, dynamic> payload) {
    for (final key in valueKeys) {
      if (payload[key] != null) return payload[key];
    }
    return null;
  }
}

/// The outcome of [UpdateMemoOutboxPayload.supersededBy] for one task.
final class UpdateMemoSuperseded {
  const UpdateMemoSuperseded._({
    required this.remaining,
    required this.givenUp,
    required this.sendsNothing,
    required this.differs,
  }) : unreadable = false;

  /// The payload's format is not known to this build. It is kept whole and
  /// must not be sent.
  const UpdateMemoSuperseded.unreadable()
    : remaining = const {},
      givenUp = const {},
      sendsNothing = true,
      differs = true,
      unreadable = true;

  /// The payload that no longer sends the given-up fields.
  final Map<String, dynamic> remaining;

  /// Those fields as the payload held them, with the memo's uid.
  final Map<String, dynamic> givenUp;

  /// Whether [remaining] has no field left to send.
  final bool sendsNothing;

  /// Whether a value in [givenUp] is not the one the server acknowledged.
  final bool differs;

  final bool unreadable;
}

/// The fields a payload can carry as a snapshot without sending them.
enum UpdateMemoSnapshotField {
  content(
    UpdateMemoOutboxPayload.contentKey,
    UpdateMemoOutboxPayload.contentChangedKey,
  ),
  visibility(
    UpdateMemoOutboxPayload.visibilityKey,
    UpdateMemoOutboxPayload.visibilityChangedKey,
  ),
  pinned(
    UpdateMemoOutboxPayload.pinnedKey,
    UpdateMemoOutboxPayload.pinnedChangedKey,
  );

  const UpdateMemoSnapshotField(this.valueKey, this.flagKey);

  final String valueKey;
  final String flagKey;
}

/// Fields that queued `update_memo` tasks have not delivered yet.
final class UpdateMemoUnsentFields {
  const UpdateMemoUnsentFields({
    this.content = false,
    this.visibility = false,
    this.pinned = false,
    this.state = false,
    this.createTime = false,
    this.location = false,
    this.relations,
    this.syncAttachments = false,
  });

  final bool content;
  final bool visibility;
  final bool pinned;
  final bool state;
  final bool createTime;
  final bool location;

  /// The relation list to set, or null when relations are not owed.
  final List<Map<String, dynamic>>? relations;
  final bool syncAttachments;

  bool get isEmpty =>
      !content &&
      !visibility &&
      !pinned &&
      !state &&
      !createTime &&
      !location &&
      relations == null &&
      !syncAttachments;

  /// These fields together with those of a [later] task.
  UpdateMemoUnsentFields followedBy(UpdateMemoUnsentFields later) =>
      UpdateMemoUnsentFields(
        content: content || later.content,
        visibility: visibility || later.visibility,
        pinned: pinned || later.pinned,
        state: state || later.state,
        createTime: createTime || later.createTime,
        location: location || later.location,
        relations: later.relations ?? relations,
        syncAttachments: syncAttachments || later.syncAttachments,
      );
}
