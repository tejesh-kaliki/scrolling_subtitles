import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart'
    show
        ConsumerStatefulWidget,
        ConsumerState,
        ProviderScope,
        ProviderContainer;
import 'package:media_kit/media_kit.dart';
import 'package:provider/provider.dart';
import 'package:scrolling_subtitles/services/video_export_service.dart';
import 'package:scrolling_subtitles/states/audio_state.dart';
import 'package:scrolling_subtitles/states/colors_state.dart';
import 'package:scrolling_subtitles/states/image_state.dart';
import 'package:scrolling_subtitles/widgets/video_section/video_section.dart';
import 'package:window_manager/window_manager.dart';

import 'intents.dart';
import 'options.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await windowManager.ensureInitialized();
  MediaKit.ensureInitialized();

  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ProviderScope(
      child: MultiProvider(
        providers: [
          ChangeNotifierProvider(create: (context) => ImageState()),
          ChangeNotifierProvider(create: (context) => AudioState()),
          ChangeNotifierProvider(create: (context) => ColorsState()),
        ],
        child: MaterialApp(
          title: 'Scrolling Subtitles',
          theme: ThemeData(
            primarySwatch: Colors.teal,
          ),
          darkTheme: ThemeData.dark(),
          themeMode: ThemeMode.dark,
          home: const MyHomePage(),
        ),
      ),
    );
  }
}

class MyHomePage extends ConsumerStatefulWidget {
  const MyHomePage({super.key});
  @override
  ConsumerState<MyHomePage> createState() => _MyHomePageState();
}

class _MyHomePageState extends ConsumerState<MyHomePage> {
  FocusNode mainFocusNode = FocusNode();
  bool showJustVideo = false;
  bool isFullScreen = false;

  @override
  void initState() {
    super.initState();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: FocusableActionDetector(
        autofocus: true,
        focusNode: mainFocusNode,
        shortcuts: {
          const SingleActivator(LogicalKeyboardKey.space): PausePlayIntent(),
          const SingleActivator(LogicalKeyboardKey.arrowRight): ForwardIntent(),
          const SingleActivator(LogicalKeyboardKey.arrowLeft): RewindIntent(),
          const SingleActivator(LogicalKeyboardKey.keyF):
              FitWindowToCanvasIntent(),
          const SingleActivator(LogicalKeyboardKey.f11): FullScreenIntent(),
        },
        actions: {
          PausePlayIntent: CallbackAction(
              onInvoke: (e) => audioActionInvoke(PausePlayIntent)),
          ForwardIntent:
              CallbackAction(onInvoke: (e) => audioActionInvoke(ForwardIntent)),
          RewindIntent:
              CallbackAction(onInvoke: (e) => audioActionInvoke(RewindIntent)),
          FitWindowToCanvasIntent: CallbackAction(onInvoke: (e) => fitWindow()),
          FullScreenIntent: CallbackAction(onInvoke: (e) => fullScreen()),
        },
        onFocusChange: (v) {
          if (!mainFocusNode.hasFocus) {
            mainFocusNode.requestFocus();
          }
        },
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Visibility(
              visible: !showJustVideo,
              child: displayAudioPlaybackOptions(),
            ),
            const Expanded(child: VideoSection()),
            Visibility(visible: !showJustVideo, child: const OptionsPanel()),
          ],
        ),
      ),
    );
  }

  Widget displayAudioPlaybackOptions() {
    return Consumer<AudioState>(builder: (context, audio, _) {
      bool audioLoaded = audio.isLoaded;

      return Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          IconButton(
            onPressed: audioLoaded ? audio.togglePlayPause : null,
            icon: audio.isPlaying
                ? const Icon(Icons.pause_rounded)
                : const Icon(Icons.play_arrow_rounded),
          ),
          IconButton(
            onPressed:
                audioLoaded ? () => audio.seekToPos(Duration.zero) : null,
            icon: const Icon(Icons.fast_rewind_rounded),
          ),
          IconButton(
            onPressed: audioLoaded ? audio.forward10s : null,
            icon: const Icon(Icons.forward_10_rounded),
          ),
          IconButton(
            onPressed: audioLoaded ? audio.rewind10s : null,
            icon: const Icon(Icons.replay_10_rounded),
          ),
          const SizedBox(height: 16),
          IconButton(
            tooltip: 'Export as video',
            onPressed: _startExport,
            icon: const Icon(Icons.video_file_rounded),
          ),
        ],
      );
    });
  }

  Future<void> _startExport() async {
    final audioState = context.read<AudioState>();
    final audioDuration = audioState.player.state.duration;

    final settings = await showDialog<({Duration start, Duration end, int fps})>(
      context: context,
      builder: (_) => _ExportSettingsDialog(audioDuration: audioDuration),
    );
    if (settings == null) return;

    final outputPath = await FilePicker.saveFile(
      dialogTitle: 'Save exported video',
      fileName: 'export.mp4',
      type: FileType.video,
    );
    if (outputPath == null) return;

    if (!mounted) return;
    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => _ExportDialog(
        audioPath: audioState.filePath,
        outputPath: outputPath,
        exportContext: context,
        container: ProviderScope.containerOf(context),
        startTime: settings.start,
        endTime: settings.end,
        audioDuration: audioDuration,
        fps: settings.fps,
      ),
    );
  }

  void fitWindow() async {
    if (!showJustVideo) {
      setState(() => showJustVideo = true);
      Size size = Provider.of<ImageState>(context, listen: false).imageSize;
      await windowManager.setTitleBarStyle(TitleBarStyle.hidden);
      await windowManager.setSize(Size(size.width + 4, size.height));
    } else {
      await windowManager.setTitleBarStyle(TitleBarStyle.normal);
      await windowManager.maximize();
      setState(() => showJustVideo = false);
    }
  }

  void fullScreen() async {
    if (!isFullScreen) {
      await windowManager.setFullScreen(true);
      setState(() => isFullScreen = true);
    } else {
      await windowManager.setFullScreen(false);
      setState(() => isFullScreen = false);
    }
  }

  bool audioActionInvoke(Type intent) {
    if (FocusManager.instance.primaryFocus == mainFocusNode) {
      AudioState audio = Provider.of<AudioState>(context, listen: false);
      if (audio.isLoaded) {
        switch (intent) {
          case const (PausePlayIntent):
            audio.togglePlayPause();
            break;
          case const (ForwardIntent):
            audio.forward10s();
            break;
          case const (RewindIntent):
            audio.rewind10s();
            break;
          default:
            return false;
        }
        return true;
      }
    }
    return false;
  }
}

class _ExportSettingsDialog extends StatefulWidget {
  final Duration audioDuration;
  const _ExportSettingsDialog({required this.audioDuration});

  @override
  State<_ExportSettingsDialog> createState() => _ExportSettingsDialogState();
}

class _ExportSettingsDialogState extends State<_ExportSettingsDialog> {
  late final TextEditingController _startCtrl;
  late final TextEditingController _endCtrl;
  late final TextEditingController _fpsCtrl;
  String? _error;

  @override
  void initState() {
    super.initState();
    _startCtrl = TextEditingController(text: _fmt(Duration.zero));
    _endCtrl = TextEditingController(text: _fmt(widget.audioDuration));
    _fpsCtrl = TextEditingController(text: '10');
  }

  @override
  void dispose() {
    _startCtrl.dispose();
    _endCtrl.dispose();
    _fpsCtrl.dispose();
    super.dispose();
  }

  String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$h:$m:$s';
  }

  Duration? _parse(String s) {
    final parts = s.trim().split(':');
    if (parts.length == 3) {
      final h = int.tryParse(parts[0]);
      final m = int.tryParse(parts[1]);
      final sec = int.tryParse(parts[2]);
      if (h != null && m != null && sec != null) {
        return Duration(hours: h, minutes: m, seconds: sec);
      }
    } else if (parts.length == 2) {
      final m = int.tryParse(parts[0]);
      final sec = int.tryParse(parts[1]);
      if (m != null && sec != null) return Duration(minutes: m, seconds: sec);
    }
    return null;
  }

  void _submit() {
    final start = _parse(_startCtrl.text);
    final end = _parse(_endCtrl.text);
    final fps = int.tryParse(_fpsCtrl.text);
    if (start == null || end == null) {
      setState(() => _error = 'Invalid time format (use H:MM:SS)');
      return;
    }
    if (fps == null || fps <= 0) {
      setState(() => _error = 'Invalid FPS');
      return;
    }
    if (start.isNegative || end <= start) {
      setState(() => _error = 'End must be after start, and start cannot be negative');
      return;
    }
    Navigator.of(context).pop((start: start, end: end, fps: fps));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Export settings'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _startCtrl,
            decoration: const InputDecoration(labelText: 'Start (H:MM:SS)'),
          ),
          TextField(
            controller: _endCtrl,
            decoration: const InputDecoration(labelText: 'End (H:MM:SS)'),
          ),
          TextField(
            controller: _fpsCtrl,
            decoration: const InputDecoration(labelText: 'FPS'),
            keyboardType: TextInputType.number,
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(_error!, style: const TextStyle(color: Colors.red)),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: _submit,
          child: const Text('Export'),
        ),
      ],
    );
  }
}

class _ExportDialog extends StatefulWidget {
  final String outputPath;
  final BuildContext exportContext;
  final ProviderContainer container;
  final String? audioPath;
  final Duration startTime;
  final Duration endTime;
  final Duration audioDuration;
  final int fps;

  const _ExportDialog({
    required this.outputPath,
    required this.exportContext,
    required this.container,
    required this.audioPath,
    required this.startTime,
    required this.endTime,
    required this.audioDuration,
    required this.fps,
  });

  @override
  State<_ExportDialog> createState() => _ExportDialogState();
}

class _ExportDialogState extends State<_ExportDialog> {
  int captureFrame = 0;
  int totalFrames = 0;
  int encodingFrame = 0;
  bool done = false;
  String? error;

  DateTime? start, end;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _runExport());
  }

  void _runExport() {
    final service = VideoExportService(
      context: widget.exportContext,
      parentContainer: widget.container,
    );
    start = DateTime.now();
    service
        .exportVideo(
      audioPath: widget.audioPath,
      outputPath: widget.outputPath,
      startOffset: widget.startTime,
      duration: widget.endTime - widget.startTime,
      audioDuration: widget.audioDuration,
      fps: widget.fps,
      onProgress: (_, frame, total) {
        if (mounted) {
          setState(() {
            captureFrame = frame;
            totalFrames = total;
          });
        }
      },
      onEncodingProgress: (frame, _) {
        if (mounted) setState(() => encodingFrame = frame);
      },
    )
        .then((_) {
      if (mounted) setState(() => done = true);
    }).catchError((e) {
      if (mounted) setState(() => error = e.toString());
    }).whenComplete(() {
      end = DateTime.now();
    });
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(done
          ? 'Export complete in ${end!.difference(start!).inSeconds}s'
          : error != null
              ? 'Export failed'
              : 'Exporting video...'),
      content: done
          ? Text('Saved to ${widget.outputPath}')
          : error != null
              ? Text(error!)
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Align(
                        alignment: Alignment.centerLeft,
                        child: Text('Capturing')),
                    const SizedBox(height: 4),
                    LinearProgressIndicator(
                      value:
                          totalFrames > 0 ? captureFrame / totalFrames : null,
                    ),
                    const SizedBox(height: 4),
                    Align(
                      alignment: Alignment.centerRight,
                      child: Text(totalFrames > 0
                          ? '$captureFrame / $totalFrames'
                          : 'Starting...'),
                    ),
                    const SizedBox(height: 12),
                    const Align(
                        alignment: Alignment.centerLeft,
                        child: Text('Encoding')),
                    const SizedBox(height: 4),
                    LinearProgressIndicator(
                      value:
                          totalFrames > 0 ? encodingFrame / totalFrames : null,
                    ),
                    const SizedBox(height: 4),
                    Align(
                      alignment: Alignment.centerRight,
                      child: Text(totalFrames > 0
                          ? '$encodingFrame / $totalFrames'
                          : '—'),
                    ),
                  ],
                ),
      actions: (done || error != null)
          ? [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('Close'),
              ),
            ]
          : null,
    );
  }
}
