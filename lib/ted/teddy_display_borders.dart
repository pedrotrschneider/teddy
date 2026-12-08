import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../services/settings_service.dart';
import '../widgets/settings_builder.dart';
import 'ted_focus_region.dart';

/// Inset the navigator and its native-video viewport together, outside UI
/// scaling. The setting belongs to this display/device, not a portable profile.
class TeddyDisplayBorders extends StatefulWidget {
  final Widget child;
  const TeddyDisplayBorders({super.key, required this.child});

  @override
  State<TeddyDisplayBorders> createState() => TeddyDisplayBordersState();
}

class TeddyDisplayBordersState extends State<TeddyDisplayBorders> {
  int? _preview;
  bool _calibrating = false;

  Future<void> calibrate(BuildContext navigatorContext) async {
    if (_calibrating) return;
    _calibrating = true;
    try {
      await Navigator.of(navigatorContext).push<void>(
        MaterialPageRoute(
          fullscreenDialog: true,
          builder: (_) => _DisplayBorderCalibration(
            initial: SettingsService.instance.read(SettingsService.teddyDisplayBorderPermille),
            onPreview: (value) {
              if (mounted) setState(() => _preview = value);
            },
          ),
        ),
      );
    } finally {
      _calibrating = false;
      if (mounted) setState(() => _preview = null);
    }
  }

  @override
  Widget build(BuildContext context) => SettingsBuilder(
    prefs: [SettingsService.teddyDisplayBorderPermille],
    builder: (context) => LayoutBuilder(
      builder: (context, constraints) {
        final media = MediaQuery.of(context);
        final value = _preview ?? SettingsService.instance.read<int>(SettingsService.teddyDisplayBorderPermille);
        final margin = constraints.biggest.shortestSide * value / 1000;
        EdgeInsets remaining(EdgeInsets insets) => EdgeInsets.fromLTRB(
          math.max(0, insets.left - margin),
          math.max(0, insets.top - margin),
          math.max(0, insets.right - margin),
          math.max(0, insets.bottom - margin),
        );
        // Native video and subtitles are composited behind Flutter. Paint only
        // the margin: a filled background would cover the whole video plane,
        // even at the default zero margin.
        return DecoratedBox(
          decoration: BoxDecoration(
            border: margin > 0 ? Border.all(color: Colors.black, width: margin) : null,
          ),
          child: Padding(
            padding: EdgeInsets.all(margin),
            child: ClipRect(
              key: const ValueKey('display-safe-area'),
              child: MediaQuery(
                data: media.copyWith(
                  size: Size(constraints.maxWidth - 2 * margin, constraints.maxHeight - 2 * margin),
                  padding: remaining(media.padding),
                  viewPadding: remaining(media.viewPadding),
                  viewInsets: remaining(media.viewInsets),
                  systemGestureInsets: remaining(media.systemGestureInsets),
                ),
                child: widget.child,
              ),
            ),
          ),
        );
      },
    ),
  );
}

Future<void> showTeddyDisplayBorders(BuildContext context) {
  final borders = context.findAncestorStateOfType<TeddyDisplayBordersState>();
  if (borders == null) throw StateError('Display border calibration requires the app display viewport.');
  return borders.calibrate(context);
}

class _DisplayBorderCalibration extends StatefulWidget {
  final int initial;
  final ValueChanged<int> onPreview;
  const _DisplayBorderCalibration({required this.initial, required this.onPreview});

  @override
  State<_DisplayBorderCalibration> createState() => _DisplayBorderCalibrationState();
}

class _DisplayBorderCalibrationState extends State<_DisplayBorderCalibration> {
  late int _value = widget.initial;
  bool _saving = false;
  String? _error;

  void _adjust(int delta) {
    if (_saving) return;
    setState(() => _value = (_value + delta).clamp(0, 100));
    widget.onPreview(_value);
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await SettingsService.instance.write(SettingsService.teddyDisplayBorderPermille, _value);
      if (mounted) Navigator.of(context).pop();
    } catch (_) {
      // SharedPreferences can update its cache before a platform write fails.
      // Re-read storage so Cancel cannot accidentally retain that failed value.
      await SettingsService.instance.prefs.reloadCache();
      SettingsService.instance.refreshListenables();
      if (mounted) {
        setState(() {
          _saving = false;
          _error = 'Could not save display borders. Please try again.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          const IgnorePointer(child: CustomPaint(painter: _DisplayCorners())),
          SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(32),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: TedFocusRegion(
                    autofocus: true,
                    grid: true,
                    onBack: () {
                      if (!_saving) Navigator.of(context).pop();
                    },
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text('Display borders', style: Theme.of(context).textTheme.headlineMedium),
                        const SizedBox(height: 16),
                        const Text(
                          'Adjust the margin until all four white corners are fully visible. '
                          'This applies to the whole app, including video playback.',
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 24),
                        Text(
                          '${(_value / 10).toStringAsFixed(1)}%',
                          key: const ValueKey('display-border-value'),
                          style: Theme.of(context).textTheme.headlineLarge,
                        ),
                        const SizedBox(height: 16),
                        Wrap(
                          alignment: WrapAlignment.center,
                          spacing: 16,
                          runSpacing: 12,
                          children: [
                            OutlinedButton.icon(
                              onPressed: _saving ? null : () => _adjust(-5),
                              icon: const Icon(Icons.remove),
                              label: const Text('Reduce margin'),
                            ),
                            OutlinedButton.icon(
                              onPressed: _saving ? null : () => _adjust(5),
                              icon: const Icon(Icons.add),
                              label: const Text('Increase margin'),
                            ),
                          ],
                        ),
                        if (_error != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 16),
                            child: Semantics(liveRegion: true, child: Text(_error!)),
                          ),
                        const SizedBox(height: 24),
                        Wrap(
                          alignment: WrapAlignment.center,
                          spacing: 16,
                          runSpacing: 12,
                          children: [
                            TextButton(
                              onPressed: _saving ? null : () => Navigator.of(context).pop(),
                              child: const Text('Cancel'),
                            ),
                            FilledButton(onPressed: _saving ? null : _save, child: Text(_saving ? 'Saving…' : 'Save')),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

class _DisplayCorners extends CustomPainter {
  const _DisplayCorners();

  @override
  void paint(Canvas canvas, Size size) {
    final rect = (Offset.zero & size).deflate(4);
    final length = math.min(40.0, size.shortestSide / 8);
    final path = Path();
    for (final corner in [rect.topLeft, rect.topRight, rect.bottomLeft, rect.bottomRight]) {
      final dx = corner.dx == rect.left ? length : -length;
      final dy = corner.dy == rect.top ? length : -length;
      path
        ..moveTo(corner.dx + dx, corner.dy)
        ..lineTo(corner.dx, corner.dy)
        ..lineTo(corner.dx, corner.dy + dy);
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4,
    );
  }

  @override
  bool shouldRepaint(_DisplayCorners oldDelegate) => false;
}
