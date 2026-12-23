import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/art.dart';

void main() {
  test('small CDN variants for small covers', () {
    expect(sizedArtUrl('https://i1.sndcdn.com/artworks-a-t500x500.jpg', 64), 'https://i1.sndcdn.com/artworks-a-large.jpg');
    expect(sizedArtUrl('https://i1.sndcdn.com/artworks-a-t500x500.jpg', 192), 'https://i1.sndcdn.com/artworks-a-t300x300.jpg');
    expect(sizedArtUrl('https://i1.sndcdn.com/artworks-a-t500x500.jpg', 512), 'https://i1.sndcdn.com/artworks-a-t500x500.jpg');
    expect(sizedArtUrl('https://i.ytimg.com/vi/abc/hqdefault.jpg', 192), 'https://i.ytimg.com/vi/abc/mqdefault.jpg');
    expect(sizedArtUrl('https://i.ytimg.com/vi/abc/hqdefault.jpg', 1024), 'https://i.ytimg.com/vi/abc/maxresdefault.jpg');
    expect(sizedArtUrl('https://lh3.googleusercontent.com/x=w800-h800-l90-rj', 128), 'https://lh3.googleusercontent.com/x=w128-h128-l90-rj');
    expect(sizedArtUrl('https://f4.bcbits.com/img/a1_16.jpg', 128), 'https://f4.bcbits.com/img/a1_7.jpg');
    expect(sizedArtUrl('https://music.polyhrome.online/avatars/1-ab.png?size=48', 128), 'https://music.polyhrome.online/avatars/1-ab.png?size=192');
    expect(sizedArtUrl('https://music.polyhrome.online/avatars/1-ab.png', 512), 'https://music.polyhrome.online/avatars/1-ab.png');
    expect(sizedArtUrl('https://example.com/a.jpg', 64), 'https://example.com/a.jpg');
  });
}
