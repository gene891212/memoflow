part of '../memos_api.dart';

mixin _MemosApiResources on _MemosApiBase, _MemosApiAuth {
  Future<AttachmentUploadSizeLimit> getAttachmentUploadSizeLimit() async {
    await _ensureServerHints();
    if (_routeAdapter.usesUsageLimits == true) {
      return _attachmentUploadSizeLimitFromUsage();
    }
    final limit = await getServerAttachmentUploadLimitMiB();
    if (limit.isKnown) {
      return AttachmentUploadSizeLimit.known(
        bytes: limit.value! * 1024 * 1024,
        source: _attachmentUploadSizeLimitSource(limit.source),
      );
    }
    return AttachmentUploadSizeLimit.unknown(
      _attachmentUploadSizeLimitUnknownReason(limit.unavailableReason),
    );
  }

  /// What the user has stored and the limits in effect for them. Only the
  /// user or an admin may read it.
  Future<UserUsage> getUserUsage({String? userName}) async {
    await _ensureServerHints();
    if (_routeAdapter.usesUsageLimits != true) {
      throw UnsupportedError('Usage limits are not available on this server');
    }
    final parent = await _resolveUserName(userName: userName);
    final response = await _dio.get(_restPath('$parent/usage'));
    return UserUsage.fromJson(_expectJsonMap(response.data));
  }

  /// 26.x keeps no `upload_size_limit_mb`: the size allowed for one file is
  /// part of the limits in effect for the user, and the instance setting
  /// behind them is readable by admins only.
  Future<AttachmentUploadSizeLimit>
  _attachmentUploadSizeLimitFromUsage() async {
    const source = AttachmentUploadSizeLimitSource.userUsageLimits;
    try {
      final bytes = (await getUserUsage()).limits.uploadBytes;
      return bytes == null
          ? const AttachmentUploadSizeLimit.unlimited(source: source)
          : AttachmentUploadSizeLimit.known(bytes: bytes, source: source);
    } on DioException catch (error) {
      return AttachmentUploadSizeLimit.unknown(
        _attachmentUploadSizeLimitUnknownReason(
          _unknownServerSettingValue(error).unavailableReason,
        ),
      );
    } on FormatException {
      return const AttachmentUploadSizeLimit.unknown(
        AttachmentUploadSizeLimitUnknownReason.invalidResponse,
      );
    }
  }

  Future<ServerSettingsSnapshot> getServerSettings() async {
    final memoLimit = await getServerMemoContentLimitBytes();
    final attachmentLimit = await getServerAttachmentUploadLimitMiB();
    return ServerSettingsSnapshot(
      memoContentLimitBytes: memoLimit,
      attachmentUploadLimitMiB: attachmentLimit,
    );
  }

  Future<ServerSettingValue<int>> getServerMemoContentLimitBytes() async {
    await _ensureServerHints();
    if (_usesCalendarRest) return const ServerSettingValue<int>.unsupported();
    return switch (_serverFlavor) {
      _ServerApiFlavor.v0_21 => const ServerSettingValue<int>.unsupported(),
      _ServerApiFlavor.v0_22 ||
      _ServerApiFlavor.v0_23 ||
      _ServerApiFlavor.v0_24 => _getMemoRelatedContentLimitBytes(
        path: 'api/v1/workspace/settings/MEMO_RELATED',
        source: ServerSettingSource.workspaceMemoRelatedSetting,
      ),
      _ServerApiFlavor.v0_25Plus ||
      _ServerApiFlavor.unknown => _getMemoRelatedContentLimitBytes(
        path: 'api/v1/instance/settings/MEMO_RELATED',
        source: ServerSettingSource.instanceMemoRelatedSetting,
      ),
    };
  }

  Future<ServerSettingValue<int>> getServerAttachmentUploadLimitMiB() async {
    await _ensureServerHints();
    if (_usesCalendarRest) return const ServerSettingValue<int>.unsupported();
    return switch (_serverFlavor) {
      _ServerApiFlavor.v0_21 => _getLegacyStatusAttachmentUploadLimitMiB(),
      _ServerApiFlavor.v0_22 ||
      _ServerApiFlavor.v0_23 ||
      _ServerApiFlavor.v0_24 => _getStorageUploadLimitMiB(
        path: 'api/v1/workspace/settings/STORAGE',
        source: ServerSettingSource.workspaceStorageSetting,
      ),
      _ServerApiFlavor.v0_25Plus ||
      _ServerApiFlavor.unknown => _getStorageUploadLimitMiB(
        path: 'api/v1/instance/settings/STORAGE',
        source: ServerSettingSource.instanceStorageSetting,
      ),
    };
  }

  Future<ServerSettingValue<int>> updateServerMemoContentLimitBytes(
    int bytes,
  ) async {
    if (bytes <= 0) {
      throw ArgumentError.value(
        bytes,
        'bytes',
        'Memo content length limit must be positive.',
      );
    }
    await _ensureServerHints();
    if (_usesCalendarRest) return const ServerSettingValue<int>.unsupported();
    return switch (_serverFlavor) {
      _ServerApiFlavor.v0_21 => const ServerSettingValue<int>.unsupported(),
      _ServerApiFlavor.v0_22 ||
      _ServerApiFlavor.v0_23 ||
      _ServerApiFlavor.v0_24 => _updateMemoRelatedContentLimitBytes(
        path: 'api/v1/workspace/settings/MEMO_RELATED',
        name: 'settings/MEMO_RELATED',
        source: ServerSettingSource.workspaceMemoRelatedSetting,
        bytes: bytes,
      ),
      _ServerApiFlavor.v0_25Plus ||
      _ServerApiFlavor.unknown => _updateMemoRelatedContentLimitBytes(
        path: 'api/v1/instance/settings/MEMO_RELATED',
        name: 'instance/settings/MEMO_RELATED',
        source: ServerSettingSource.instanceMemoRelatedSetting,
        bytes: bytes,
        updateMask: 'memo_related_setting.content_length_limit',
      ),
    };
  }

  Future<ServerSettingValue<int>> updateServerAttachmentUploadLimitMiB(
    int mebibytes,
  ) async {
    if (mebibytes <= 0) {
      throw ArgumentError.value(
        mebibytes,
        'mebibytes',
        'Attachment upload size limit must be positive.',
      );
    }
    await _ensureServerHints();
    if (_usesCalendarRest) return const ServerSettingValue<int>.unsupported();
    return switch (_serverFlavor) {
      _ServerApiFlavor.v0_21 => _updateLegacySystemAttachmentUploadLimitMiB(
        mebibytes,
      ),
      _ServerApiFlavor.v0_22 ||
      _ServerApiFlavor.v0_23 ||
      _ServerApiFlavor.v0_24 => _updateStorageUploadLimitMiB(
        path: 'api/v1/workspace/settings/STORAGE',
        name: 'settings/STORAGE',
        source: ServerSettingSource.workspaceStorageSetting,
        mebibytes: mebibytes,
      ),
      _ServerApiFlavor.v0_25Plus ||
      _ServerApiFlavor.unknown => _updateStorageUploadLimitMiB(
        path: 'api/v1/instance/settings/STORAGE',
        name: 'instance/settings/STORAGE',
        source: ServerSettingSource.instanceStorageSetting,
        mebibytes: mebibytes,
        updateMask: 'storage_setting.upload_size_limit_mb',
      ),
    };
  }

  Future<ServerSettingValue<int>>
  _getLegacyStatusAttachmentUploadLimitMiB() async {
    try {
      final response = await _dio.get('api/v1/status');
      final body = _expectJsonMap(response.data);
      return _serverSettingFromPositiveInt(
        body['maxUploadSizeMiB'] ?? body['max_upload_size_mib'],
        source: ServerSettingSource.legacySystemStatus,
      );
    } on DioException catch (error) {
      return _unknownServerSettingValue(error);
    } on FormatException {
      return const ServerSettingValue<int>.unavailable(
        unavailableReason: ServerSettingUnavailableReason.invalidResponse,
      );
    }
  }

  Future<ServerSettingValue<int>> _getStorageUploadLimitMiB({
    required String path,
    required ServerSettingSource source,
  }) async {
    try {
      final response = await _dio.get(path);
      final body = _expectJsonMap(response.data);
      final storageSetting = _extractServerSettingValue(
        body,
        camelKey: 'storageSetting',
        snakeKey: 'storage_setting',
      );
      return _serverSettingFromPositiveInt(
        storageSetting?['uploadSizeLimitMb'] ??
            storageSetting?['upload_size_limit_mb'],
        source: source,
      );
    } on DioException catch (error) {
      return _unknownServerSettingValue(error);
    } on FormatException {
      return const ServerSettingValue<int>.unavailable(
        unavailableReason: ServerSettingUnavailableReason.invalidResponse,
      );
    }
  }

  Future<ServerSettingValue<int>> _getMemoRelatedContentLimitBytes({
    required String path,
    required ServerSettingSource source,
  }) async {
    try {
      final response = await _dio.get(path);
      final body = _expectJsonMap(response.data);
      final memoRelatedSetting = _extractServerSettingValue(
        body,
        camelKey: 'memoRelatedSetting',
        snakeKey: 'memo_related_setting',
      );
      return _serverSettingFromPositiveInt(
        memoRelatedSetting?['contentLengthLimit'] ??
            memoRelatedSetting?['content_length_limit'],
        source: source,
      );
    } on DioException catch (error) {
      return _unknownServerSettingValue(error);
    } on FormatException {
      return const ServerSettingValue<int>.unavailable(
        unavailableReason: ServerSettingUnavailableReason.invalidResponse,
      );
    }
  }

  Future<ServerSettingValue<int>> _updateLegacySystemAttachmentUploadLimitMiB(
    int mebibytes,
  ) async {
    try {
      final response = await _dio.post(
        'api/v1/system/setting',
        data: <String, Object?>{
          'name': 'max-upload-size-mib',
          'value': mebibytes.toString(),
          'description': '',
        },
      );
      final body = _expectJsonMap(response.data);
      final value = body['value'] ?? body['maxUploadSizeMiB'] ?? mebibytes;
      return _serverSettingFromPositiveInt(
        value,
        source: ServerSettingSource.legacySystemSetting,
      );
    } on DioException catch (error) {
      return _unknownServerSettingValue(error);
    } on FormatException {
      return const ServerSettingValue<int>.unavailable(
        unavailableReason: ServerSettingUnavailableReason.invalidResponse,
      );
    }
  }

  Future<ServerSettingValue<int>> _updateStorageUploadLimitMiB({
    required String path,
    required String name,
    required ServerSettingSource source,
    required int mebibytes,
    String? updateMask,
  }) async {
    try {
      final response = await _dio.get(path);
      final body = _expectJsonMap(response.data);
      final payload = _serverSettingPayload(body);
      final storageSetting = Map<String, Object?>.from(
        _extractServerSettingValue(
              body,
              camelKey: 'storageSetting',
              snakeKey: 'storage_setting',
            ) ??
            const <String, Object?>{},
      );
      _setIntFieldPreservingStyle(
        storageSetting,
        camelKey: 'uploadSizeLimitMb',
        snakeKey: 'upload_size_limit_mb',
        value: mebibytes,
      );
      final data = Map<String, Object?>.from(payload);
      data['name'] = _readString(payload['name']).isNotEmpty
          ? payload['name']
          : name;
      _putServerSettingValue(
        data,
        camelKey: 'storageSetting',
        snakeKey: 'storage_setting',
        value: storageSetting,
      );
      final updated = await _dio.patch(
        path,
        queryParameters: _updateMaskQuery(updateMask),
        data: data,
      );
      final updatedBody = _expectJsonMap(updated.data);
      final updatedStorageSetting = _extractServerSettingValue(
        updatedBody,
        camelKey: 'storageSetting',
        snakeKey: 'storage_setting',
      );
      return _serverSettingFromPositiveInt(
        updatedStorageSetting?['uploadSizeLimitMb'] ??
            updatedStorageSetting?['upload_size_limit_mb'] ??
            mebibytes,
        source: source,
      );
    } on DioException catch (error) {
      return _unknownServerSettingValue(error);
    } on FormatException {
      return const ServerSettingValue<int>.unavailable(
        unavailableReason: ServerSettingUnavailableReason.invalidResponse,
      );
    }
  }

  Future<ServerSettingValue<int>> _updateMemoRelatedContentLimitBytes({
    required String path,
    required String name,
    required ServerSettingSource source,
    required int bytes,
    String? updateMask,
  }) async {
    try {
      final response = await _dio.get(path);
      final body = _expectJsonMap(response.data);
      final payload = _serverSettingPayload(body);
      final memoRelatedSetting = Map<String, Object?>.from(
        _extractServerSettingValue(
              body,
              camelKey: 'memoRelatedSetting',
              snakeKey: 'memo_related_setting',
            ) ??
            const <String, Object?>{},
      );
      _setIntFieldPreservingStyle(
        memoRelatedSetting,
        camelKey: 'contentLengthLimit',
        snakeKey: 'content_length_limit',
        value: bytes,
      );
      final data = Map<String, Object?>.from(payload);
      data['name'] = _readString(payload['name']).isNotEmpty
          ? payload['name']
          : name;
      _putServerSettingValue(
        data,
        camelKey: 'memoRelatedSetting',
        snakeKey: 'memo_related_setting',
        value: memoRelatedSetting,
      );
      final updated = await _dio.patch(
        path,
        queryParameters: _updateMaskQuery(updateMask),
        data: data,
      );
      final updatedBody = _expectJsonMap(updated.data);
      final updatedMemoRelatedSetting = _extractServerSettingValue(
        updatedBody,
        camelKey: 'memoRelatedSetting',
        snakeKey: 'memo_related_setting',
      );
      return _serverSettingFromPositiveInt(
        updatedMemoRelatedSetting?['contentLengthLimit'] ??
            updatedMemoRelatedSetting?['content_length_limit'] ??
            bytes,
        source: source,
      );
    } on DioException catch (error) {
      return _unknownServerSettingValue(error);
    } on FormatException {
      return const ServerSettingValue<int>.unavailable(
        unavailableReason: ServerSettingUnavailableReason.invalidResponse,
      );
    }
  }

  ServerSettingValue<int> _serverSettingFromPositiveInt(
    Object? value, {
    required ServerSettingSource source,
  }) {
    final normalized = _tryReadServerSettingInt(value);
    if (normalized == null) {
      return const ServerSettingValue<int>.unavailable(
        unavailableReason: ServerSettingUnavailableReason.invalidResponse,
      );
    }
    if (normalized <= 0) {
      return const ServerSettingValue<int>.unavailable(
        unavailableReason: ServerSettingUnavailableReason.nonPositiveLimit,
      );
    }
    return ServerSettingValue<int>.known(value: normalized, source: source);
  }

  int? _tryReadServerSettingInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) {
      final trimmed = value.trim();
      if (trimmed.isEmpty) return null;
      return int.tryParse(trimmed);
    }
    return null;
  }

  ServerSettingValue<int> _unknownServerSettingValue(DioException error) {
    final status = error.response?.statusCode;
    if (status == 401 || status == 403) {
      return const ServerSettingValue<int>.unavailable(
        unavailableReason: ServerSettingUnavailableReason.permissionDenied,
      );
    }
    if (status == 404 || status == 405) {
      return const ServerSettingValue<int>.unavailable(
        unavailableReason: ServerSettingUnavailableReason.endpointUnavailable,
      );
    }
    return const ServerSettingValue<int>.unavailable(
      unavailableReason: ServerSettingUnavailableReason.requestFailed,
    );
  }

  Map<String, dynamic> _serverSettingPayload(Map<String, dynamic> body) {
    return _readMap(body['setting']) ?? body;
  }

  Map<String, dynamic>? _extractServerSettingValue(
    Map<String, dynamic> body, {
    required String camelKey,
    required String snakeKey,
  }) {
    final payload = _serverSettingPayload(body);
    final direct = _readMap(payload[camelKey]) ?? _readMap(payload[snakeKey]);
    if (direct != null) return direct;

    final value = _readMap(payload['value']);
    final nested = _readMap(value?[camelKey]) ?? _readMap(value?[snakeKey]);
    if (nested != null) return nested;
    return _readMap(value?['value']);
  }

  void _setIntFieldPreservingStyle(
    Map<String, Object?> map, {
    required String camelKey,
    required String snakeKey,
    required int value,
  }) {
    if (map.containsKey(snakeKey) && !map.containsKey(camelKey)) {
      map[snakeKey] = value;
      return;
    }
    map[camelKey] = value;
  }

  void _putServerSettingValue(
    Map<String, Object?> payload, {
    required String camelKey,
    required String snakeKey,
    required Map<String, Object?> value,
  }) {
    if (payload.containsKey(snakeKey) && !payload.containsKey(camelKey)) {
      payload[snakeKey] = value;
      return;
    }
    payload[camelKey] = value;
  }

  Map<String, Object?>? _updateMaskQuery(String? updateMask) {
    final normalized = (updateMask ?? '').trim();
    if (normalized.isEmpty) return null;
    return <String, Object?>{
      'updateMask': normalized,
      'update_mask': normalized,
    };
  }

  AttachmentUploadSizeLimitSource _attachmentUploadSizeLimitSource(
    ServerSettingSource? source,
  ) {
    return switch (source) {
      ServerSettingSource.legacySystemStatus ||
      ServerSettingSource.legacySystemSetting ||
      null => AttachmentUploadSizeLimitSource.systemStatus,
      ServerSettingSource.workspaceStorageSetting =>
        AttachmentUploadSizeLimitSource.workspaceStorageSetting,
      ServerSettingSource.instanceStorageSetting =>
        AttachmentUploadSizeLimitSource.instanceStorageSetting,
      ServerSettingSource.workspaceMemoRelatedSetting ||
      ServerSettingSource.instanceMemoRelatedSetting =>
        AttachmentUploadSizeLimitSource.instanceStorageSetting,
    };
  }

  AttachmentUploadSizeLimitUnknownReason
  _attachmentUploadSizeLimitUnknownReason(
    ServerSettingUnavailableReason? reason,
  ) {
    return switch (reason) {
      ServerSettingUnavailableReason.localLibrary =>
        AttachmentUploadSizeLimitUnknownReason.localLibrary,
      ServerSettingUnavailableReason.permissionDenied =>
        AttachmentUploadSizeLimitUnknownReason.permissionDenied,
      ServerSettingUnavailableReason.endpointUnavailable ||
      ServerSettingUnavailableReason.unsupportedVersion =>
        AttachmentUploadSizeLimitUnknownReason.endpointUnavailable,
      ServerSettingUnavailableReason.invalidResponse =>
        AttachmentUploadSizeLimitUnknownReason.invalidResponse,
      ServerSettingUnavailableReason.nonPositiveLimit =>
        AttachmentUploadSizeLimitUnknownReason.nonPositiveLimit,
      ServerSettingUnavailableReason.requestFailed ||
      null => AttachmentUploadSizeLimitUnknownReason.requestFailed,
    };
  }

  Future<Attachment> createAttachment({
    required String attachmentId,
    required String filename,
    required String mimeType,
    required List<int> bytes,
    String? memoUid,
    void Function(int sentBytes, int totalBytes)? onSendProgress,
  }) async {
    _ensureWriteEnabled(MemosPilotWrite.attachments);
    await _ensureServerHints();
    if (_useLegacyMemos || _attachmentMode == _AttachmentApiMode.legacy) {
      return _createAttachmentLegacy(
        attachmentId: attachmentId,
        filename: filename,
        mimeType: mimeType,
        bytes: bytes,
        memoUid: memoUid,
        onSendProgress: onSendProgress,
      );
    }
    if (_attachmentMode == _AttachmentApiMode.resources) {
      return _createAttachmentCompat(
        attachmentId: attachmentId,
        filename: filename,
        mimeType: mimeType,
        bytes: bytes,
        memoUid: memoUid,
        onSendProgress: onSendProgress,
      );
    }
    return _createAttachmentModern(
      attachmentId: attachmentId,
      filename: filename,
      mimeType: mimeType,
      bytes: bytes,
      memoUid: memoUid,
      onSendProgress: onSendProgress,
    );
  }

  /// Uploads a file through `attachments:upload`, a chunk at a time, so
  /// that no single request carries the whole file.
  ///
  /// [readChunk] returns exactly `length` bytes of the file starting at
  /// `offset`. [onUploadStarted] reports the id of the server-side upload:
  /// pass it back as [resumeUploadId] to continue after a failure instead of
  /// starting again (the server keeps an unfinished upload for a limited
  /// time, and only a few of them for one user).
  Future<Attachment> uploadAttachmentChunked({
    required String attachmentId,
    required String filename,
    required String mimeType,
    required int totalSize,
    required Future<List<int>> Function(int offset, int length) readChunk,
    String? memoUid,
    String? resumeUploadId,
    void Function(String uploadId)? onUploadStarted,
    void Function(int sentBytes, int totalBytes)? onSendProgress,
  }) async {
    await _ensureServerHints();
    if (!supportsChunkedAttachmentUpload) {
      throw UnsupportedError('Chunked upload is not supported on this server');
    }
    _ensureWriteEnabled(MemosPilotWrite.chunkedUpload);
    if (totalSize < 0) {
      throw ArgumentError.value(totalSize, 'totalSize', 'must not be negative');
    }

    Future<_AttachmentUploadStep> send(Map<String, Object?> body) async {
      final response = await _dio.post(
        _restPath('attachments:upload'),
        data: body,
        options: _attachmentOptions(),
      );
      return _AttachmentUploadStep.fromJson(_expectJsonMap(response.data));
    }

    _AttachmentUploadStep? step;
    final resumeId = (resumeUploadId ?? '').trim();
    if (resumeId.isNotEmpty) {
      try {
        // No data and no finish: the server only reports how far it got.
        step = await send({'uploadId': resumeId, 'writeOffset': 0});
      } on DioException catch (error) {
        // Expired or lost in a server restart: nothing to continue.
        if (error.response?.statusCode != 404) rethrow;
      }
    }
    if (step == null) {
      step = await send({
        'spec': <String, Object?>{
          'attachment': <String, Object?>{
            'filename': filename,
            'type': mimeType,
            if (memoUid != null) 'memo': 'memos/$memoUid',
          },
          'attachmentId': attachmentId,
          'totalSize': totalSize,
        },
        'writeOffset': 0,
        if (totalSize == 0) 'finishWrite': true,
      });
      onUploadStarted?.call(step.uploadId);
    }

    final uploadId = step.uploadId;
    while (step!.attachment == null) {
      final committed = step.committedSize;
      final remaining = totalSize - committed;
      if (uploadId.isEmpty || committed < 0 || remaining < 0) {
        throw StateError(
          'The upload on the server does not match this file '
          '($committed of $totalSize bytes).',
        );
      }
      final limit = step.maxChunkSize > 0
          ? step.maxChunkSize
          : MemosApi.defaultAttachmentUploadChunkBytes;
      final length = remaining < limit ? remaining : limit;
      final body = <String, Object?>{
        'uploadId': uploadId,
        'writeOffset': committed,
      };
      if (length > 0) {
        final chunk = await readChunk(committed, length);
        if (chunk.length != length) {
          throw StateError(
            'Expected $length bytes at offset $committed, '
            'got ${chunk.length}.',
          );
        }
        body['data'] = base64Encode(chunk);
      }
      if (length == remaining) body['finishWrite'] = true;

      _AttachmentUploadStep next;
      try {
        next = await send(body);
      } on DioException catch (error) {
        // No answer at all: the server may or may not have the chunk. It
        // accepts the same bytes at the same offset once more without
        // writing them twice, so one identical resend is safe.
        if (error.response != null || error.type == DioExceptionType.cancel) {
          rethrow;
        }
        next = await send(body);
      }
      if (next.attachment == null &&
          (length == remaining || next.committedSize != committed + length)) {
        throw StateError(
          'The server did not accept $length bytes at offset $committed.',
        );
      }
      step = next;
      if (length > 0) onSendProgress?.call(committed + length, totalSize);
    }
    final attachment = step.attachment!;
    // A resumed upload is the server's, not this call's: make sure it was
    // the upload of this attachment.
    if (attachmentId.isNotEmpty && attachment.uid != attachmentId) {
      throw StateError(
        'Upload $uploadId created ${attachment.name}, '
        'not attachments/$attachmentId.',
      );
    }
    _attachmentMode = _AttachmentApiMode.attachments;
    return _normalizeAttachmentForServer(attachment);
  }

  Future<Attachment> _createAttachmentModern({
    required String attachmentId,
    required String filename,
    required String mimeType,
    required List<int> bytes,
    String? memoUid,
    void Function(int sentBytes, int totalBytes)? onSendProgress,
  }) async {
    final data = <String, Object?>{
      'filename': filename,
      'type': mimeType,
      'content': base64Encode(bytes),
      if (memoUid != null) 'memo': 'memos/$memoUid',
    };
    final response = await _dio.post(
      _restPath('attachments'),
      queryParameters: <String, Object?>{'attachmentId': attachmentId},
      data: data,
      options: _attachmentOptions(),
      onSendProgress: onSendProgress,
    );
    _attachmentMode = _AttachmentApiMode.attachments;
    final attachment = Attachment.fromJson(_expectJsonMap(response.data));
    return _normalizeAttachmentForServer(attachment);
  }

  Future<Attachment> _createAttachmentCompat({
    required String attachmentId,
    required String filename,
    required String mimeType,
    required List<int> bytes,
    String? memoUid,
    void Function(int sentBytes, int totalBytes)? onSendProgress,
  }) async {
    final data = <String, Object?>{
      'filename': filename,
      'type': mimeType,
      'content': base64Encode(bytes),
      if (memoUid != null) 'memo': 'memos/$memoUid',
    };
    final response = await _dio.post(
      'api/v1/resources',
      queryParameters: <String, Object?>{'resourceId': attachmentId},
      data: data,
      options: _attachmentOptions(),
      onSendProgress: onSendProgress,
    );
    _attachmentMode = _AttachmentApiMode.resources;
    final attachment = Attachment.fromJson(_expectJsonMap(response.data));
    return _normalizeAttachmentForServer(attachment);
  }

  Future<Attachment> getAttachment({required String attachmentUid}) async {
    await _ensureServerHints();
    if (_useLegacyMemos || _attachmentMode == _AttachmentApiMode.legacy) {
      return _getAttachmentLegacy(attachmentUid);
    }
    if (_attachmentMode == _AttachmentApiMode.resources) {
      return _getAttachmentCompat(attachmentUid);
    }
    return _getAttachmentModern(attachmentUid);
  }

  Future<Attachment> _getAttachmentModern(String attachmentUid) async {
    final response = await _dio.get(_restPath('attachments/$attachmentUid'));
    _attachmentMode = _AttachmentApiMode.attachments;
    final attachment = Attachment.fromJson(_expectJsonMap(response.data));
    return _normalizeAttachmentForServer(attachment);
  }

  Future<Attachment> _getAttachmentCompat(String attachmentUid) async {
    final response = await _dio.get('api/v1/resources/$attachmentUid');
    _attachmentMode = _AttachmentApiMode.resources;
    final attachment = Attachment.fromJson(_expectJsonMap(response.data));
    return _normalizeAttachmentForServer(attachment);
  }

  Future<void> deleteAttachment({required String attachmentName}) async {
    _ensureWriteEnabled(MemosPilotWrite.attachments);
    await _ensureServerHints();
    final attachmentUid = _normalizeAttachmentUid(attachmentName);
    if (_useLegacyMemos || _attachmentMode == _AttachmentApiMode.legacy) {
      await _deleteAttachmentLegacy(attachmentUid);
      return;
    }
    if (_attachmentMode == _AttachmentApiMode.resources) {
      await _deleteAttachmentCompat(attachmentUid);
      return;
    }
    await _deleteAttachmentModern(attachmentUid);
  }

  Future<void> _deleteAttachmentModern(String attachmentUid) async {
    await _dio.delete(_restPath('attachments/$attachmentUid'));
    _attachmentMode = _AttachmentApiMode.attachments;
  }

  Future<void> _deleteAttachmentCompat(String attachmentUid) async {
    await _dio.delete('api/v1/resources/$attachmentUid');
    _attachmentMode = _AttachmentApiMode.resources;
  }

  Future<void> _deleteAttachmentLegacy(String attachmentUid) async {
    final targetId = _tryParseLegacyResourceId(attachmentUid);
    if (targetId == null) {
      throw FormatException('Invalid legacy attachment id: $attachmentUid');
    }
    await _dio.delete('api/v1/resource/$targetId');
    _attachmentMode = _AttachmentApiMode.legacy;
  }

  Future<List<Attachment>> listMemoAttachments({
    required String memoUid,
  }) async {
    await _ensureServerHints();
    if (_attachmentMode == _AttachmentApiMode.legacy) {
      return const <Attachment>[];
    }
    if (_attachmentMode == _AttachmentApiMode.resources) {
      return _listMemoResources(memoUid);
    }
    if (_attachmentMode == _AttachmentApiMode.attachments) {
      return _listMemoAttachmentsModern(memoUid);
    }
    return _listMemoAttachmentsModern(memoUid);
  }

  Future<List<Attachment>> _listMemoAttachmentsModern(String memoUid) async {
    final response = await _dio.get(
      _restPath('memos/$memoUid/attachments'),
      queryParameters: const <String, Object?>{'pageSize': 1000},
    );
    _attachmentMode = _AttachmentApiMode.attachments;
    final body = _expectJsonMap(response.data);
    final list = body['attachments'];
    final attachments = <Attachment>[];
    if (list is List) {
      for (final item in list) {
        if (item is Map) {
          attachments.add(Attachment.fromJson(item.cast<String, dynamic>()));
        }
      }
    }
    return _normalizeAttachmentsForServer(attachments);
  }

  Future<List<Attachment>> _listMemoResources(String memoUid) async {
    final response = await _dio.get(
      'api/v1/memos/$memoUid/resources',
      queryParameters: const <String, Object?>{'pageSize': 1000},
    );
    _attachmentMode = _AttachmentApiMode.resources;
    final body = _expectJsonMap(response.data);
    final list = body['resources'];
    final attachments = <Attachment>[];
    if (list is List) {
      for (final item in list) {
        if (item is Map) {
          attachments.add(Attachment.fromJson(item.cast<String, dynamic>()));
        }
      }
    }
    return _normalizeAttachmentsForServer(attachments);
  }

  Future<void> setMemoAttachments({
    required String memoUid,
    required List<String> attachmentNames,
  }) async {
    _ensureWriteEnabled(MemosPilotWrite.attachments);
    await _ensureServerHints();
    if (_attachmentMode == _AttachmentApiMode.legacy) {
      await _setMemoAttachmentsLegacy(memoUid, attachmentNames);
      return;
    }
    if (_attachmentMode == _AttachmentApiMode.resources) {
      await _setMemoResources(memoUid, attachmentNames);
      return;
    }
    if (_attachmentMode == _AttachmentApiMode.attachments) {
      await _setMemoAttachmentsModern(memoUid, attachmentNames);
      return;
    }
    await _setMemoAttachmentsModern(memoUid, attachmentNames);
  }

  Future<void> _setMemoAttachmentsModern(
    String memoUid,
    List<String> attachmentNames,
  ) async {
    await _dio.patch(
      _restPath('memos/$memoUid/attachments'),
      data: <String, Object?>{
        'name': 'memos/$memoUid',
        'attachments': attachmentNames
            .map((n) => <String, Object?>{'name': n})
            .toList(growable: false),
      },
      options: _attachmentOptions(),
    );
    _attachmentMode = _AttachmentApiMode.attachments;
  }

  Future<void> _setMemoResources(
    String memoUid,
    List<String> attachmentNames,
  ) async {
    await _dio.patch(
      'api/v1/memos/$memoUid/resources',
      data: <String, Object?>{
        'name': 'memos/$memoUid',
        'resources': attachmentNames
            .map((n) => <String, Object?>{'name': n})
            .toList(growable: false),
      },
      options: _attachmentOptions(),
    );
    _attachmentMode = _AttachmentApiMode.resources;
  }

  Future<Attachment> _createAttachmentLegacy({
    required String attachmentId,
    required String filename,
    required String mimeType,
    required List<int> bytes,
    String? memoUid,
    void Function(int sentBytes, int totalBytes)? onSendProgress,
  }) async {
    final _ = [attachmentId, mimeType, memoUid];
    final formData = FormData.fromMap({
      'file': MultipartFile.fromBytes(bytes, filename: filename),
    });
    final response = await _dio.post(
      'api/v1/resource/blob',
      data: formData,
      options: _attachmentOptions(),
      onSendProgress: onSendProgress,
    );
    _attachmentMode = _AttachmentApiMode.legacy;
    return _attachmentFromLegacy(_expectJsonMap(response.data));
  }

  Future<Attachment> _getAttachmentLegacy(String attachmentUid) async {
    final targetId = _tryParseLegacyResourceId(attachmentUid);
    if (targetId == null) {
      throw FormatException('Invalid legacy attachment id: $attachmentUid');
    }
    final response = await _dio.get('api/v1/resource');
    final list = _readListPayload(response.data);
    for (final item in list) {
      if (item is Map) {
        final map = item.cast<String, dynamic>();
        if (_readInt(map['id']) == targetId) {
          return _attachmentFromLegacy(map);
        }
      }
    }
    throw StateError('Legacy attachment not found: $attachmentUid');
  }

  Future<void> _setMemoAttachmentsLegacy(
    String memoUid,
    List<String> attachmentNames,
  ) async {
    if (!_ensureLegacyMemoEndpointAllowed(
      'api/v1/memo',
      operation: 'set_memo_attachments_legacy',
    )) {
      throw StateError(
        'Legacy memo attachment endpoint is blocked for server flavor ${_serverFlavor.name}',
      );
    }
    final resourceIds = attachmentNames
        .map(_tryParseLegacyResourceId)
        .whereType<int>()
        .toSet()
        .toList(growable: false);

    await _dio.patch(
      'api/v1/memo/$memoUid',
      data: <String, Object?>{
        'id': _legacyMemoIdValue(memoUid),
        'resourceIdList': resourceIds,
      },
      options: _attachmentOptions(),
    );
    _attachmentMode = _AttachmentApiMode.legacy;
  }
}
