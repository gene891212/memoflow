/// What checking again with the server found, after a sync held back
/// because so much of the library was missing there at once, and the user
/// said those memos really were deleted. The layer that shows it picks the
/// words.
sealed class MassMissingCheck {
  const MassMissingCheck();
}

/// The memos missing on the server that a confirmation would move to the
/// recycle bin: each was read by name and not found, by the signed-in
/// author, and has nothing queued. [review] says how many; none when
/// [MassMissingReview.count] is 0.
final class MassMissingReady extends MassMissingCheck {
  const MassMissingReady(this.review, {this.changed = false});

  final MassMissingReview review;

  /// The confirmation was of a list that is no longer the server's: this is
  /// the check of the list as it is now, and nothing was moved.
  final bool changed;
}

/// The confirmation moved [moved] memos to the recycle bin.
final class MassMissingMoved extends MassMissingCheck {
  const MassMissingMoved(this.moved);

  final int moved;
}

/// Not so much of the library is missing any more: the sync did what it
/// does on its own, which moved [moved] memos to the recycle bin.
final class MassMissingNoLongerHeld extends MassMissingCheck {
  const MassMissingNoLongerHeld(this.moved);

  final int moved;
}

/// The server's answers could not be shown to be those of the signed-in
/// author, or its lists name nothing that proves it: nothing was moved.
final class MassMissingUnconfirmed extends MassMissingCheck {
  const MassMissingUnconfirmed();
}

/// No check ran: a sync was already running ([busy]), or the server could
/// not be read to the end. Nothing was moved.
final class MassMissingNotChecked extends MassMissingCheck {
  const MassMissingNotChecked({required this.busy});

  final bool busy;
}

/// The memos one check found missing on the server, and of them those a
/// confirmation moves. Holds for the sync worker that made it only, and only
/// while the server's lists still miss the same memos.
final class MassMissingReview {
  MassMissingReview({
    required this.owner,
    required Set<String> missing,
    required List<String> memoUids,
  }) : missing = Set.unmodifiable(missing),
       memoUids = List.unmodifiable(memoUids);

  /// The sync worker that made this review.
  final Object owner;

  /// Every memo of the library the lists left out when it was made.
  final Set<String> missing;

  /// The memos a confirmation moves to the recycle bin.
  final List<String> memoUids;

  int get count => memoUids.length;
}
