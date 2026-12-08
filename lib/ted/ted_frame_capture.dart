import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:path_provider/path_provider.dart';

import '../mpv/mpv.dart';
import 'ted_models.dart';

/// A video-only frame captured by an explicit player action. Never persisted in
/// the download/image cache and never included in application diagnostics.
class TedCapturedFrame {
  final Uint8List bytes;
  final int width, height, positionMs;
  const TedCapturedFrame(this.bytes, this.width, this.height, this.positionMs);
}

class TedFrameCapture {
  static const maxBytes = 4 << 20;
  static const maxEdge = 1920;

  /// MPV's async command reply follows completion of screenshot encoding. The
  /// private directory belongs to this capture only, including on failure.
  Future<TedCapturedFrame> capture(Player player, {required bool Function() current}) async {
    if (player.playerType != 'mpv' || player.disposed || !current()) {
      throw const TedFailure('frame_capture_unavailable');
    }
    Directory? directory;
    try {
      final position = player.decodedPosition.inMilliseconds;
      directory = await (await getTemporaryDirectory()).createTemp('teddy-frame-');
      if (!current() || player.disposed) throw const TedFailure('frame_capture_cancelled');
      final file = File('${directory.path}/frame.jpg');
      // Argument arrays, raw property handling, video only (no subtitles/OSD).
      // The native bridges await MPV_EVENT_COMMAND_REPLY, not just dispatch.
      await player.command(['raw', 'screenshot-to-file', file.path, 'video']).timeout(const Duration(seconds: 10));
      if (!current() || player.disposed) throw const TedFailure('frame_capture_cancelled');
      if (await file.length() > 24 << 20) throw const TedFailure('frame_capture_unavailable');
      final frame = await normalize(await file.readAsBytes(), positionMs: position);
      if (!current() || player.disposed) throw const TedFailure('frame_capture_cancelled');
      return frame;
    } on TedFailure {
      rethrow;
    } catch (_) {
      throw const TedFailure('frame_capture_unavailable');
    } finally {
      if (directory != null) await directory.delete(recursive: true).catchError((_) => directory!);
    }
  }

  /// Bound dimensions before allocating decoded pixels. PNG is lossless after
  /// the one MPV JPEG capture, and Flutter's existing codec avoids a dependency.
  static Future<TedCapturedFrame> normalize(Uint8List bytes, {required int positionMs}) async {
    if (bytes.isEmpty || bytes.length > 24 << 20 || positionMs < 0) {
      throw const TedFailure('frame_capture_unavailable');
    }
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? image;
    try {
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final width = descriptor.width, height = descriptor.height;
      if (width <= 0 || height <= 0 || width > 8192 || height > 8192 || width * height > 36000000) {
        throw const TedFailure('frame_capture_unavailable');
      }
      for (final edge in [maxEdge, 1280, 960]) {
        final scale = math.min(1.0, edge / math.max(width, height));
        codec = await descriptor.instantiateCodec(
          targetWidth: math.max(1, (width * scale).round()),
          targetHeight: math.max(1, (height * scale).round()),
        );
        image = (await codec.getNextFrame()).image;
        final encoded = await image.toByteData(format: ui.ImageByteFormat.png);
        if (encoded != null && encoded.lengthInBytes <= maxBytes) {
          return TedCapturedFrame(encoded.buffer.asUint8List(), image.width, image.height, positionMs);
        }
        image.dispose();
        image = null;
        codec.dispose();
        codec = null;
      }
      throw const TedFailure('frame_capture_unavailable');
    } finally {
      image?.dispose();
      codec?.dispose();
      descriptor?.dispose();
      buffer.dispose();
    }
  }
}
