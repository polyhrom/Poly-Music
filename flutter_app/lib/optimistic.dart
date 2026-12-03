// What I just did on a profile, shown before the server confirms it: comments
// I've written and likes I've tapped. The request runs behind; on failure the
// change is rolled back and the caller shows a snackbar.
import 'package:flutter/foundation.dart';

import 'profile_model.dart';

class PendingComment {
  PendingComment(this.username, this.comment);
  /// Whose profile it's on.
  final String username;
  final ProfileComment comment;
}

/// My comments on their way to the server, newest first.
final ValueNotifier<List<PendingComment>> pendingComments = ValueNotifier(const []);

/// Comment id → liked, as I last tapped it.
final ValueNotifier<Map<int, bool>> commentLikesNow = ValueNotifier(const {});

final Listenable optimisticChanges = Listenable.merge([pendingComments, commentLikesNow]);

void addPending(PendingComment c) => pendingComments.value = [c, ...pendingComments.value];

void dropPending(PendingComment c) => pendingComments.value = [for (final x in pendingComments.value) if (x != c) x];

void setLikeNow(int id, bool? liked) {
  final m = {...commentLikesNow.value};
  liked == null ? m.remove(id) : m[id] = liked;
  commentLikesNow.value = m;
}

/// [server] comments of [username]'s profile with my pending ones on top (until
/// the server copy shows up) and my latest like taps applied.
List<ProfileComment> withOptimistic(String? username, List<ProfileComment> server) {
  final likes = commentLikesNow.value;
  final mine = [
    for (final p in pendingComments.value)
      if (p.username == username &&
          !server.any((s) => s.author.id == p.comment.author.id && s.text == p.comment.text && !s.at.isBefore(p.comment.at.subtract(const Duration(minutes: 1)))))
        p.comment,
  ];
  ProfileComment liked(ProfileComment c) {
    final l = likes[c.id];
    if (l == null || l == c.liked) return c;
    return ProfileComment(
      id: c.id,
      author: c.author,
      text: c.text,
      at: c.at,
      canDelete: c.canDelete,
      likes: c.likes + (l ? 1 : -1),
      liked: l,
    );
  }

  return [...mine, for (final c in server) liked(c)];
}
