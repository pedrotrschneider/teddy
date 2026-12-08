import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/ted/ted_models.dart';
import 'package:plezy/ted/ted_scene_models.dart';

Map<String, dynamic> sceneData() => {
  'format': 1,
  'media': {'kind': 'episode', 'id': 'tt1234567:1:2'},
  'frame': {'width': 1920, 'height': 1080, 'position_ms': 123000},
  'subjects': [
    <String, dynamic>{
      'character': 'Fictional character',
      'description': 'Left of the frame',
      'credit_language': 'ja',
      'box_2d': [100, 200, 900, 450],
      'person': {
        'Id': '11111111-1111-4111-8111-111111111111',
        'Name': 'Credited performer',
        'Type': 'Actor',
        'Role': 'Fictional character',
      },
      'links': {
        'imdb': 'https://www.imdb.com/name/nm1234567/',
        'btva': 'https://www.behindthevoiceactors.com/Example-Performer/',
      },
    },
  ],
};

void main() {
  test('normalized axes remain correct through letterboxing, cover and zoom', () {
    final scene = TedScene.fromJson(sceneData());
    final box = scene.subjects.single.box;
    final contain = tedSceneFrameRect(const Size(1000, 1000), const Size(1920, 1080));
    expect(contain, const Rect.fromLTWH(0, 218.75, 1000, 562.5));
    expect(box.inFrame(contain), const Rect.fromLTRB(200, 275, 450, 725));
    final cover = tedSceneFrameRect(const Size(1000, 1000), const Size(1920, 1080), fit: 1);
    expect(cover.height, 1000);
    expect(cover.width, closeTo(1777.7778, .001));
    expect(cover.center, const Offset(500, 500));
    final zoom = tedSceneFrameRect(const Size(1000, 1000), const Size(1920, 1080), zoom: 2);
    expect(zoom, const Rect.fromLTWH(-500, -62.5, 2000, 1125));
    expect(scene.positionMs, 123000);
  });

  test('rejects malformed, reversed and off-image boxes without moving them', () {
    for (final bad in [
      [900, 200, 100, 450],
      [100, 450, 900, 200],
      [-1, 200, 900, 450],
      [100, 200, 1001, 450],
      [100, 200, 900],
      [100.1, 200, 900, 450],
    ]) {
      final data = sceneData();
      ((data['subjects'] as List).single as Map)['box_2d'] = bad;
      expect(() => TedScene.fromJson(data), throwsA(isA<TedFailure>()));
    }
    final empty = sceneData()..['subjects'] = [];
    expect(TedScene.fromJson(empty).subjects, isEmpty);
  });

  test('QR targets accept exact public person links only', () {
    for (final bad in [
      'http://www.imdb.com/name/nm1234567/',
      'https://www.imdb.com.evil.example/name/nm1234567/',
      'https://secret@www.imdb.com/name/nm1234567/',
      'https://www.imdb.com/name/nm1234567/?token=private',
      'https://www.imdb.com/title/tt1234567/',
    ]) {
      final data = sceneData();
      ((data['subjects'] as List).single as Map)['links'] = {'imdb': bad};
      expect(() => TedScene.fromJson(data), throwsA(isA<TedFailure>()));
    }
    final data = sceneData();
    ((data['subjects'] as List).single as Map)['person'] = null;
    expect(() => TedScene.fromJson(data), throwsA(isA<TedFailure>()));
  });
}
