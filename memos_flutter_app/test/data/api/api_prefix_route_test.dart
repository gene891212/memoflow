import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memos_api.dart';
import 'package:memos_flutter_app/data/models/user_setting.dart';

import 'support/fake_memos_rest_server.dart';

/// Every in-scope memo, relation, comment, attachment, user-setting and View
/// call, in the form each family accepts.
Future<void> _exerciseInScopeCalls(MemosApi api) async {
  await api.listMemos(pageSize: 10, state: 'NORMAL');
  await api.getMemo(memoUid: 'one');
  await api.createMemo(memoId: 'created', content: 'text');
  await api.listMemoComments(memoUid: 'one');
  await api.createMemoComment(memoUid: 'one', content: 'reply');
  await api.listMemoRelations(memoUid: 'one');
  await api.setMemoRelations(memoUid: 'one', relations: const []);
  await api.listMemoReactions(memoUid: 'one');
  await api.listMemoAttachments(memoUid: 'one');
  await api.setMemoAttachments(
    memoUid: 'one',
    attachmentNames: const ['attachments/file'],
  );
  await api.createAttachment(
    attachmentId: 'file',
    filename: 'a.txt',
    mimeType: 'text/plain',
    bytes: const [1, 2, 3],
  );
  await api.getAttachment(attachmentUid: 'file');
  await api.deleteAttachment(attachmentName: 'attachments/file');
  await api.getUser(name: 'users/demo');
  await api.getUserGeneralSetting(userName: 'users/demo');
  await api.updateUserGeneralSetting(
    userName: 'users/demo',
    setting: const UserGeneralSetting(locale: 'en'),
    updateMask: const ['locale'],
  );
  final views = await api.listShortcuts(userName: 'users/demo');
  final created = await api.createShortcut(
    userName: 'users/demo',
    title: 'New',
    filter: 'pinned',
  );
  await api.updateShortcut(
    userName: 'users/demo',
    shortcut: views.single,
    title: 'Renamed',
    filter: 'pinned == true',
  );
  await api.deleteShortcut(userName: 'users/demo', shortcut: created);
}

void main() {
  for (final reported in kCalendarFixtureServerVersions) {
    test(
      '$reported sends no in-scope request to the removed /api/v1',
      () async {
        final server = await FakeMemosRestServer.start(
          reported,
          fixtureAnyRoute,
        );
        addTearDown(server.close);

        await _exerciseInScopeCalls(
          server.api(writes: const MemosPilotWrites.all()),
        );

        expect(server.goneRequests, isEmpty);
        expect(
          server.requests.where((r) => !r.path.startsWith('/api/')),
          isEmpty,
        );
        expect(server.requests, isNotEmpty);
      },
    );
  }

  for (final reported in ['0.30.0', '0.31.0']) {
    test('$reported keeps every in-scope request under /api/v1', () async {
      final server = await FakeMemosRestServer.start(reported, fixtureAnyRoute);
      addTearDown(server.close);
      final api = server.api(writes: const MemosPilotWrites.all());

      await _exerciseInScopeCalls(api);
      await api.updateMemo(memoUid: 'one', content: 'edited');
      await api.deleteMemo(memoUid: 'one');

      expect(
        server.requests.where((r) => !r.path.startsWith('/api/v1/')),
        isEmpty,
      );
    });
  }

  test('the 26.x fixture answers 410 Gone under /api/v1', () async {
    final server = await FakeMemosRestServer.start('26.11.3', fixtureAnyRoute);
    addTearDown(server.close);
    final client = HttpClient();
    addTearDown(client.close);

    final request = await client.getUrl(server.baseUrl.resolve('api/v1/memos'));
    final response = await request.close();
    await response.drain<void>();

    expect(response.statusCode, HttpStatus.gone);
    expect(server.goneRequests.single.line, 'GET /api/v1/memos');
  });
}
