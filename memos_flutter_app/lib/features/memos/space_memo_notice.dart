import 'package:flutter/widgets.dart';

import '../../core/app_localization.dart';

String spaceMemoVisibilityLabel(BuildContext context) =>
    prefersTraditionalFor(context.appLanguage)
    ? '空間'
    : context.tr(zh: '空间', en: 'Space');

String spaceMemoEditNotice(BuildContext context) =>
    prefersTraditionalFor(context.appLanguage)
    ? '此 App 無法編輯空間筆記。'
    : context.tr(
        zh: '此 App 无法编辑空间笔记。',
        en: 'Space memos cannot be edited in this app.',
      );
