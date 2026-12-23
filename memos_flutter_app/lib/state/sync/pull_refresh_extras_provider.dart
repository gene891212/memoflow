import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../memos/memo_engagement_provider.dart';
import '../settings/user_settings_provider.dart';

/// What a pull of the server reads again besides the memos (phase 7d, D2
/// and D3): the comments and likes of the memos on screen, and the
/// account's server Views (shortcuts up to 0.30). Another device's new or
/// changed comment, its like and its new View change nothing the memo sync
/// reads, so without this they showed only after the app started again.
///
/// Pull-to-refresh uses [refresh]; the read a server event asks for (0.31
/// and 26.x) uses the lighter [refreshAfterServerEvent]. A sync started for
/// any other reason uses neither, so its requests stay as they were.
final pullRefreshExtrasProvider = Provider<PullRefreshExtras>(
  PullRefreshExtras._,
);

class PullRefreshExtras {
  PullRefreshExtras._(this._ref);

  final Ref _ref;

  /// Reads them again. The View list is read again only while something
  /// shows it, each memo's comments and likes only while the memo is on
  /// screen (any other memo reads them once when it is shown again). Errors
  /// stay where they always showed: in the comment panel and the View list.
  Future<void> refresh() async {
    _ref.invalidate(shortcutsProvider);
    await _ref
        .read(memoEngagementLiveRefreshRegistryProvider)
        .refreshAfterPull(_ref);
  }

  /// After the read a server event asks for. The event names no memo and a
  /// busy server has the app read up to every 15 seconds, so this reads only
  /// the View list (while something shows it) and the comments and likes of
  /// the memos whose comment panel is open; cards keep what they read.
  Future<void> refreshAfterServerEvent() async {
    _ref.invalidate(shortcutsProvider);
    await _ref
        .read(memoEngagementLiveRefreshRegistryProvider)
        .refreshOpenPanels(_ref);
  }
}
