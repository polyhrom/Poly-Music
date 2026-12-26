import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/profile_model.dart';
import 'package:poly_music/social.dart' show profileFromServer;

/// Profile.toJson must be the exact inverse of Profile.fromJson: the phone uploads
/// this JSON and other people's apps parse it back.
void main() {
  test('profile round-trips through JSON', () {
    final p = Profile.demo();
    final j = jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>;
    final q = Profile.fromJson(j);
    expect(jsonEncode(q.toJson()), jsonEncode(p.toJson()));
    expect(q.name, p.name);
    expect(q.showcase?.length, p.showcase?.length);
    expect(q.showcase?.first.title, p.showcase?.first.title);
    expect(q.stats?.hours, p.stats?.hours);
    expect(q.stats?.topArtists.length, p.stats?.topArtists.length);
    expect(q.playlists?.first.artworks, p.playlists?.first.artworks);
    expect(q.friends?.first.username, p.friends?.first.username);
    expect(q.comments?.length, p.comments?.length);
    expect(q.activity?.kind, p.activity?.kind);
    expect(q.joinedAt, p.joinedAt);
    expect(q.friendState, p.friendState);
  });

  test('null sections stay null', () {
    const p = Profile(id: 1, name: 'x');
    final q = Profile.fromJson(jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>);
    expect(q.showcase, isNull);
    expect(q.stats, isNull);
    expect(q.playlists, isNull);
    expect(q.friends, isNull);
  });

  test('ProfileArtist avatar round-trips', () {
    const p = Profile(
      id: 1,
      name: 'x',
      followedArtists: [ProfileArtist(source: 'youtube', name: 'A', avatar: 'https://i.ytimg.com/a.jpg')],
    );
    final q = Profile.fromJson(jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>);
    expect(q.followedArtists?.single.avatar, 'https://i.ytimg.com/a.jpg');
  });

  test('Profile.fromJson and profileFromServer tolerate following array and preserve tester', () {
    final serverPayload = <String, dynamic>{
      'id': 7,
      'name': 'Poly Tester',
      'username': 'poly_tester',
      'tester': true,
      'following': [
        {'id': 2, 'name': 'Bob', 'username': 'bob', 'tester': true},
      ],
      'following_users': [
        {'id': 2, 'name': 'Bob', 'username': 'bob', 'tester': true},
      ],
      'friends': [
        {'id': 3, 'name': 'Alice', 'username': 'alice', 'tester': true},
        'unexpected_entry',
      ],
      'comments': [
        {
          'id': 11,
          'author': {'id': 4, 'name': 'Max', 'username': 'max', 'tester': true},
          'text': 'Привет!',
          'created_at': 1700000000000,
        },
      ],
      'joined_at': 1700000000,
    };

    final parsed = profileFromServer(serverPayload);
    expect(parsed.id, 7);
    expect(parsed.tester, isTrue);
    expect(parsed.following, isFalse);
    expect(parsed.friends?.single.name, 'Alice');
    expect(parsed.friends?.single.tester, isTrue);
    expect(parsed.comments?.single.author.tester, isTrue);
  });
}
