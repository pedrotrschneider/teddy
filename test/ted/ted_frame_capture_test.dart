import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plezy/mpv/mpv.dart';
import 'package:plezy/ted/ted_frame_capture.dart';
import 'package:plezy/ted/ted_models.dart';

import '../test_helpers/io_fakes.dart';

class FramePlayer implements Player {
  Future<void> Function(List<String>) onCommand;
  FramePlayer(this.onCommand);
  @override
  String get playerType => 'mpv';
  @override
  bool get disposed => false;
  @override
  Duration get decodedPosition => const Duration(seconds: 123);
  @override
  Future<void> command(List<String> args) => onCommand(args);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<Uint8List> frame(int width, int height) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(const ui.Color(0xff336699), ui.BlendMode.src);
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  try {
    return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
  } finally {
    image.dispose();
    picture.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late PathProviderPlatform previous;
  setUp(() {
    root = Directory.systemTemp.createTempSync('teddy-frame-test-');
    previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = FakePathProvider(root);
  });
  tearDown(() {
    PathProviderPlatform.instance = previous;
    root.deleteSync(recursive: true);
  });

  test('waits for native encoding, bounds the image and removes its temporary file', () async {
    final image = await frame(3840, 2160);
    final complete = Completer<void>();
    final entered = Completer<void>();
    String? path;
    final player = FramePlayer((args) async {
      expect(args.take(2), ['raw', 'screenshot-to-file']);
      expect(args.last, 'video');
      path = args[2];
      entered.complete();
      await complete.future;
      await File(path!).writeAsBytes(image);
    });
    final capture = TedFrameCapture().capture(player, current: () => true);
    await entered.future;
    expect(File(path!).existsSync(), isFalse);
    complete.complete();
    final result = await capture;
    expect((result.width, result.height, result.positionMs), (1920, 1080, 123000));
    expect(result.bytes.length, lessThanOrEqualTo(TedFrameCapture.maxBytes));
    expect(Directory(File(path!).parent.path).existsSync(), isFalse);
  });

  test('cancellation while encoding prevents a frame result and still cleans up', () async {
    final image = await frame(32, 18);
    final complete = Completer<void>(), entered = Completer<void>();
    var current = true;
    late String path;
    final player = FramePlayer((args) async {
      path = args[2];
      entered.complete();
      await complete.future;
      await File(path).writeAsBytes(image);
    });
    final capture = TedFrameCapture().capture(player, current: () => current);
    final rejected = expectLater(capture, throwsA(isA<TedFailure>()));
    await entered.future;
    current = false;
    complete.complete();
    await rejected;
    expect(File(path).parent.existsSync(), isFalse);
  });
}
