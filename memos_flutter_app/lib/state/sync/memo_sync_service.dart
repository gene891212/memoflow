import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'local_sync_controller.dart';
import '../memos/mass_missing_check.dart';
import '../memos/memos_providers.dart'
    show RemoteSyncController, syncControllerProvider;

export '../memos/mass_missing_check.dart';

/// Application-facing memo sync runners.
typedef LocalMemoSyncRunner = LocalSyncController;
typedef RemoteMemoSyncRunner = RemoteSyncController;

class MemoBridgeService {
  MemoBridgeService(this._controller);

  final LocalSyncController _controller;

  Future<BridgeBulkPushResult> pushAllMemosToBridge({
    bool includeArchived = true,
  }) {
    return _controller.pushAllMemosToBridge(includeArchived: includeArchived);
  }
}

final memoBridgeServiceProvider = Provider<MemoBridgeService?>((ref) {
  final controller = ref.read(syncControllerProvider.notifier);
  if (controller is LocalSyncController) {
    return MemoBridgeService(controller);
  }
  return null;
});

/// Checks, and on the user's word moves, the memos a memo sync held back
/// because so many were missing on the server at once.
abstract interface class MassMissingDeleteConfirmer {
  /// Reads the server again and says how many memos a confirmation moves.
  /// Moves nothing.
  Future<MassMissingCheck> check();

  /// Moves the memos of [review] the user confirmed, when the server still
  /// misses exactly what it did; otherwise checks again and moves nothing.
  Future<MassMissingCheck> confirm(MassMissingReview review);
}

class _RemoteMassMissingDeleteConfirmer implements MassMissingDeleteConfirmer {
  _RemoteMassMissingDeleteConfirmer(this._controller);

  final RemoteSyncController _controller;

  @override
  Future<MassMissingCheck> check() => _controller.checkMassMissingDeletes();

  @override
  Future<MassMissingCheck> confirm(MassMissingReview review) =>
      _controller.confirmMassMissingDeletes(review);
}

/// The confirmer of the account's server sync; null for a local library.
final massMissingDeleteConfirmerProvider =
    Provider<MassMissingDeleteConfirmer?>((ref) {
      final controller = ref.watch(syncControllerProvider.notifier);
      if (controller is RemoteSyncController) {
        return _RemoteMassMissingDeleteConfirmer(controller);
      }
      return null;
    });
