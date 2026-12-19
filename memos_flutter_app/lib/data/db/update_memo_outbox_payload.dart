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
  static Map<String, dynamic> afterMemoWriteAcknowledged(
    Map<String, dynamic> payload, {
    required bool contentSent,
    required bool visibilitySent,
    required bool pinnedSent,
    required bool locationSent,
    required bool locationAcknowledged,
  }) {
    final next = Map<String, dynamic>.from(payload);
    next[intentFormatKey] = intentFormat;
    if (contentSent) next[contentChangedKey] = false;
    if (visibilitySent) next[visibilityChangedKey] = false;
    if (pinnedSent) next[pinnedChangedKey] = false;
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
      if (acknowledged.isNotEmpty) acknowledgedFieldsKey: acknowledged,
    };
  }

  static const List<UpdateMemoSnapshotField> snapshotFields =
      UpdateMemoSnapshotField.values;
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
