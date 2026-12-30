import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_linkify/flutter_linkify.dart';
import 'package:path_provider/path_provider.dart';
import 'package:video_player/video_player.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/security/reputation_service.dart';
import '../../core/theme/stellar_theme.dart';
import '../../l10n/stellar_translations.dart';
import '../../domain/models/message.dart';
import 'expiry_ring.dart';
import 'reputation_prompt.dart';


class _AudioAttachmentPlayer extends StatefulWidget {
  const _AudioAttachmentPlayer({required this.bytesFuture});

  final Future<Uint8List> bytesFuture;

  @override
  State<_AudioAttachmentPlayer> createState() =>
      _AudioAttachmentPlayerState();
}

class _AudioAttachmentPlayerState extends State<_AudioAttachmentPlayer> {
  late final AudioPlayer _player;

  @override
  void initState() {
    super.initState();
    _player = AudioPlayer();
    _player.setReleaseMode(ReleaseMode.stop);
  }

  @override
  void dispose() {
    _player.dispose();
    super.dispose();
  }

  Future<void> _toggle(Uint8List bytes, PlayerState state) async {
    try {
      if (state != PlayerState.playing &&
          !await _allowCachedMedia(context, bytes)) {
        return;
      }
      if (!mounted) return;
      if (state == PlayerState.playing) {
        await _player.pause();
      } else if (state == PlayerState.paused) {
        await _player.resume();
      } else {
        await _player.play(
          BytesSource(bytes, mimeType: 'audio/mp4'),
        );
      }
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(stellarText(context, "Unable to play voice message"))),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Uint8List>(
      future: widget.bytesFuture,
      builder: (context, bytesSnapshot) {
        if (bytesSnapshot.connectionState == ConnectionState.waiting) {
          return const SizedBox(
            width: 44,
            height: 44,
            child: Center(
              child: SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          );
        }

        if (!bytesSnapshot.hasData) {
          return Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.broken_image, size: 22),
              SizedBox(width: 6),
              Text(stellarText(context, "Audio unavailable")),
            ],
          );
        }

        final bytes = bytesSnapshot.data!;

        return StreamBuilder<PlayerState>(
          stream: _player.onPlayerStateChanged,
          initialData: PlayerState.stopped,
          builder: (context, stateSnapshot) {
            final state = stateSnapshot.data ?? PlayerState.stopped;
            final playing = state == PlayerState.playing;

            return Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  tooltip: playing ? stellarText(context, "Pause voice message") : stellarText(context, "Play voice message"),
                  onPressed: () => _toggle(bytes, state),
                  icon: Icon(
                    playing ? Icons.pause_circle_filled : Icons.play_circle_fill,
                    size: 32,
                  ),
                ),
                const Flexible(
                  child: Text(
                    'Voice message',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }
}


Future<bool> _allowCachedMedia(BuildContext context, Uint8List bytes) async {
  try {
    await ReputationService.instance.checkAttachment(bytes);
    return context.mounted;
  } catch (error) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error is BlockedAttachment
            ? stellarText(context, 'Vulcan blocked this attachment')
            : stellarFriendlyError(context))),
      );
    }
    return false;
  }
}

Future<void> _openImageFullscreen(BuildContext context, Uint8List bytes) async {
  if (!await _allowCachedMedia(context, bytes) || !context.mounted) return;
  await showDialog<void>(
    context: context,
    barrierColor: Colors.black,
    builder: (dialogContext) {
      return Dialog.fullscreen(
        backgroundColor: Colors.black,
        child: Stack(
          children: [
            Positioned.fill(
              child: InteractiveViewer(
                minScale: 0.5,
                maxScale: 5.0,
                child: Center(
                  child: Image.memory(
                    bytes,
                    fit: BoxFit.contain,
                    errorBuilder: (_, __, ___) => const Icon(
                      Icons.broken_image,
                      color: Colors.white,
                      size: 48,
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              top: 12,
              right: 12,
              child: SafeArea(
                child: IconButton(
                  tooltip: stellarText(context, "Close image"),
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  icon: const Icon(
                    Icons.close,
                    color: Colors.white,
                    size: 30,
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    },
  );
}


class _VideoAttachmentPlayer extends StatefulWidget {
  const _VideoAttachmentPlayer({
    required this.bytesFuture,
    required this.extension,
  });

  final Future<Uint8List> bytesFuture;
  final String extension;

  @override
  State<_VideoAttachmentPlayer> createState() =>
      _VideoAttachmentPlayerState();
}

class _VideoAttachmentPlayerState extends State<_VideoAttachmentPlayer> {
  VideoPlayerController? _controller;
  Future<void>? _initializeFuture;
  File? _tempFile;
  bool _failed = false;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _initializeVideo();
  }

  @override
  void didUpdateWidget(covariant _VideoAttachmentPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.bytesFuture != widget.bytesFuture ||
        oldWidget.extension != widget.extension) {
      _generation++;
      final oldController = _controller;
      _controller = null;
      _initializeFuture = null;
      _failed = false;
      oldController?.dispose();

      final oldFile = _tempFile;
      _tempFile = null;
      if (oldFile != null) {
        oldFile.delete().catchError((Object _) => oldFile);
      }
      _initializeVideo();
    }
  }

  Future<void> _initializeVideo() async {
    final generation = ++_generation;

    try {
      final bytes = await widget.bytesFuture;
      if (!mounted || generation != _generation) return;

      final directory = await getTemporaryDirectory();
      final file = File(
        '${directory.path}/stellar_video_'
        '${DateTime.now().microsecondsSinceEpoch}.${widget.extension}',
      );
      await file.writeAsBytes(bytes, flush: true);

      if (!mounted || generation != _generation) {
        await file.delete().catchError((Object _) => file);
        return;
      }

      final controller = VideoPlayerController.file(file);
      _tempFile = file;
      _controller = controller;
      final initialization = controller.initialize();
      _initializeFuture = initialization;

      await initialization;
      if (!mounted || generation != _generation) return;

      await controller.setLooping(false);
      if (mounted && generation == _generation) setState(() {});
    } catch (_) {
      if (mounted && generation == _generation) {
        setState(() => _failed = true);
      }
    }
  }

  @override
  void dispose() {
    _generation++;
    _controller?.dispose();
    final file = _tempFile;
    if (file != null) {
      file.delete().catchError((Object _) => file);
    }
    super.dispose();
  }

  Future<void> _togglePlayback() async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;

    if (controller.value.isPlaying) {
      await controller.pause();
    } else {
      final bytes = await widget.bytesFuture;
      if (!mounted || !await _allowCachedMedia(context, bytes)) return;
      if (!mounted || controller != _controller) return;
      await controller.play();
    }
  }

  Widget _placeholder() {
    return SizedBox(
      width: 240,
      height: 135,
      child: Center(
        child: _failed
            ? Text(stellarText(context, "Unable to load video"))
            : const CircularProgressIndicator(strokeWidth: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final initialization = _initializeFuture;

    if (_failed || controller == null || initialization == null) {
      return _placeholder();
    }

    return FutureBuilder<void>(
      future: initialization,
      builder: (context, snapshot) {
        if (snapshot.hasError) return _placeholder();
        if (snapshot.connectionState != ConnectionState.done ||
            !controller.value.isInitialized) {
          return _placeholder();
        }

        final ratio = controller.value.aspectRatio > 0
            ? controller.value.aspectRatio
            : 16 / 9;

        return ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 280),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: ColoredBox(
              color: Colors.black,
              child: ValueListenableBuilder<VideoPlayerValue>(
                valueListenable: controller,
                builder: (context, value, child) {
                  final maxMs =
                      value.duration.inMilliseconds.clamp(1, 2147483647);
                  final currentMs =
                      value.position.inMilliseconds.clamp(0, maxMs);

                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      AspectRatio(
                        aspectRatio: ratio,
                        child: Stack(
                          alignment: Alignment.center,
                          children: [
                            VideoPlayer(controller),
                            IconButton(
                              tooltip:
                                  value.isPlaying ? 'Pause video' : 'Play video',
                              onPressed: _togglePlayback,
                              iconSize: 48,
                              color: Colors.white,
                              icon: Icon(
                                value.isPlaying
                                    ? Icons.pause_circle_filled
                                    : Icons.play_circle_fill,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Row(
                        children: [
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            tooltip:
                                value.isPlaying ? 'Pause video' : 'Play video',
                            onPressed: _togglePlayback,
                            icon: Icon(
                              value.isPlaying ? Icons.pause : Icons.play_arrow,
                            ),
                          ),
                          Expanded(
                            child: Slider(
                              min: 0,
                              max: maxMs.toDouble(),
                              value: currentMs.toDouble(),
                              onChanged: (milliseconds) {
                                controller.seekTo(
                                  Duration(
                                    milliseconds: milliseconds.round(),
                                  ),
                                );
                              },
                            ),
                          ),
                        ],
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }
}

class _AttachmentPreview extends StatefulWidget {
  const _AttachmentPreview({
    required this.blobId,
    required this.mimeType,
    required this.onLoadAttachment,
  });

  final String blobId;
  final String? mimeType;
  final Future<Uint8List> Function(String blobId) onLoadAttachment;

  @override
  State<_AttachmentPreview> createState() => _AttachmentPreviewState();
}

class _AttachmentPreviewState extends State<_AttachmentPreview> {
  late Future<Uint8List> _attachmentFuture;
  int _loadGeneration = 0;
  bool _retryable = false;
  bool _retriedOnRefresh = false;

  @override
  void initState() {
    super.initState();
    _attachmentFuture = _loadPreview();
  }

  Future<Uint8List> _loadPreview() async {
    final generation = ++_loadGeneration;
    _retryable = false;
    try {
      return await widget.onLoadAttachment(widget.blobId);
    } on BlockedAttachment {
      rethrow;
    } catch (_) {
      if (mounted && generation == _loadGeneration &&
          widget.mimeType?.toLowerCase() == 'application/pdf') {
        _retryable = true;
      }
      rethrow;
    }
  }

  void _retryPreview() {
    if (!_retryable) return;
    setState(() {
      _retriedOnRefresh = true;
      _attachmentFuture = _loadPreview();
    });
  }

  bool get _isImage =>
      widget.mimeType?.toLowerCase().startsWith('image/') == true;

  bool get _isAudio =>
      widget.mimeType?.toLowerCase().startsWith('audio/') == true;

  bool get _isVideo =>
      widget.mimeType?.toLowerCase().startsWith('video/') == true;

  String _extensionForMime(String? mimeType) {
    switch (mimeType?.toLowerCase()) {
      case 'image/jpeg':
        return 'jpg';
      case 'image/png':
        return 'png';
      case 'image/gif':
        return 'gif';
      case 'image/webp':
        return 'webp';
      case 'image/heic':
        return 'heic';
      case 'image/heif':
        return 'heif';
      case 'audio/mp4':
        return 'm4a';
      case 'video/mp4':
        return 'mp4';
      case 'video/quicktime':
        return 'mov';
      case 'application/pdf':
        return 'pdf';
      default:
        return 'bin';
    }
  }

  Future<void> _saveAttachment(BuildContext context) async {
    final bytes = await widget.onLoadAttachment(widget.blobId);
    if (!context.mounted) return;

    final extension = _extensionForMime(widget.mimeType);
    final fileName = 'attachment_${widget.blobId}.$extension';

    await FilePicker.platform.saveFile(
      dialogTitle: stellarText(context, "Save attachment"),
      fileName: fileName,
      bytes: bytes,
    );
  }

  Widget _saveButton(BuildContext context) {
    return IconButton(
      tooltip: stellarText(context, "Save attachment"),
      icon: const Icon(Icons.download),
      onPressed: () async {
        try {
          await _saveAttachment(context);
        } on BlockedAttachment {
          if (!context.mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(stellarText(context, 'Vulcan blocked this attachment'))),
          );
        } catch (_) {
          if (!context.mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(stellarText(context, "Unable to save attachment")),
            ),
          );
        }
      },
    );
  }

  @override
  void didUpdateWidget(covariant _AttachmentPreview oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (oldWidget.blobId != widget.blobId ||
        oldWidget.mimeType != widget.mimeType) {
      _retriedOnRefresh = false;
      _attachmentFuture = _loadPreview();
    } else if (_retryable && !_retriedOnRefresh) {
      // Try once on a chat refresh. Further failures require an explicit tap.
      _retriedOnRefresh = true;
      _attachmentFuture = _loadPreview();
    }
  }

  @override
  Widget build(BuildContext context) {
    // Observe errors for every MIME type, including files without a preview.
    return FutureBuilder<Uint8List>(
      future: _attachmentFuture,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return SizedBox(
            width: _isImage ? 180 : 44,
            height: _isImage ? 120 : 44,
            child: const Center(
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          );
        }
        if (snapshot.error is BlockedAttachment) {
          return _blockedAttachmentNotice(context);
        }
        final bytes = snapshot.data;
        if (bytes == null) {
          final unavailable = Text(stellarText(context, 'Attachment unavailable'));
          if (!_retryable) return unavailable;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              unavailable,
              TextButton(
                onPressed: _retryPreview,
                child: Text(stellarText(context, 'Try again')),
              ),
            ],
          );
        }
        return _buildPreview(context, bytes);
      },
    );
  }

  Widget _buildPreview(BuildContext context, Uint8List bytes) {
    if (_isAudio) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: _AudioAttachmentPlayer(
                bytesFuture: _attachmentFuture,
              ),
            ),
            _saveButton(context),
          ],
        ),
      );
    }


    if (_isVideo) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: _VideoAttachmentPlayer(
                bytesFuture: _attachmentFuture,
                extension: _extensionForMime(widget.mimeType),
              ),
            ),
            _saveButton(context),
          ],
        ),
      );
    }

    if (!_isImage) {
      final mime = widget.mimeType?.toLowerCase();

      final IconData icon;
      final String label;

      if (mime == 'application/pdf') {
        icon = Icons.picture_as_pdf;
        label = 'PDF attachment';
      } else if (mime?.startsWith('video/') == true) {
        icon = Icons.videocam;
        label = 'Video attachment';
      } else {
        icon = Icons.attach_file;
        label = 'File attachment';
      }

      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 28),
            const SizedBox(width: 10),
            Flexible(child: Text(stellarText(context, label))),
            _saveButton(context),
          ],
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        GestureDetector(
          onTap: () => _openImageFullscreen(context, bytes),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: Image.memory(
              bytes,
              width: 180,
              height: 180,
              fit: BoxFit.cover,
              errorBuilder: (errorContext, __, ___) => Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.broken_image, size: 22),
                    SizedBox(width: 8),
                    Text(stellarText(errorContext, "Attachment unavailable")),
                  ],
                ),
              ),
            ),
          ),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: _saveButton(context),
        ),
      ],
    );
  }
}

Widget _blockedAttachmentNotice(BuildContext context) {
  return Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Text(
      stellarText(context, 'Vulcan blocked this attachment'),
      style: const TextStyle(color: StellarColors.danger),
    ),
  );
}

class _EphemeralAttachmentPreview extends StatefulWidget {
  const _EphemeralAttachmentPreview({
    required this.message,
    required this.isOutgoing,
    required this.onLoadAttachment,
    required this.onBeginView,
    required this.onFinishView,
  });

  final Message message;
  final bool isOutgoing;
  final Future<Uint8List> Function(String blobId) onLoadAttachment;
  final Future<DateTime?> Function(String messageId) onBeginView;
  final Future<void> Function(String messageId) onFinishView;

  @override
  State<_EphemeralAttachmentPreview> createState() =>
      _EphemeralAttachmentPreviewState();
}

class _EphemeralAttachmentPreviewState
    extends State<_EphemeralAttachmentPreview> {
  bool _opening = false;
  bool _unavailable = false;
  bool _blocked = false;

  Future<void> _open() async {
    final preview = widget;
    final blobId = preview.message.mediaBlobId;
    if (_opening || _blocked || _unavailable || preview.isOutgoing || blobId == null) {
      return;
    }
    setState(() => _opening = true);
    var started = false;
    try {
      final openedAt = await preview.onBeginView(preview.message.messageId);
      started = openedAt != null;
      if (openedAt == null) {
        if (mounted) setState(() => _unavailable = true);
        return;
      }
      if (!mounted) return;
      final bytes = await preview.onLoadAttachment(blobId);
      if (!mounted || widget.message.mediaBlobId != blobId) return;
      final message = widget.message;
      var deadline = message.expiresAt;
      if (message.attachmentViewMode == 'timed') {
        final timedEnd = openedAt.add(Duration(seconds: message.attachmentViewSeconds));
        if (timedEnd.isBefore(deadline)) deadline = timedEnd;
      }
      // A local check can finish after expiry, navigation or backgrounding.
      if (!deadline.isAfter(DateTime.now())) {
        setState(() => _unavailable = true);
        return;
      }
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      if ((lifecycle != null && lifecycle != AppLifecycleState.resumed) ||
          ModalRoute.of(context)?.isCurrent != true) {
        return;
      }
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        barrierColor: Colors.black,
        builder: (_) => _EphemeralAttachmentViewer(
          bytes: bytes,
          mimeType: message.mediaMimeType ?? '',
          mode: message.attachmentViewMode,
          deadline: deadline,
        ),
      );
    } on BlockedAttachment {
      if (!mounted) return;
      setState(() => _blocked = true);
      if (preview.message.attachmentViewMode == 'view_once') {
        // Finishing the view removes its bubble, so retain a visible warning.
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(stellarText(context, 'Vulcan blocked this attachment')),
          ),
        );
      }
    } catch (_) {
      if (mounted) setState(() => _unavailable = true);
    } finally {
      if (started) {
        try {
          await preview.onFinishView(preview.message.messageId);
        } catch (_) {
          if (mounted) setState(() => _unavailable = true);
        }
      }
      if (mounted) {
        setState(() {
          _opening = false;
          if (started && preview.message.attachmentViewMode == 'view_once') {
            _unavailable = true;
          }
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_blocked) return _blockedAttachmentNotice(context);
    final mode = widget.message.attachmentViewMode;
    final opened = widget.message.attachmentViewOpenedAt != null;
    final expired = widget.message.expiresAt.isBefore(DateTime.now());
    final label = _unavailable || (mode == 'view_once' && opened) || expired
        ? stellarText(context, 'This media is no longer available')
        : widget.isOutgoing
            ? mode == 'view_once'
                ? stellarText(context, 'View once photo/video sent')
                : stellarText(context, 'Timed photo/video sent')
            : mode == 'view_once'
                ? stellarText(context, 'Tap to view once')
                : '${stellarText(context, 'Tap to view')} · ${widget.message.attachmentViewSeconds}s';
    return InkWell(
      onTap: (!widget.isOutgoing && !_unavailable && !expired &&
              !(mode == 'view_once' && opened))
          ? _open
          : null,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        width: 220,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
        decoration: BoxDecoration(
          color: StellarColors.bgElevated,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_opening)
              const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            else
              Icon(
                mode == 'view_once'
                    ? Icons.visibility_off_outlined
                    : Icons.timer_outlined,
                color: StellarColors.accentBlue,
              ),
            const SizedBox(width: 10),
            Flexible(child: Text(label)),
          ],
        ),
      ),
    );
  }
}

class _EphemeralAttachmentViewer extends StatefulWidget {
  const _EphemeralAttachmentViewer({
    required this.bytes,
    required this.mimeType,
    required this.mode,
    required this.deadline,
  });

  final Uint8List bytes;
  final String mimeType;
  final String mode;
  final DateTime deadline;

  @override
  State<_EphemeralAttachmentViewer> createState() =>
      _EphemeralAttachmentViewerState();
}

class _EphemeralAttachmentViewerState extends State<_EphemeralAttachmentViewer>
    with WidgetsBindingObserver {
  // Keep one video source while the countdown rebuilds every second.
  late final Future<Uint8List> _videoBytes = Future.value(widget.bytes);
  Timer? _expiry;
  Timer? _ticker;
  bool _closing = false;
  int _remaining = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final left = widget.deadline.difference(DateTime.now());
    _expiry = Timer(left, _close);
    if (widget.mode == 'timed' && left > Duration.zero) {
      _remaining = _secondsLeft(left);
      _ticker = Timer.periodic(const Duration(milliseconds: 250), (_) {
        final remaining = _secondsLeft(widget.deadline.difference(DateTime.now()));
        if (remaining <= 0) {
          _close();
        } else if (mounted && remaining != _remaining) {
          setState(() => _remaining = remaining);
        }
      });
    }
  }

  int _secondsLeft(Duration duration) =>
      (duration.inMicroseconds / Duration.microsecondsPerSecond).ceil();

  void _close() {
    if (!mounted || _closing) return;
    _expiry?.cancel();
    _ticker?.cancel();
    setState(() => _closing = true);
    _popIfCurrent();
  }

  void _popIfCurrent() {
    if (mounted && ModalRoute.of(context)?.isCurrent == true) {
      Navigator.of(context).pop();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _close();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _expiry?.cancel();
    _ticker?.cancel();
    if (!widget.mimeType.toLowerCase().startsWith('video/')) {
      PaintingBinding.instance.imageCache.evict(MemoryImage(widget.bytes));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_closing || !widget.deadline.isAfter(DateTime.now())) {
      // An incoming call can sit above this route. Only dismiss our dialog.
      if (ModalRoute.of(context)?.isCurrent == true) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _popIfCurrent());
      }
      return const SizedBox.shrink();
    }
    final isVideo = widget.mimeType.toLowerCase().startsWith('video/');
    final extension = switch (widget.mimeType.toLowerCase()) {
      'video/quicktime' => 'mov',
      _ => 'mp4',
    };
    return Dialog.fullscreen(
      backgroundColor: Colors.black,
      child: SafeArea(
        child: Stack(
          children: [
            Positioned.fill(
              child: Center(
                child: isVideo
                    ? _VideoAttachmentPlayer(
                        bytesFuture: _videoBytes,
                        extension: extension,
                      )
                    : InteractiveViewer(
                        child: Image.memory(
                          widget.bytes,
                          fit: BoxFit.contain,
                          errorBuilder: (_, __, ___) => const Icon(
                            Icons.broken_image,
                            color: Colors.white,
                            size: 48,
                          ),
                        ),
                      ),
              ),
            ),
            Positioned(
              top: 8,
              left: 12,
              child: Text(
                widget.mode == 'view_once'
                    ? stellarText(context, 'View once')
                    : '${_remaining}s',
                style: const TextStyle(color: Colors.white),
              ),
            ),
            Positioned(
              top: 0,
              right: 8,
              child: IconButton(
                tooltip: stellarText(context, 'Close'),
                onPressed: _close,
                icon: const Icon(Icons.close, color: Colors.white),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class MessageBubble extends StatelessWidget {
  const MessageBubble({
    super.key,
    required this.message,
    this.senderColor,
    this.uploadReceivedBytes,
    this.uploadTotalBytes,
    this.replyMessage,
    required this.onForward,
    required this.isOutgoing,
    required this.onReply,
    required this.onReact,
    required this.onDelete,
    this.onEdit,
    this.onReport,
    this.onRetryAfterKeyChange,
    this.onDeleteForEveryone,
    this.onTogglePin,
    required this.onLoadAttachment,
    required this.onBeginEphemeralView,
    required this.onFinishEphemeralView,
  });

  final Message message;
  final Color? senderColor;
  final int? uploadReceivedBytes;
  final int? uploadTotalBytes;
  final Message? replyMessage;
  final VoidCallback onForward;
  final bool isOutgoing;
  final VoidCallback onReply;
  final void Function(String emoji) onReact;
  final VoidCallback onDelete;
  final VoidCallback? onEdit;
  final VoidCallback? onReport;
  final VoidCallback? onRetryAfterKeyChange;
  final VoidCallback? onDeleteForEveryone;
  final VoidCallback? onTogglePin;
  final Future<Uint8List> Function(String blobId) onLoadAttachment;
  final Future<DateTime?> Function(String messageId) onBeginEphemeralView;
  final Future<void> Function(String messageId) onFinishEphemeralView;

  static const _quickReactions = ['❤️', '😂', '👍', '😮', '😢', '🙏'];

  @override
  Widget build(BuildContext context) {
    final alignment = isOutgoing ? CrossAxisAlignment.end : CrossAxisAlignment.start;
    final bubbleAlignment = isOutgoing ? Alignment.centerRight : Alignment.centerLeft;
    final senderAccent = senderColor;
    final bubbleColor = senderAccent != null
        ? senderAccent.withOpacity(0.16)
        : isOutgoing
            ? StellarColors.accentBlue.withOpacity(0.18)
            : StellarColors.bgSurface;
    final borderColor = senderAccent ??
        (isOutgoing ? StellarColors.accentBlue : Colors.transparent);

    return Dismissible(
      key: ValueKey(message.messageId),
      direction: DismissDirection.startToEnd,
      confirmDismiss: (_) async {
        onReply();
        return false; // never actually remove the tile — reply is a side effect
      },
      background: const Padding(
        padding: EdgeInsets.symmetric(horizontal: 16),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Icon(Icons.reply, color: StellarColors.accentBlue),
        ),
      ),
      child: GestureDetector(
        onLongPress: message.isEphemeralAttachment
            ? onReport
            : () => _showReactionTray(context),
        onSecondaryTap: message.isEphemeralAttachment
            ? onReport
            : () => _showReactionTray(context),
        child: Column(
          crossAxisAlignment: alignment,
          children: [
            Align(
              alignment: bubbleAlignment,
              child: Container(
                margin: const EdgeInsets.symmetric(vertical: 4),
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                constraints: BoxConstraints(
                  maxWidth: MediaQuery.of(context).size.width > 760
                      ? 560
                      : MediaQuery.of(context).size.width * 0.75,
                ),
                decoration: BoxDecoration(
                  color: bubbleColor,
                  border: Border.all(color: borderColor),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                  if (!isOutgoing || senderAccent != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 2),
                      child: Text(
                        message.senderId,
                        style: TextStyle(
                          fontSize: 11,
                          color: senderAccent ?? StellarColors.accentPurple,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  if (replyMessage != null)
                    Container(
                      width: double.infinity,
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
                      decoration: BoxDecoration(
                        color: StellarColors.bgElevated.withOpacity(0.75),
                        borderRadius: BorderRadius.circular(8),
                        border: const Border(
                          left: BorderSide(color: StellarColors.accentBlue, width: 3),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            replyMessage!.senderId,
                            style: const TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: StellarColors.accentBlue,
                            ),
                          ),
                          Text(
                            replyMessage!.mediaBlobId != null
                                ? '📎 Attachment'
                                : replyMessage!.bodyPlaintext,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 12),
                          ),
                        ],
                      ),
                    ),
                  if (message.isPinned)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 5),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.push_pin,
                            size: 12,
                            color: StellarColors.accentPurple,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            stellarText(context, 'Pinned'),
                            style: const TextStyle(
                              fontSize: 10,
                              color: StellarColors.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (message.isDeleted)
                    Text(stellarText(context, "This message was deleted"), style: const TextStyle(fontSize: 14, fontStyle: FontStyle.italic, color: StellarColors.textSecondary))
                  else if (message.mediaBlobId != null)
                    message.isEphemeralAttachment
                        ? _EphemeralAttachmentPreview(
                            message: message,
                            isOutgoing: isOutgoing,
                            onLoadAttachment: onLoadAttachment,
                            onBeginView: onBeginEphemeralView,
                            onFinishView: onFinishEphemeralView,
                          )
                        : _AttachmentPreview(
                            blobId: message.mediaBlobId!,
                            mimeType: message.mediaMimeType,
                            onLoadAttachment: onLoadAttachment,
                          )
                  else if (!message.isDeleted)
                    Linkify(
                      text: message.bodyPlaintext,
                      style: const TextStyle(fontSize: 15),
                      linkStyle: const TextStyle(
                        color: StellarColors.accentBlue,
                        decoration: TextDecoration.underline,
                      ),
                      onOpen: (link) async {
                        final rawUrl = link.url.trim();
                        var uri = Uri.tryParse(rawUrl);
                        if (uri == null) return;
                        if (uri.scheme.isEmpty) {
                          uri = Uri.tryParse('https://$rawUrl');
                        }
                        if (uri == null ||
                            (uri.scheme != 'https' && uri.scheme != 'http') ||
                            uri.host.isEmpty) {
                          return;
                        }

                        try {
                          if (!await confirmReputationLink(context, uri) || !context.mounted) return;
                          final opened = await launchUrl(
                            uri,
                            mode: Platform.isAndroid || Platform.isIOS
                                ? LaunchMode.inAppBrowserView
                                : LaunchMode.externalApplication,
                          );
                          if (!opened && context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(stellarText(context, 'Unable to open link')),
                              ),
                            );
                          }
                        } catch (_) {
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(stellarText(context, 'Unable to open link')),
                            ),
                          );
                        }
                      },
                    ),
                  if (isOutgoing && message.status == MessageStatus.keyChanged &&
                      !message.isDeleted && !message.isExpired)
                    TextButton.icon(
                      onPressed: onRetryAfterKeyChange,
                      icon: const Icon(Icons.refresh, size: 17),
                      label: Text(stellarText(context,
                          'Key changed. Send again to verified contact')),
                    ),
                  if (isOutgoing &&
                      uploadTotalBytes != null &&
                      uploadTotalBytes! > 0 &&
                      message.status == MessageStatus.sending) ...[
                    const SizedBox(height: 8),
                    SizedBox(
                      width: 220,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          LinearProgressIndicator(
                            value: (uploadReceivedBytes ?? 0) /
                                uploadTotalBytes!,
                            minHeight: 3,
                            backgroundColor: StellarColors.bgElevated,
                            color: StellarColors.accentBlue,
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '${stellarText(context, 'Uploading')} ${(((uploadReceivedBytes ?? 0) / uploadTotalBytes!) * 100).floor()}% · '
                            '${_formatBytes(uploadReceivedBytes ?? 0)} / '
                            '${_formatBytes(uploadTotalBytes!)}',
                            style: const TextStyle(
                              fontSize: 11,
                              color: StellarColors.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 4),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (message.editRevision > 0) Text('${stellarText(context, "Edited")} · ', style: const TextStyle(fontSize: 11, color: StellarColors.textSecondary)),
                      Text(_formatTime(message.sentAt),
                          style: const TextStyle(fontSize: 11, color: StellarColors.textSecondary)),
                      const SizedBox(width: 6),
                      ExpiryRing(expiresAt: message.expiresAt, size: 12),
                      if (isOutgoing) ...[
                        const SizedBox(width: 6),
                        _StatusTicks(status: message.status),
                      ],
                    ],
                  ),
                ],
                ),
              ),
            ),
            if (message.reactions.isNotEmpty)
              Wrap(
                spacing: 4,
                children: message.reactions
                    .map((r) => Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: StellarColors.bgElevated,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(r.emoji, style: const TextStyle(fontSize: 12)),
                        ))
                    .toList(),
              ),
          ],
        ),
      ),
    );
  }

  void _showReactionTray(BuildContext context) {
    showModalBottomSheet(
      isScrollControlled: true,
      context: context,
      backgroundColor: StellarColors.bgElevated,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!message.isDeleted) Wrap(
                spacing: 16,
                children: _quickReactions
                    .map(
                      (emoji) => GestureDetector(
                        onTap: () {
                          onReact(emoji);
                          Navigator.pop(sheetContext);
                        },
                        child: Text(
                          emoji,
                          style: const TextStyle(fontSize: 28),
                        ),
                      ),
                    )
                    .toList(),
              ),
              const SizedBox(height: 12),
              const Divider(),
              if (message.isPinned == false && !message.isDeleted)
                ListTile(leading: const Icon(Icons.push_pin_outlined), title: Text(stellarText(context, "Pin message")), onTap: () { Navigator.pop(sheetContext); onTogglePin?.call(); }),
              if (message.isPinned && !message.isDeleted)
                ListTile(leading: const Icon(Icons.push_pin), title: Text(stellarText(context, "Unpin message")), onTap: () { Navigator.pop(sheetContext); onTogglePin?.call(); }),
              if (isOutgoing && !message.isDeleted && message.mediaBlobId == null)
                ListTile(leading: const Icon(Icons.edit_outlined), title: Text(stellarText(context, "Edit message")), onTap: () { Navigator.pop(sheetContext); onEdit?.call(); }),
              if (isOutgoing && !message.isDeleted)
                ListTile(leading: const Icon(Icons.delete_forever_outlined, color: StellarColors.danger), title: Text(stellarText(context, "Delete for everyone")), onTap: () { Navigator.pop(sheetContext); onDeleteForEveryone?.call(); }),
              if (!message.isEphemeralAttachment)
              ListTile(
                leading: const Icon(Icons.forward, color: StellarColors.accentBlue),
                title: Text(stellarText(context, "Forward message")),
                onTap: () {
                  Navigator.pop(sheetContext);
                  onForward();
                },
              ),
              if (onReport != null) ListTile(
                leading: const Icon(Icons.flag_outlined),
                title: Text(stellarText(context, 'Report message')),
                onTap: () {
                  Navigator.pop(sheetContext);
                  onReport!();
                },
              ),
              if (!message.isDeleted) ListTile(
                leading: const Icon(
                  Icons.delete_outline,
                  color: StellarColors.danger,
                ),
                title: Text(stellarText(context, "Delete for me")),
                onTap: () {
                  Navigator.pop(sheetContext);
                  onDelete();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _formatTime(DateTime dt) {
    final hour = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
    final minute = dt.minute.toString().padLeft(2, '0');
    final period = dt.hour >= 12 ? 'PM' : 'AM';
    return '$hour:$minute $period';
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(0)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}

class _StatusTicks extends StatelessWidget {
  const _StatusTicks({required this.status});
  final MessageStatus status;

  @override
  Widget build(BuildContext context) {
    IconData icon;
    Color color = StellarColors.textSecondary;
    switch (status) {
      case MessageStatus.sending:
        icon = Icons.schedule;
        break;
      case MessageStatus.sent:
        icon = Icons.check;
        break;
      case MessageStatus.delivered:
        icon = Icons.done_all;
        break;
      case MessageStatus.read:
        icon = Icons.done_all;
        color = StellarColors.success;
        break;
      case MessageStatus.keyChanged:
      case MessageStatus.failed:
        icon = Icons.error_outline;
        color = StellarColors.danger;
        break;
    }
    return Icon(icon, size: 12, color: color);
  }
}
