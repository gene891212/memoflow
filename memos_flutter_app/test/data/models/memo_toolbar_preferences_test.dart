import 'package:flutter_test/flutter_test.dart';
import 'package:memos_flutter_app/data/models/memo_toolbar_preferences.dart';

const _previousDefaultsJson = {
  'topRow': [
    'bold',
    'italic',
    'strikethrough',
    'inlineCode',
    'list',
    'orderedList',
    'taskList',
    'quote',
    'underline',
    'highlight',
    'undo',
    'redo',
  ],
  'bottomRow': [
    'divider',
    'table',
    'cutParagraph',
    'todo',
    'heading1',
    'heading2',
    'heading3',
    'codeBlock',
    'inlineMath',
    'blockMath',
    'tag',
    'template',
    'attachment',
    'gallery',
    'link',
    'camera',
    'draftBox',
    'location',
  ],
  'hiddenActions': ['divider', 'table', 'cutParagraph', 'todo'],
};

void main() {
  test('upgrades the previous default and round-trips the new default', () {
    final migrated = MemoToolbarPreferences.fromJson(_previousDefaultsJson);
    expect(migrated, MemoToolbarPreferences.defaults);
    expect(MemoToolbarPreferences.fromJson(migrated.toJson()), migrated);
  });

  test('preserves customized visibility instead of migrating defaults', () {
    final parsed = MemoToolbarPreferences.fromJson({
      ..._previousDefaultsJson,
      'hiddenActions': ['divider', 'table', 'cutParagraph', 'todo', 'bold'],
    });
    expect(parsed.topRow.first, MemoToolbarActionId.bold);
    expect(parsed.hiddenActions, contains(MemoToolbarActionId.bold));
    expect(parsed.hiddenActions, isNot(contains(MemoToolbarActionId.quote)));
    expect(parsed.rowOf(MemoToolbarActionId.heading1), MemoToolbarRow.bottom);
  });

  test('preserves previous default rows with custom buttons', () {
    final button = MemoToolbarCustomButton(
      id: 'custom-format',
      label: 'Format',
      iconKey: 'hammer',
      insertContent: '# ',
    );
    final parsed = MemoToolbarPreferences.fromJson({
      ..._previousDefaultsJson,
      'customButtons': [button.toJson()],
    });
    expect(parsed.customButtons, [button]);
    expect(parsed.topRow.first, MemoToolbarActionId.bold);
    expect(parsed.hiddenActions, isNot(contains(MemoToolbarActionId.quote)));
  });

  test('falls back to defaults when json is missing', () {
    final parsed = MemoToolbarPreferences.fromJson(null);

    expect(parsed, MemoToolbarPreferences.defaults);
  });

  test('normalizes duplicate unknown and missing builtin actions', () {
    final parsed = MemoToolbarPreferences.fromJson({
      'topRow': ['bold', 'bold', 'unknown'],
      'bottomRow': ['tag', 'unknown'],
      'hiddenActions': ['tag', 'unknown'],
    });

    expect(parsed.topRow.first, MemoToolbarActionId.bold);
    expect(parsed.bottomRow.first, MemoToolbarActionId.tag);
    expect(parsed.hiddenActions, contains(MemoToolbarActionId.tag));
    expect(
      parsed.hiddenActions,
      containsAll(kMemoToolbarMigratedHiddenActions),
    );

    final allActions = <MemoToolbarActionId>{
      ...parsed.topRow,
      ...parsed.bottomRow,
    };
    expect(allActions, MemoToolbarActionId.values.toSet());
    expect(
      parsed.topRow.length + parsed.bottomRow.length,
      MemoToolbarActionId.values.length,
    );
  });

  test('uses new default layout for fresh installs', () {
    final parsed = MemoToolbarPreferences.fromJson(null);

    expect(
      parsed.visibleActionsForRow(MemoToolbarRow.top),
      <MemoToolbarActionId>[
        MemoToolbarActionId.heading1,
        MemoToolbarActionId.heading2,
        MemoToolbarActionId.heading3,
        MemoToolbarActionId.bold,
        MemoToolbarActionId.italic,
        MemoToolbarActionId.strikethrough,
        MemoToolbarActionId.list,
        MemoToolbarActionId.orderedList,
        MemoToolbarActionId.taskList,
        MemoToolbarActionId.codeBlock,
      ],
    );
    expect(
      parsed.visibleActionsForRow(MemoToolbarRow.bottom),
      containsAll(<MemoToolbarActionId>[
        MemoToolbarActionId.attachment,
        MemoToolbarActionId.gallery,
        MemoToolbarActionId.draftBox,
      ]),
    );
    expect(parsed.hiddenActions, containsAll(kMemoToolbarDefaultHiddenActions));
    expect(
      parsed.hiddenActions.contains(MemoToolbarActionId.draftBox),
      isFalse,
    );
  });

  test(
    'migrates newly added builtins into hidden toolbox for legacy users',
    () {
      final parsed = MemoToolbarPreferences.fromJson({
        'topRow': ['bold', 'list', 'underline'],
        'bottomRow': ['tag', 'template', 'attachment'],
        'hiddenActions': ['gallery'],
      });

      expect(
        parsed.visibleActionsForRow(MemoToolbarRow.top).take(3).toList(),
        <MemoToolbarActionId>[
          MemoToolbarActionId.bold,
          MemoToolbarActionId.list,
          MemoToolbarActionId.underline,
        ],
      );
      expect(
        parsed.visibleActionsForRow(MemoToolbarRow.bottom),
        containsAll(<MemoToolbarActionId>[
          MemoToolbarActionId.tag,
          MemoToolbarActionId.template,
          MemoToolbarActionId.attachment,
        ]),
      );
      expect(
        parsed.hiddenActions,
        containsAll(kMemoToolbarMigratedHiddenActions),
      );
      expect(
        parsed.hiddenActions.contains(MemoToolbarActionId.gallery),
        isTrue,
      );
    },
  );

  test('round-trips json and keeps restored builtin actions in prior row', () {
    final moved = MemoToolbarPreferences.defaults.moveAction(
      action: MemoToolbarActionId.link,
      targetRow: MemoToolbarRow.top,
      targetIndex: 1,
    );
    final hidden = moved.setHidden(MemoToolbarActionId.link, true);
    final restored = MemoToolbarPreferences.fromJson(
      hidden.toJson(),
    ).setHidden(MemoToolbarActionId.link, false);

    expect(restored.rowOf(MemoToolbarActionId.link), MemoToolbarRow.top);
    expect(restored.topRow[1], MemoToolbarActionId.link);
    expect(restored.hiddenActions.contains(MemoToolbarActionId.link), isFalse);
  });

  test('maps visible insertion slots while preserving hidden positions', () {
    final prefs = MemoToolbarPreferences.defaults.setHidden(
      MemoToolbarActionId.list,
      true,
    );

    expect(
      prefs.insertionIndexForVisibleSlot(
        row: MemoToolbarRow.top,
        visibleIndex: 1,
      ),
      1,
    );
    expect(prefs.hiddenActionsInOrder().take(2), [
      MemoToolbarActionId.inlineCode,
      MemoToolbarActionId.list,
    ]);
  });

  test('round-trips custom buttons and keeps hidden custom order', () {
    final customButton = MemoToolbarCustomButton(
      id: 'heading-1',
      label: 'H1',
      iconKey: 'hammer',
      insertContent: '# ',
    );

    final prefs = MemoToolbarPreferences.defaults
        .addCustomButton(customButton)
        .moveItem(
          item: customButton.itemId,
          targetRow: MemoToolbarRow.top,
          targetIndex: 1,
        );

    final parsed = MemoToolbarPreferences.fromJson(prefs.toJson());

    expect(parsed.customButtons, [customButton]);
    expect(parsed.rowOfItem(customButton.itemId), MemoToolbarRow.top);
    expect(parsed.hiddenItemIdsInOrder(), contains(customButton.itemId));
  });

  test('drops custom keys whose button payload is missing', () {
    final parsed = MemoToolbarPreferences.fromJson({
      'topRow': ['custom:missing'],
      'bottomRow': ['bold'],
      'hiddenActions': ['custom:missing'],
      'customButtons': const [],
    });

    expect(parsed.customButtons, isEmpty);
    expect(parsed.topRowItems.any((item) => item.isCustom), isFalse);
    expect(parsed.hiddenItemIds.any((item) => item.isCustom), isFalse);
  });
}
