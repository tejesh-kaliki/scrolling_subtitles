import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:provider/provider.dart' as provider;
import 'package:scrolling_subtitles/data/frame_state.dart';
import 'package:scrolling_subtitles/providers/frame_state_provider.dart';
import 'package:scrolling_subtitles/providers/timeline_provider.dart';
import 'package:scrolling_subtitles/states/colors_state.dart';
import 'package:scrolling_subtitles/states/image_state.dart';
import 'package:scrolling_subtitles/widgets/video_section/export_video_frame.dart';

/// Renders export frames without waiting for the display refresh.
///
/// A subtitle hold shares one still plate. The moving triangles and the
/// clock are cropped out of a full frame and copied back on. A clipped
/// scene does not match: backdrop blur and the clock's fractional x both
/// shift by a few levels. Frames whose scroll or fade actually changes
/// rasterize the whole scene.
class ExportSession {
  ExportSession._({
    required this.totalDuration,
    required ProviderContainer container,
    required OverlayEntry entry,
    required ProviderSubscription<dynamic> timelineSub,
  })  : _container = container,
        _entry = entry,
        _timelineSub = timelineSub;

  final Duration totalDuration;

  final ProviderContainer _container;
  final OverlayEntry _entry;
  final ProviderSubscription<dynamic> _timelineSub;

  bool _showPointers = true;
  bool _showClock = true;

  Uint8List? _plate;
  String? _plateKey;
  int width = 0;
  int height = 0;
  Size? _frameLogical;
  Rect? _mainSlot;
  Rect? _backgroundSlot;
  final Map<int, _Strip> _strips = {};
  final Map<String, _Strip> _clockStrips = {};
  bool _closed = false;

  int fullRasters = 0;
  int plateRasters = 0;
  int stripRasters = 0;
  int stripReuses = 0;
  int clockRasters = 0;
  int clockReuses = 0;
  int cpuComposites = 0;

  static const double _blurMargin = 80;

  static Future<ExportSession> open({
    required BuildContext context,
    required ProviderContainer parentContainer,
    required Duration totalDuration,
  }) async {
    final container = ProviderContainer(
      parent: parentContainer,
      overrides: [
        timelineProvider.overrideWith(TimelineNotifier.new),
        // Recreate these in the child scope so they follow the export clock
        // rather than the on-screen preview.
        frameStateProvider.overrideWith(frameState),
      ],
    );
    final timelineSub = container.listen(timelineProvider, (previous, next) {});
    final imageState = provider.Provider.of<ImageState>(context, listen: false);
    final colorsState = provider.Provider.of<ColorsState>(context, listen: false);

    late final ExportSession session;
    final entry = OverlayEntry(
      builder: (_) {
        return Stack(
          children: [
            Transform.translate(
              offset: const Offset(-99999, 0),
              child: UncontrolledProviderScope(
                container: container,
                child: provider.MultiProvider(
                  providers: [
                    provider.ChangeNotifierProvider<ImageState>.value(
                      value: imageState,
                    ),
                    provider.ChangeNotifierProvider<ColorsState>.value(
                      value: colorsState,
                    ),
                  ],
                  child: ExportVideoFrame(
                    totalDuration: totalDuration,
                    showPointers: session._showPointers,
                    showClock: session._showClock,
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
    session = ExportSession._(
      totalDuration: totalDuration,
      container: container,
      entry: entry,
      timelineSub: timelineSub,
    );

    final imageFile = imageState.image;
    if (imageFile != null) {
      await precacheImage(FileImage(imageFile), context);
    }

    Overlay.of(context).insert(entry);
    await SchedulerBinding.instance.endOfFrame;
    await SchedulerBinding.instance.endOfFrame;
    return session;
  }

  /// [usePlate] is a speed hint. A frame that does not share its still layers
  /// with a neighbor is rasterized whole.
  Future<Uint8List> render({
    required Duration time,
    required bool usePlate,
  }) async {
    _setTime(time);
    final state = _container.read(frameStateProvider);
    final key = baseKeyOf(state);
    if (!usePlate) return _renderFull();
    if (_plate == null || _plateKey != key) {
      await _capturePlate(key);
    }
    return _composite(state);
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _timelineSub.close();
    _container.dispose();
    _entry.remove();
  }

  Future<Uint8List> _renderFull() async {
    final changed = _showPointers != true || _showClock != true;
    _showPointers = true;
    _showClock = true;
    if (changed) _entry.markNeedsBuild();
    await _pumpWarm();
    final raster = await _grab(ExportVideoFrame.repaintKey);
    _rememberGeometry();
    _adoptSize(raster);
    fullRasters++;
    return raster.bytes;
  }

  Future<void> _capturePlate(String key) async {
    _showPointers = false;
    _showClock = false;
    _entry.markNeedsBuild();
    await _pumpWarm();
    _rememberGeometry();
    final raster = await _grab(ExportVideoFrame.repaintKey);
    _adoptSize(raster);
    _plate = raster.bytes;
    _plateKey = key;
    _strips.clear();
    _clockStrips.clear();
    plateRasters++;
  }

  Future<Uint8List> _composite(FrameState state) async {
    final rect = _stripRect(state);
    if (rect == null || _plate == null) return _renderFull();

    final phase = _phase(state.effectiveTime);
    final label = _clockLabel(state.effectiveTime);
    final haveStrip = _strips.containsKey(phase);
    final haveClock = _clockStrips.containsKey(label);
    if (!haveStrip || !haveClock) {
      // A clipped scene does not match the full frame. Backdrop blur and the
      // clock's fractional x both shift by a few levels. Crop the pieces out
      // of a real full frame instead. That frame is also this frame's output.
      final bytes = await _renderFull();
      final raster = _Raster(bytes, width, height);
      if (!haveStrip) {
        final again = _stripRect(state);
        if (again != null) {
          _strips[phase] = _cropOf(raster, again);
          stripRasters++;
        }
      }
      if (!haveClock) {
        _clockStrips[label] = _cropOf(raster, _clockRect());
        clockRasters++;
      }
      return bytes;
    }

    final strip = _strips[phase]!;
    final clock = _clockStrips[label]!;
    final out = Uint8List.fromList(_plate!);
    _copyRect(out, width, height, strip.bytes, strip.width, strip.height, strip.dstX, strip.dstY);
    _copyRect(out, width, height, clock.bytes, clock.width, clock.height, clock.dstX, clock.dstY);
    stripReuses++;
    clockReuses++;
    cpuComposites++;
    return out;
  }

  _Strip _cropOf(_Raster raster, Rect rect) {
    final x0 = rect.left.floor().clamp(0, raster.width);
    final y0 = rect.top.floor().clamp(0, raster.height);
    final x1 = rect.right.ceil().clamp(x0, raster.width);
    final y1 = rect.bottom.ceil().clamp(y0, raster.height);
    final cropW = x1 - x0;
    final cropH = y1 - y0;
    final bytes = Uint8List(cropW * cropH * 4);
    for (var y = 0; y < cropH; y++) {
      final srcOff = ((y0 + y) * raster.width + x0) * 4;
      final dstOff = y * cropW * 4;
      bytes.setRange(dstOff, dstOff + cropW * 4, raster.bytes, srcOff);
    }
    return _Strip(bytes: bytes, width: cropW, height: cropH, dstX: x0, dstY: y0);
  }

  Rect _clockRect() {
    final frame = _frameLogical;
    if (frame == null) throw StateError('Frame size is not known yet');
    final left = (frame.width - 240).floorToDouble().clamp(0.0, frame.width);
    final bottom = 80.0.clamp(0.0, frame.height);
    return Rect.fromLTRB(left, 0, frame.width, bottom);
  }

  void _setTime(Duration time) {
    _container.read(timelineProvider.notifier).setTime(time);
  }

  void _adoptSize(_Raster raster) {
    if (width == 0) {
      width = raster.width;
      height = raster.height;
      return;
    }
    if (raster.width != width || raster.height != height) {
      throw StateError(
        'Frame size changed from ${width}x$height to ${raster.width}x${raster.height}',
      );
    }
  }

  void _rememberGeometry() {
    final frame = ExportVideoFrame.repaintKey.currentContext?.findRenderObject()
        as RenderBox?;
    if (frame != null && frame.hasSize) _frameLogical = frame.size;
    final main = _slotRect(ExportVideoFrame.mainPointerKey);
    if (main != null) _mainSlot = main;
    final background = _slotRect(ExportVideoFrame.backgroundPointerKey);
    if (background != null) _backgroundSlot = background;
  }

  Rect? _slotRect(GlobalKey key) {
    final slot = key.currentContext?.findRenderObject() as RenderBox?;
    final frame = ExportVideoFrame.repaintKey.currentContext?.findRenderObject()
        as RenderBox?;
    if (slot == null || frame == null || !slot.hasSize || !slot.attached) {
      return null;
    }
    final topLeft = slot.localToGlobal(Offset.zero, ancestor: frame);
    return topLeft & slot.size;
  }

  Rect? _stripRect(FrameState state) {
    final frame = _frameLogical;
    final main = _mainSlot;
    if (frame == null || main == null) return null;
    var rect = main;
    if (state.backgroundSub != null) {
      final background = _backgroundSlot;
      if (background == null) return null;
      rect = rect.expandToInclude(background);
    }
    rect = rect.inflate(_blurMargin);
    final left = rect.left.floorToDouble().clamp(0.0, frame.width);
    final top = rect.top.floorToDouble().clamp(0.0, frame.height);
    final right = rect.right.ceilToDouble().clamp(0.0, frame.width);
    final bottom = rect.bottom.ceilToDouble().clamp(0.0, frame.height);
    if (right - left < 1 || bottom - top < 1) return null;
    return Rect.fromLTRB(left, top, right, bottom);
  }

  Future<void> _pumpWarm() async {
    final binding = SchedulerBinding.instance;
    final done = Completer<void>();
    binding.addPostFrameCallback((_) {
      if (!done.isCompleted) done.complete();
    });
    if (binding.schedulerPhase == SchedulerPhase.idle) {
      binding.scheduleWarmUpFrame();
    }
    binding.scheduleFrame();
    await done.future;
  }

  Future<_Raster> _grab(GlobalKey key) async {
    final boundary = key.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) {
      throw StateError('Export layer $key is not in the tree');
    }
    final image = boundary.toImageSync();
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) throw StateError('Failed to read pixels');
      return _Raster(
        Uint8List.fromList(
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        ),
        image.width,
        image.height,
      );
    } finally {
      image.dispose();
    }
  }

  static String baseKeyOf(FrameState state) {
    final background = state.backgroundSub;
    return [
      state.showSubs,
      state.currentSubIndex,
      state.scrollOffset,
      state.overlayOpacity,
      state.transitionProgress,
      state.colorTransitionProgress,
      background?.opacity,
      background?.subtitle.start.inMicroseconds,
      background?.subtitle.end.inMicroseconds,
      background?.subtitle.data,
    ].join('\u0001');
  }

  String _clockLabel(Duration position) {
    String fmt(Duration duration) {
      final text = duration.toString();
      return text.substring(0, text.length < 7 ? text.length : 7);
    }

    return '${fmt(position)}/${fmt(totalDuration)}';
  }

  static int _phase(Duration time) {
    var microseconds = time.inMicroseconds % 2000000;
    if (microseconds < 0) microseconds += 2000000;
    return microseconds;
  }
}

class _Raster {
  const _Raster(this.bytes, this.width, this.height);

  final Uint8List bytes;
  final int width;
  final int height;
}

class _Strip {
  const _Strip({
    required this.bytes,
    required this.width,
    required this.height,
    required this.dstX,
    required this.dstY,
  });

  final Uint8List bytes;
  final int width;
  final int height;
  final int dstX;
  final int dstY;
}

void _copyRect(
  Uint8List dst,
  int dstW,
  int dstH,
  Uint8List src,
  int srcW,
  int srcH,
  int dstX,
  int dstY,
) {
  for (var y = 0; y < srcH; y++) {
    final dy = dstY + y;
    if (dy < 0 || dy >= dstH) continue;
    var rowW = srcW;
    var sx = 0;
    var dx = dstX;
    if (dx < 0) {
      sx = -dx;
      rowW -= sx;
      dx = 0;
    }
    if (dx + rowW > dstW) rowW = dstW - dx;
    if (rowW <= 0) continue;
    final dstOff = (dy * dstW + dx) * 4;
    final srcOff = (y * srcW + sx) * 4;
    dst.setRange(dstOff, dstOff + rowW * 4, src, srcOff);
  }
}
