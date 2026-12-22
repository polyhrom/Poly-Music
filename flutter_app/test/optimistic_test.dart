import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/optimistic.dart';
import 'package:poly_music/profile_model.dart';

void main() {
  const me = ProfileUser(id: 7, name: 'Me');
  final t0 = DateTime(2026, 10, 15, 12);
  ProfileComment srv(int id, String text, {int likes = 0, bool liked = false}) =>
      ProfileComment(id: id, author: me, text: text, at: t0, likes: likes, liked: liked);

  setUp(() {
    pendingComments.value = const [];
    commentLikesNow.value = const {};
  });

  test('pending comment shows on top until the server copy arrives', () {
    final p = PendingComment('bob', ProfileComment(id: -1, author: me, text: 'hi', at: t0));
    addPending(p);
    expect(withOptimistic('bob', [srv(1, 'old')]).map((c) => c.id), [-1, 1]);
    expect(withOptimistic('alice', [srv(1, 'old')]).map((c) => c.id), [1]);
    expect(withOptimistic('bob', [srv(2, 'hi'), srv(1, 'old')]).map((c) => c.id), [2, 1]);
    dropPending(p);
    expect(withOptimistic('bob', const []), isEmpty);
  });

  test('like tap applies at once and is a no-op once the server agrees', () {
    setLikeNow(1, true);
    final c = withOptimistic('bob', [srv(1, 'x', likes: 2)]).single;
    expect((c.liked, c.likes), (true, 3));
    final agreed = withOptimistic('bob', [srv(1, 'x', likes: 3, liked: true)]).single;
    expect((agreed.liked, agreed.likes), (true, 3));
    setLikeNow(1, null);
    expect(withOptimistic('bob', [srv(1, 'x', likes: 2)]).single.liked, false);
  });
}
