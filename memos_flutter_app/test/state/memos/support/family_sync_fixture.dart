import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/application/attachments/attachment_preprocessor.dart';
import 'package:memos_flutter_app/application/sync/sync_types.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memos_api.dart';
import 'package:memos_flutter_app/data/db/app_database.dart';
import 'package:memos_flutter_app/data/logs/sync_queue_progress_tracker.dart';
import 'package:memos_flutter_app/data/logs/sync_status_tracker.dart';
import 'package:memos_flutter_app/data/models/account.dart';
import 'package:memos_flutter_app/data/models/instance_profile.dart';
import 'package:memos_flutter_app/data/models/local_memo.dart';
import 'package:memos_flutter_app/data/models/user.dart';
import 'package:memos_flutter_app/data/repositories/image_bed_settings_repository.dart';
import 'package:memos_flutter_app/state/memos/memo_mutation_service.dart';
import 'package:memos_flutter_app/state/memos/memo_timeline_provider.dart';
import 'package:memos_flutter_app/state/memos/memos_providers.dart';
import 'package:memos_flutter_app/state/system/database_provider.dart';
import 'package:memos_flutter_app/state/system/session_provider.dart';

import '../../../test_support.dart';
import 'memos_family_server.dart';

/// The app's sync worker and its database against one [MemosFamilyServer],
/// signed in as the server's owner under the name that release gives a user.
class FamilySyncFixture {
  FamilySyncFixture._(this.server, this.dbName);

  final MemosFamilyServer server;
  final String dbName;
  late AppDatabase db;
  late MemosApi api;
  late Account account;
  late ProviderContainer container;
  late RemoteSyncController controller;

  /// The clock the worker reads when it spaces out its exact reads.
  DateTime now = DateTime.utc(2026, 12, 1, 8);

  /// The account name the app holds; the server's own name for the owner
  /// unless a test sets another before [restart].
  late String accountUserName = server.ownerName;

  MemosFamily get family => server.family;

  MemoMutationService get service =>
      container.read(memoMutationServiceProvider);

  MemoTimelineService get timeline =>
      container.read(memoTimelineServiceProvider);

  /// Whether upload tasks get as far as the API: a test of attachments
  /// asks for it; in every other test an upload that starts is a failure.
  bool attachmentWork = false;

  static Future<FamilySyncFixture> start(
    MemosFamily family, {
    String? ownerUsername,
    bool attachmentWork = false,
  }) async {
    final server = await MemosFamilyServer.start(family);
    if (ownerUsername != null) server.ownerUsername = ownerUsername;
    final f = FamilySyncFixture._(server, uniqueDbName('family_sync'))
      ..attachmentWork = attachmentWork;
    f._open();
    addTearDown(() async {
      f.controller.dispose();
      f.container.dispose();
      await f.db.close();
      await deleteTestDatabase(f.dbName);
    });
    return f;
  }

  /// The app is closed and opened again: only the database survives.
  Future<void> restart() async {
    controller.dispose();
    container.dispose();
    await db.close();
    _open();
  }

  void _open() {
    db = AppDatabase(dbName: dbName);
    final account = this.account = Account(
      key: 'fixture',
      baseUrl: server.baseUrl,
      personalAccessToken: 'fixture-only',
      user: User(
        name: accountUserName,
        username: server.ownerUsername,
        displayName: 'Alice',
        avatarUrl: '',
        description: '',
      ),
      instanceProfile: InstanceProfile(
        version: family.server,
        mode: '',
        instanceUrl: '',
        owner: '',
      ),
    );
    api = MemoApiFacade.authenticated(
      baseUrl: server.baseUrl,
      personalAccessToken: 'fixture-only',
      version: family.api,
      serverVersion: family.server,
    );
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        memosApiProvider.overrideWithValue(api),
        appSessionProvider.overrideWith((_) => _Session(account)),
        memoTimelineServiceProvider.overrideWith(
          (ref) => MemoTimelineService(
            db: db,
            account: account,
            triggerSync: () async {},
          ),
        ),
      ],
    );
    controller = RemoteSyncController(
      db: db,
      api: api,
      currentUserName: accountUserName,
      syncStatusTracker: SyncStatusTracker(),
      syncQueueProgressTracker: SyncQueueProgressTracker(),
      imageBedRepository: ImageBedSettingsRepository(
        const FlutterSecureStorage(),
        accountKey: 'fixture',
      ),
      attachmentPreprocessor: attachmentWork
          ? _UnchangedAttachment()
          : _NoAttachmentWork(),
      clock: () => now,
    );
  }

  Future<MemoSyncResult> sync() =>
      HttpOverrides.runWithHttpOverrides(controller.syncNow, RealHttp());

  Future<LocalMemo?> local(String uid) async {
    final row = await db.getMemoByUid(uid);
    return row == null ? null : LocalMemo.fromDb(row);
  }

  /// The recycle-bin entries of memos, newest first.
  Future<List<Map<String, dynamic>>> recycledMemos() async => [
    for (final row in await db.listRecycleBinItems())
      if (row['item_type'] == 'memo') row,
  ];

  Future<Map<String, dynamic>?> recycled(String uid) async {
    for (final row in await recycledMemos()) {
      if (row['memo_uid'] == uid) {
        return (jsonDecode(row['payload_json'] as String) as Map)
            .cast<String, dynamic>();
      }
    }
    return null;
  }

  /// The exact reads of single memos since the last call, by uid.
  List<String> takeMemoReads() {
    final uids = [
      for (final read in server.memoReads) read.path.split('/').last,
    ];
    server.requests.clear();
    return uids;
  }
}

class _Session extends AppSessionController {
  _Session(Account account)
    : _account = account,
      super(
        AsyncValue.data(
          AppSessionState(accounts: [account], currentKey: account.key),
        ),
      );

  final Account _account;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  String resolveEffectiveServerVersionForAccount({required Account account}) =>
      _account.instanceProfile.version;
}

/// Hands the file on as it is.
class _UnchangedAttachment implements AttachmentPreprocessor {
  @override
  Future<AttachmentPreprocessResult> preprocess(
    AttachmentPreprocessRequest request,
  ) async => AttachmentPreprocessResult(
    filePath: request.filePath,
    filename: request.filename,
    mimeType: request.mimeType,
    size: File(request.filePath).lengthSync(),
  );
}

class _NoAttachmentWork implements AttachmentPreprocessor {
  @override
  Future<AttachmentPreprocessResult> preprocess(
    AttachmentPreprocessRequest request,
  ) async => fail('No attachment work is expected');
}
