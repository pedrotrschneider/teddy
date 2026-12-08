import 'package:flutter/painting.dart';

import 'ted_metadata_models.dart';
import 'ted_models.dart';

/// Provider coordinates remain in the documented [top, left, bottom, right]
/// 0–1000 convention. Convert once, when mapping onto the displayed frame.
class TedSceneBox {
  final int top, left, bottom, right;
  const TedSceneBox(this.top, this.left, this.bottom, this.right);
  factory TedSceneBox.fromJson(dynamic data) {
    if (data is! List || data.length != 4 || data.any((v) => v is! int || v < 0 || v > 1000)) {
      throw const TedFailure('invalid_response');
    }
    final box = TedSceneBox(data[0] as int, data[1] as int, data[2] as int, data[3] as int);
    if (box.bottom <= box.top || box.right <= box.left) throw const TedFailure('invalid_response');
    return box;
  }
  Rect inFrame(Rect frame) => Rect.fromLTRB(
    frame.left + left * frame.width / 1000,
    frame.top + top * frame.height / 1000,
    frame.left + right * frame.width / 1000,
    frame.top + bottom * frame.height / 1000,
  );
}

class TedSceneSubject {
  final String character, description, creditLanguage;
  final TedSceneBox box;
  final TedMetadataPerson? person;
  final Map<String, Uri> links;
  const TedSceneSubject({
    required this.character,
    required this.description,
    required this.box,
    required this.person,
    this.creditLanguage = '',
    this.links = const {},
  });
  factory TedSceneSubject.fromJson(Map<String, dynamic> data) {
    final character = data['character'], description = data['description'], language = data['credit_language'];
    if (character is! String ||
        character.length > 256 ||
        description is! String ||
        description.length > 512 ||
        language is! String ||
        language.length > 32 ||
        data['links'] is! Map<String, dynamic>) {
      throw const TedFailure('invalid_response');
    }
    final links = <String, Uri>{};
    for (final entry in (data['links'] as Map<String, dynamic>).entries) {
      if (entry.value is! String) throw const TedFailure('invalid_response');
      final uri = Uri.tryParse(entry.value as String);
      if (uri == null ||
          uri.scheme != 'https' ||
          uri.userInfo.isNotEmpty ||
          uri.hasPort ||
          uri.hasQuery ||
          uri.hasFragment ||
          !switch (entry.key) {
            'imdb' => uri.host == 'www.imdb.com' && RegExp(r'^/name/nm[0-9]{7,12}/$').hasMatch(uri.path),
            'tmdb' => uri.host == 'www.themoviedb.org' && RegExp(r'^/person/[1-9][0-9]{0,14}$').hasMatch(uri.path),
            'btva' => uri.host == 'www.behindthevoiceactors.com' && RegExp(r'^/[A-Za-z0-9-]+/$').hasMatch(uri.path),
            _ => false,
          }) {
        throw const TedFailure('invalid_response');
      }
      links[entry.key] = uri;
    }
    final rawPerson = data['person'];
    final person = rawPerson == null ? null : TedMetadataPerson.fromJson(rawPerson as Map<String, dynamic>);
    if (person == null && links.isNotEmpty) throw const TedFailure('invalid_response');
    return TedSceneSubject(
      character: character,
      description: description,
      creditLanguage: language,
      box: TedSceneBox.fromJson(data['box_2d']),
      person: person,
      links: Map.unmodifiable(links),
    );
  }
}

class TedScene {
  final TedMediaIdentity media;
  final int width, height, positionMs;
  final List<TedSceneSubject> subjects;
  const TedScene(this.media, this.width, this.height, this.positionMs, this.subjects);
  factory TedScene.fromJson(Map<String, dynamic> data) {
    try {
      final frame = data['frame'] as Map<String, dynamic>;
      final width = frame['width'], height = frame['height'], position = frame['position_ms'];
      final subjects = data['subjects'];
      final media = TedMediaIdentity.fromJson(data['media'] as Map<String, dynamic>);
      if (data['format'] != 1 ||
          !media.playable ||
          width is! int ||
          height is! int ||
          width < 1 ||
          height < 1 ||
          width > 1920 ||
          height > 1920 ||
          position is! int ||
          position < 0 ||
          position > 604800000 ||
          subjects is! List ||
          subjects.length > 6) {
        throw const TedFailure('invalid_response');
      }
      return TedScene(
        media,
        width,
        height,
        position,
        List.unmodifiable(subjects.map((v) => TedSceneSubject.fromJson(v as Map<String, dynamic>))),
      );
    } catch (_) {
      throw const TedFailure('invalid_response');
    }
  }
}

/// Same contain/cover/stretch and centered zoom geometry as the player. The
/// overlay draws its captured image into this rectangle, so native-plane
/// letterboxing, screen scaling and resizing cannot shift its annotations.
Rect tedSceneFrameRect(Size viewport, Size frame, {int fit = 0, double zoom = 1}) {
  final fitted = applyBoxFit(
    switch (fit) {
      1 => BoxFit.cover,
      2 => BoxFit.fill,
      _ => BoxFit.contain,
    },
    frame,
    viewport,
  );
  // applyBoxFit.cover crops its source. Recover the full-image destination,
  // rather than placing boxes as though its cropped source were the frame.
  final size =
      Size(
        frame.width * fitted.destination.width / fitted.source.width,
        frame.height * fitted.destination.height / fitted.source.height,
      ) *
      zoom;
  return Alignment.center.inscribe(size, Offset.zero & viewport);
}
