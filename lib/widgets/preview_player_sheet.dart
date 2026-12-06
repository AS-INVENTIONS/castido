import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import '../models/channel_models.dart';
import '../services/trai_service.dart';

class PreviewPlayerSheet extends StatefulWidget {
  final ChannelItem channel;
  final VoidCallback onCastToTv;

  const PreviewPlayerSheet({
    super.key,
    required this.channel,
    required this.onCastToTv,
  });

  @override
  State<PreviewPlayerSheet> createState() => _PreviewPlayerSheetState();
}

class _PreviewPlayerSheetState extends State<PreviewPlayerSheet> {
  Player? _player;
  VideoController? _videoController;
  final List<StreamSubscription<dynamic>> _subs = [];

  bool _loading = true;
  bool _buffering = false;
  bool _playing = false;
  bool _muted = false;
  bool _fullscreen = false;
  bool _swDecode = false;
  bool _triedSwFallback = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _initPlayer(useSoftwareDecode: false);
  }

  Future<void> _disposePlayer() async {
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    final old = _player;
    _player = null;
    _videoController = null;
    if (old != null) {
      await old.dispose();
    }
  }

  Future<void> _initPlayer({required bool useSoftwareDecode}) async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _buffering = true;
      _error = null;
      _swDecode = useSoftwareDecode;
    });

    await _disposePlayer();

    final ua = widget.channel.userAgent.isNotEmpty
        ? widget.channel.userAgent
        : TraiService.userAgent;

    final player = Player();
    final controller = VideoController(
      player,
      configuration: VideoControllerConfiguration(
        enableHardwareAcceleration: !useSoftwareDecode,
      ),
    );

    _player = player;
    _videoController = controller;

    _subs.add(
      player.stream.playing.listen((isPlaying) {
        if (!mounted) return;
        setState(() {
          _playing = isPlaying;
          if (isPlaying) _loading = false;
        });
      }),
    );

    _subs.add(
      player.stream.buffering.listen((isBuffering) {
        if (!mounted) return;
        setState(() => _buffering = isBuffering);
      }),
    );

    _subs.add(
      player.stream.width.listen((w) {
        if (!mounted) return;
        if (w != null && w > 0 && _loading) {
          setState(() => _loading = false);
        }
      }),
    );

    _subs.add(
      player.stream.error.listen((errMsg) {
        if (!mounted || errMsg.trim().isEmpty) return;
        if (!useSoftwareDecode && !_triedSwFallback) {
          _triedSwFallback = true;
          _initPlayer(useSoftwareDecode: true);
          return;
        }
        setState(() {
          _loading = false;
          _buffering = false;
          _error = errMsg;
        });
      }),
    );

    try {
      await player.setVolume(_muted ? 0.0 : 100.0);
      await player.open(
        Media(
          widget.channel.url,
          httpHeaders: {'User-Agent': ua},
        ),
        play: true,
      );
      if (!mounted) return;
      setState(() => _loading = false);
    } catch (e) {
      if (!useSoftwareDecode && !_triedSwFallback) {
        _triedSwFallback = true;
        await _initPlayer(useSoftwareDecode: true);
        return;
      }
      if (!mounted) return;
      setState(() {
        _loading = false;
        _buffering = false;
        _error = 'Stream preview failed: $e';
      });
    }
  }

  Future<void> _toggleFullscreen() async {
    setState(() => _fullscreen = !_fullscreen);
    if (_fullscreen) {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
  }

  @override
  void dispose() {
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
    _player?.dispose();
    super.dispose();
  }

  Widget _buildVideoBox(VideoController? controller, Player? player) {
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: Colors.black,
        borderRadius: BorderRadius.circular(_fullscreen ? 0 : 12),
      ),
      child: Stack(
        alignment: Alignment.center,
        children: [
          if (controller != null && _error == null)
            Video(
              controller: controller,
              controls: NoVideoControls,
              fit: BoxFit.contain,
            ),
          if ((_loading || _buffering) && _error == null)
            Container(
              color: _loading ? Colors.black87 : Colors.black26,
              alignment: Alignment.center,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const CircularProgressIndicator(
                    color: Color(0xFF3B82F6),
                  ),
                  if (_loading) ...[
                    const SizedBox(height: 10),
                    const Text(
                      'Loading live stream...',
                      style: TextStyle(
                        color: Color(0xFF94A3B8),
                        fontSize: 12,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          if (_error != null)
            Container(
              color: Colors.black87,
              padding: const EdgeInsets.all(16),
              alignment: Alignment.center,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.error_outline,
                    color: Color(0xFFEF4444),
                    size: 32,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    _error!,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Color(0xFFF8FAFC),
                      fontSize: 12,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    children: [
                      OutlinedButton(
                        onPressed: () {
                          _triedSwFallback = false;
                          _initPlayer(useSoftwareDecode: false);
                        },
                        child: const Text('Retry'),
                      ),
                      if (!_swDecode)
                        ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF334155),
                            foregroundColor: Colors.white,
                          ),
                          onPressed: () {
                            _triedSwFallback = true;
                            _initPlayer(useSoftwareDecode: true);
                          },
                          child: const Text('SW Decode'),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          if (!_loading && _error == null && player != null)
            Positioned(
              bottom: 8,
              left: 8,
              right: 8,
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 8,
                  vertical: 4,
                ),
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      onPressed: () => player.playOrPause(),
                      icon: Icon(
                        _playing ? Icons.pause : Icons.play_arrow,
                        color: Colors.white,
                      ),
                    ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      onPressed: () async {
                        final nextMuted = !_muted;
                        await player.setVolume(nextMuted ? 0.0 : 100.0);
                        if (!mounted) return;
                        setState(() => _muted = nextMuted);
                      },
                      icon: Icon(
                        _muted ? Icons.volume_off : Icons.volume_up,
                        color: Colors.white,
                      ),
                    ),
                    const Spacer(),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      onPressed: _toggleFullscreen,
                      icon: Icon(
                        _fullscreen
                            ? Icons.fullscreen_exit
                            : Icons.fullscreen,
                        color: Colors.white,
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = _videoController;
    final player = _player;

    return SafeArea(
      child: Container(
        decoration: const BoxDecoration(
          color: Color(0xFF0F172A),
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        padding: EdgeInsets.all(_fullscreen ? 0 : 16),
        child: Column(
          mainAxisSize: _fullscreen ? MainAxisSize.max : MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!_fullscreen) ...[
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: BoxDecoration(
                    color: const Color(0xFF334155),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.channel.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                            color: Color(0xFFF8FAFC),
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${widget.channel.group} · Live Preview · ${_swDecode ? "SW Decode" : "Auto Decode"}',
                          style: const TextStyle(
                            fontSize: 12,
                            color: Color(0xFF94A3B8),
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: _swDecode ? 'Switch to Auto Decode' : 'Force SW Decode',
                    onPressed: () {
                      _triedSwFallback = true;
                      _initPlayer(useSoftwareDecode: !_swDecode);
                    },
                    icon: Icon(
                      _swDecode ? Icons.memory : Icons.speed,
                      color: const Color(0xFF94A3B8),
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close, color: Color(0xFF94A3B8)),
                  ),
                ],
              ),
              const SizedBox(height: 12),
            ],
            if (_fullscreen)
              Expanded(child: _buildVideoBox(controller, player))
            else
              AspectRatio(
                aspectRatio: 16 / 9,
                child: _buildVideoBox(controller, player),
              ),
            if (!_fullscreen) ...[
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: SizedBox(
                      height: 48,
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF3B82F6),
                          foregroundColor: Colors.white,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                        onPressed: () {
                          Navigator.of(context).pop();
                          widget.onCastToTv();
                        },
                        icon: const Icon(Icons.cast),
                        label: const Text(
                          'Cast to TV',
                          style: TextStyle(fontWeight: FontWeight.bold),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
