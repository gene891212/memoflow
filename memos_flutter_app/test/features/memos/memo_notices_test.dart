import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/api/memo_api_facade.dart';
import 'package:memos_flutter_app/data/api/memo_api_version.dart';
import 'package:memos_flutter_app/data/models/recycle_bin_item.dart';
import 'package:memos_flutter_app/features/memos/memo_delete_notice.dart';
import 'package:memos_flutter_app/features/memos/memo_write_notice.dart';
import 'package:memos_flutter_app/i18n/strings.g.dart';
import 'package:memos_flutter_app/state/memos/memo_sync_constraints.dart';

/// What the app tells the user before deleting a memo, and when a save or a
/// restore needs a write it does not send to the account's server yet.
void main() {
  setUp(() => LocaleSettings.setLocale(AppLocale.en));

  Future<BuildContext> pumpContext(WidgetTester tester) async {
    late BuildContext context;
    await tester.pumpWidget(
      TranslationProvider(
        child: MaterialApp(
          home: Builder(
            builder: (inner) {
              context = inner;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    return context;
  }

  const base =
      'It will be removed locally now and deleted on the server when online.';
  const direct = 'Its comments on the server will be deleted with it.';
  const threads =
      'Its comments on the server, with their replies and attachments, '
      'will be deleted with it.';

  for (final (version, expected) in <(MemoApiVersion, String)>[
    // No claim is made where the release's rule was not checked.
    (MemoApiVersion.v025, base),
    (MemoApiVersion.v029, base),
    // 0.30 deletes the memo's comments with it.
    (MemoApiVersion.v030, '$base\n\n$direct'),
    // 0.31 deletes the memo alone.
    (MemoApiVersion.v031, base),
    // The calendar releases delete the whole thread, attachments included.
    (MemoApiVersion.v2610, '$base\n\n$threads'),
    (MemoApiVersion.v26113, '$base\n\n$threads'),
  ]) {
    testWidgets('delete dialog on ${version.versionString}', (tester) async {
      final context = await pumpContext(tester);
      final api = MemoApiFacade.authenticated(
        baseUrl: Uri.parse('https://example.invalid'),
        personalAccessToken: 'fixture-only',
        version: version,
      );
      final message = deleteMemoConfirmMessage(
        context,
        api.deleteCascadesComments,
      );
      expect(message, expected);
      // The device keeps no count of a memo's comments: none is shown.
      expect(RegExp(r'\d').hasMatch(message), isFalse);
    });
  }

  testWidgets('a refused save or restore names the write and the server', (
    tester,
  ) async {
    final context = await pumpContext(tester);
    String? notice(MemoWriteNotAvailable write) => memoWriteNotAvailableNotice(
      context,
      MemoWriteNotAvailableError(write: write, serverVersion: '26.11.3'),
    );
    expect(
      notice(MemoWriteNotAvailable.attachments),
      'Attachments cannot be added, removed or restored on Memos 26.11.3 '
      'servers in this version of the app yet. Nothing was changed.',
    );
    expect(
      notice(MemoWriteNotAvailable.relations),
      'Linked memos cannot be changed on Memos 26.11.3 servers in this '
      'version of the app yet. Nothing was changed.',
    );
    expect(
      notice(MemoWriteNotAvailable.location),
      'Locations cannot be changed or restored on Memos 26.11.3 servers in '
      'this version of the app yet. Nothing was changed.',
    );
    // Any other failure is left to the caller's own message.
    expect(memoWriteNotAvailableNotice(context, StateError('other')), isNull);
    expect(
      memoWriteNotAvailableNotice(context, UnsupportedError('other')),
      isNull,
    );
  });

  // A restore that is refused leaves the entry in the bin, and says so:
  // the entry does not expire while it cannot be restored.
  for (final (locale, attachments, location, kept) in [
    (
      AppLocale.en,
      'This entry has attachments, and attachments cannot be restored on '
          'Memos 26.11.3 servers in this version of the app yet. Nothing was '
          'changed. The entry stays in the recycle bin and does not expire '
          'while it cannot be restored.',
      'This entry has a location, and locations cannot be restored on '
          'Memos 26.11.3 servers in this version of the app yet. Nothing was '
          'changed. The entry stays in the recycle bin and does not expire '
          'while it cannot be restored.',
      'Cannot be restored on this server yet \u00b7 Kept',
    ),
    (
      AppLocale.zhHantTw,
      '\u9019\u500b\u9805\u76ee\u5e36\u6709\u9644\u4ef6\uff0c\u800c\u6b64\u7248\u672c\u7684 App '
          '\u5c1a\u4e0d\u652f\u63f4\u5728 Memos 26.11.3 \u4f3a\u670d\u5668\u4e0a\u9084\u539f\u9644\u4ef6\u3002'
          '\u672a\u505a\u4efb\u4f55\u8b8a\u66f4\u3002\u9805\u76ee\u6703\u4fdd\u7559\u5728\u56de\u6536\u7ad9\uff0c'
          '\u5728\u7121\u6cd5\u9084\u539f\u671f\u9593\u4e0d\u6703\u904e\u671f\u3002',
      '\u9019\u500b\u9805\u76ee\u5e36\u6709\u4f4d\u7f6e\uff0c\u800c\u6b64\u7248\u672c\u7684 App '
          '\u5c1a\u4e0d\u652f\u63f4\u5728 Memos 26.11.3 \u4f3a\u670d\u5668\u4e0a\u9084\u539f\u4f4d\u7f6e\u3002'
          '\u672a\u505a\u4efb\u4f55\u8b8a\u66f4\u3002\u9805\u76ee\u6703\u4fdd\u7559\u5728\u56de\u6536\u7ad9\uff0c'
          '\u5728\u7121\u6cd5\u9084\u539f\u671f\u9593\u4e0d\u6703\u904e\u671f\u3002',
      '\u66ab\u6642\u7121\u6cd5\u5728\u6b64\u4f3a\u670d\u5668\u4e0a\u9084\u539f \u00b7 \u4fdd\u7559\u4e2d',
    ),
  ]) {
    testWidgets('a refused restore says the entry is kept (${locale.name})', (
      tester,
    ) async {
      LocaleSettings.setLocale(locale);
      final context = await pumpContext(tester);
      String? notice(MemoWriteNotAvailable write) =>
          memoRestoreNotAvailableNotice(
            context,
            MemoWriteNotAvailableError(write: write, serverVersion: '26.11.3'),
          );
      expect(notice(MemoWriteNotAvailable.attachments), attachments);
      expect(notice(MemoWriteNotAvailable.location), location);
      expect(
        memoRestoreNotAvailableNotice(context, StateError('other')),
        isNull,
      );

      RecycleBinItem entry({String? origin}) => RecycleBinItem(
        id: 1,
        type: RecycleBinItemType.memo,
        memoUid: 'memo101',
        summary: 'text',
        deletedTime: DateTime.utc(2026, 11, 1),
        expireTime: DateTime.utc(2026, 12, 1),
        payload: {'origin': ?origin},
      );
      // In the list, such an entry shows that it is kept where another
      // shows the date it expires on.
      expect(
        recycleBinEntryKeptNotice(
          context,
          entry(),
          restoreNotSent: MemoWriteNotAvailable.attachments,
        ),
        kept,
      );
      expect(
        recycleBinEntryKeptNotice(
          context,
          entry(),
          restoreNotSent: MemoWriteNotAvailable.location,
        ),
        kept,
      );
      expect(
        recycleBinEntryKeptNotice(context, entry(), restoreNotSent: null),
        isNull,
      );
      // An entry for a memo the server deleted says that, as before.
      expect(
        recycleBinEntryKeptNotice(
          context,
          entry(origin: RecycleBinItem.originRemoteDelete),
          restoreNotSent: MemoWriteNotAvailable.attachments,
        ),
        context.t.strings.legacy.msg_recycle_bin_deleted_on_server,
      );
    });
  }
}
