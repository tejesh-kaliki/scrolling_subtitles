import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:scrolling_subtitles/providers/frame_state_provider.dart';
import 'package:scrolling_subtitles/providers/options_provider.dart';
import 'package:scrolling_subtitles/providers/subtitle_provider.dart';
import 'package:scrolling_subtitles/services/export_session.dart';

class ExportStats {
  const ExportStats({
    required this.encoder,
    required this.encoderPick,
    required this.frames,
    required this.width,
    required this.height,
    required this.fullRasters,
    required this.plateRasters,
    required this.stripRasters,
    required this.stripReuses,
    required this.clockRasters,
    required this.clockReuses,
    required this.cpuComposites,
    required this.capture,
    required this.wall,
    required this.outputBytes,
    required this.outputPath,
  });

  final String encoder;
  final Duration encoderPick;
  final int frames;
  final int width;
  final int height;
  final int fullRasters;
  final int plateRasters;
  final int stripRasters;
  final int stripReuses;
  final int clockRasters;
  final int clockReuses;
  final int cpuComposites;
  final Duration capture;
  final Duration wall;
  final int outputBytes;
  final String outputPath;

  double get framesPerSecond =>
      wall.inMicroseconds == 0 ? 0 : frames / wall.inMicroseconds * 1000000;

  double get captureFramesPerSecond => capture.inMicroseconds == 0
      ? 0
      : frames / capture.inMicroseconds * 1000000;

  Map<String, Object> toJson() => {
        'encoder': encoder,
        'encoderPickMs': encoderPick.inMilliseconds,
        'frames': frames,
        'width': width,
        'height': height,
        'fullRasters': fullRasters,
        'plateRasters': plateRasters,
        'stripRasters': stripRasters,
        'stripReuses': stripReuses,
        'clockRasters': clockRasters,
        'clockReuses': clockReuses,
        'cpuComposites': cpuComposites,
        'captureMs': capture.inMilliseconds,
        'wallMs': wall.inMilliseconds,
        'captureFps': captureFramesPerSecond,
        'wallFps': framesPerSecond,
        'outputBytes': outputBytes,
        'outputPath': outputPath,
      };
}

class VideoExportService {
  final BuildContext context;
  final ProviderContainer parentContainer;

  VideoExportService({
    required this.context,
    required this.parentContainer,
  });

  Future<ExportStats> exportVideo({
    required String outputPath,
    String? audioPath,
    Duration startOffset = Duration.zero,
    Duration duration = const Duration(minutes: 1),
    Duration? audioDuration,
    int fps = 10,
    void Function(double progress, int frame, int total)? onProgress,
    void Function(int frame, int total)? onEncodingProgress,
  }) async {
    final pickWatch = Stopwatch()..start();
    final encoder = await _pickEncoder();
    pickWatch.stop();

    final session = await ExportSession.open(
      context: context,
      parentContainer: parentContainer,
      totalDuration: audioDuration ?? startOffset + duration,
    );

    final wall = Stopwatch()..start();
    var capture = Duration.zero;
    try {
      final totalFrames = (duration.inMilliseconds * fps / 1000).round();
      final plans = planFrames(
        container: parentContainer,
        startOffset: startOffset,
        fps: fps,
        totalFrames: totalFrames,
      );

      Future<Uint8List> produce(int index) async {
        final watch = Stopwatch()..start();
        final bytes = await session.render(
          time: plans[index].time,
          usePlate: plans[index].usePlate,
        );
        watch.stop();
        capture += watch.elapsed;
        return bytes;
      }

      final first = await produce(0);
      final frameW = session.width;
      final frameH = session.height;
      if (first.length != frameW * frameH * 4) {
        throw StateError(
          'Frame bytes ${first.length} do not match ${frameW}x$frameH',
        );
      }

      final encoderArgs = _encoderArgs(encoder, frameW, frameH);

      final ffmpeg = await Process.start('ffmpeg', [
        '-y',

        // video input
        '-framerate', '$fps',
        '-f', 'rawvideo',
        '-pix_fmt', 'rgba',
        '-video_size', '${frameW}x$frameH',
        '-i', 'pipe:0',

        // optional audio
        // -ss before -i seeks the audio to where the video starts.
        if (audioPath != null) ...[
          '-ss',
          '${startOffset.inMicroseconds / 1000000}',
          '-i',
          audioPath,
        ],

        // explicit mapping
        if (audioPath != null) ...[
          '-map', '0:v:0',
          '-map', '1:a:0',
        ] else ...[
          '-map', '0:v:0',
        ],

        // encoding
        ...encoderArgs,

        // audio encoding (IMPORTANT)
        if (audioPath != null) ...[
          '-c:a', 'aac',
          '-b:a', '192k',
        ],

        // duration handling
        if (audioPath != null) '-shortest',

        '-progress', 'pipe:2',
        '-loglevel', 'error',
        outputPath,
      ]);

      final stderrBuf = StringBuffer();
      var stderrRemainder = '';
      ffmpeg.stderr.listen((b) {
        final chunk = String.fromCharCodes(b);
        stderrBuf.write(chunk);
        stderrRemainder += chunk;
        while (stderrRemainder.contains('\n')) {
          final idx = stderrRemainder.indexOf('\n');
          final line = stderrRemainder.substring(0, idx).trim();
          stderrRemainder = stderrRemainder.substring(idx + 1);
          if (line.startsWith('frame=')) {
            final f = int.tryParse(line.substring(6).trim());
            if (f != null) onEncodingProgress?.call(f, totalFrames);
          }
        }
      });

      try {
        const bufferSize = 500;
        final queue = Queue<Uint8List>();
        Completer<void>? spaceReady;
        Completer<void>? dataReady;
        var renderDone = false;

        Future<void> enqueue(Uint8List data) async {
          while (queue.length >= bufferSize) {
            spaceReady = Completer();
            await spaceReady!.future;
          }
          queue.addLast(data);
          dataReady?.complete();
          dataReady = null;
        }

        Future<void> writer() async {
          while (true) {
            while (queue.isEmpty) {
              if (renderDone) return;
              dataReady = Completer();
              await dataReady!.future;
            }
            final data = queue.removeFirst();
            if (queue.length == bufferSize - 1) {
              spaceReady?.complete();
              spaceReady = null;
            }
            await ffmpeg.stdin.addStream(Stream.value(data));
          }
        }

        final writerFuture = writer();

        await enqueue(first);
        onProgress?.call(0, 0, totalFrames);

        for (var frame = 1; frame < totalFrames; frame++) {
          await enqueue(await produce(frame));
          onProgress?.call(frame / totalFrames, frame, totalFrames);
        }

        renderDone = true;
        dataReady?.complete();
        await writerFuture;

        await ffmpeg.stdin.close();
        final exitCode = await ffmpeg.exitCode;
        if (exitCode != 0) throw Exception('ffmpeg failed:\n$stderrBuf');
      } catch (e) {
        ffmpeg.stdin.close().ignore();
        ffmpeg.kill();
        rethrow;
      }
    } finally {
      wall.stop();
      session.close();
    }

    final outputBytes = await File(outputPath).length();
    return ExportStats(
      encoder: encoder,
      encoderPick: pickWatch.elapsed,
      frames: (duration.inMilliseconds * fps / 1000).round(),
      width: session.width,
      height: session.height,
      fullRasters: session.fullRasters,
      plateRasters: session.plateRasters,
      stripRasters: session.stripRasters,
      stripReuses: session.stripReuses,
      clockRasters: session.clockRasters,
      clockReuses: session.clockReuses,
      cpuComposites: session.cpuComposites,
      capture: capture,
      wall: wall.elapsed,
      outputBytes: outputBytes,
      outputPath: outputPath,
    );
  }

  static List<({Duration time, bool usePlate})> planFrames({
    required ProviderContainer container,
    required Duration startOffset,
    required int fps,
    required int totalFrames,
  }) {
    final subtitles = container.read(subtitleProvider).subtitles;
    final backgroundSubs = container.read(subtitleProvider).backgroundSubs;
    final options = container.read(optionsProvider);
    final keys = <String>[];
    final times = <Duration>[];
    for (var frame = 0; frame < totalFrames; frame++) {
      final time = startOffset +
          Duration(microseconds: (frame * 1000000 / fps).round());
      times.add(time);
      keys.add(
        ExportSession.baseKeyOf(
          buildFrameState(
            time: time,
            subtitles: subtitles,
            backgroundSubs: backgroundSubs,
            options: options,
          ),
        ),
      );
    }
    return [
      for (var i = 0; i < totalFrames; i++)
        (
          time: times[i],
          usePlate: (i > 0 && keys[i] == keys[i - 1]) ||
              (i + 1 < totalFrames && keys[i] == keys[i + 1]),
        ),
    ];
  }

  /// Returns the best H.264 encoder that works on this machine.
  /// ffmpeg lists hardware encoders even without matching hardware, so each
  /// candidate has to encode a test frame.
  static Future<String> _pickEncoder() async {
    for (final candidate in ['h264_nvenc', 'h264_vaapi']) {
      final result = await Process.run('ffmpeg', [
        '-loglevel', 'error',
        '-f', 'lavfi',
        '-i', 'color=size=256x256',
        '-frames:v', '1',
        ..._encoderArgs(candidate, 256, 256),
        '-f', 'null',
        '-',
      ]);
      if (result.exitCode == 0) return candidate;
    }
    return 'libx264';
  }

  /// Returns ffmpeg codec args for the given encoder.
  /// [w] and [h] are the actual frame pixel dimensions so we can
  /// pad to even if needed (yuv420p requires even dimensions).
  static List<String> _encoderArgs(String encoder, int w, int h) {
    // scale=trunc(iw/2)*2:trunc(ih/2)*2 pads odd dimensions to even.
    final evenScale = (w.isEven && h.isEven)
        ? <String>[]
        : ['-vf', 'scale=trunc(iw/2)*2:trunc(ih/2)*2'];

    switch (encoder) {
      case 'h264_nvenc':
        return [
          ...evenScale,
          '-c:v',
          'h264_nvenc',
          '-preset',
          'p4',
          '-rc',
          'vbr',
          '-cq',
          '18',
          '-pix_fmt',
          'yuv420p',
        ];
      case 'h264_vaapi':
        return [
          '-vaapi_device',
          '/dev/dri/renderD128',
          '-vf',
          '${(w.isEven && h.isEven) ? '' : 'scale=trunc(iw/2)*2:trunc(ih/2)*2,'}format=nv12,hwupload',
          '-c:v',
          'h264_vaapi',
          '-qp',
          '18',
        ];
      default:
        return [
          ...evenScale,
          '-c:v',
          'libx264',
          '-crf',
          '18',
          '-pix_fmt',
          'yuv420p',
        ];
    }
  }
}
