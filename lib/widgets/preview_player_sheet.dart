import 'dart:async';
import 'dart:io';
import 'package:android_intent_plus/android_intent.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import '../models/channel_models.dart';
import '../services/trai_service.dart';

class PreviewPlayerPage extends StatefulWidget {
  final ChannelItem channel;
  final VoidCallback onCastToTv;

  const PreviewPlayerPage({
    super.key,
    required this.channel,
    required this.onCastToTv,
  });

  @override
  State<PreviewPlayerPage> createState() => _PreviewPlayerPageState();
}

class _PreviewPlayerPageState extends State<PreviewPlayerPage> {
  Player? _player;
  VideoController? _videoController;
  final List<StreamSubscription<dynamic>> _subs = [];
  Timer? _hideControlsTimer;
  Timer? _loadTimeoutTimer;

  bool _loading = true;
  bool _buffering = false;
  bool _playing = false;
  bool _hasVideoFrames = false;
  bool _muted = false;
  bool _fullscreen = false;
  bool _fillScreen = false;
  bool _showControls = true;
  bool _swDecode = false;
  bool _triedSwFallback = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _initPlayer(useSoftwareDecode: false);
  }

  Future<void> _disposePlayer() async {
    _hideControlsTimer?.cancel();
    _loadTimeoutTimer?.cancel();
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

  bool _isFatalStreamError(String raw) {
    final low = raw.toLowerCase();
    // Ignore non-fatal mpv warnings such as "--force-seekable=yes" on live IPTV
    const ignored = [
      'force-seekable',
      'cannot seek',
      'seeking',
      'cue',
      'chapter',
      'subtitle',
      'metadata',
      'deprecated',
    ];
    if (ignored.any(low.contains)) return false;

    const fatalHints = [
      'failed to open',
      'error opening',
      'unable to open',
      'http error',
      '403',
      '404',
      '500',
      '502',
      '503',
      'connection refused',
      'timed out',
      'protocol not found',
      'invalid data',
      'no audio or video',
      'unrecognized',
      'could not resolve',
      'unreachable',
    ];
    return fatalHints.any(low.contains);
  }

  Future<void> _applyMpvLiveOptions(
    Player player, {
    required bool useSoftwareDecode,
  }) async {
    if (player.platform is! NativePlayer) return;
    final np = player.platform as NativePlayer;
    final props = <String, String>{
      'cache': 'yes',
      'cache-secs': '15',
      'demuxer-readahead-secs': '15',
      'demuxer-max-bytes': '33554432',
      'demuxer-max-back-bytes': '16777216',
      'cache-pause': 'yes',
      'cache-pause-initial': 'yes',
      'cache-pause-wait': '3',
      'framedrop': 'vo',
      'video-sync': 'audio',
      'hwdec': useSoftwareDecode ? 'no' : 'auto-safe',
      if (useSoftwareDecode) 'vd-lavc-threads': '4',
      if (useSoftwareDecode) 'vd-lavc-fast': 'yes',
      'tls-verify': 'no',
      'network-timeout': '15',
      'demuxer-lavf-o':
          'http_persistent=1,reconnect=1,reconnect_streamed=1,reconnect_delay_max=5',
    };
    for (final entry in props.entries) {
      try {
        await np.setProperty(entry.key, entry.value);
      } catch (_) {}
    }
  }

  void _scheduleHideControls() {
    _hideControlsTimer?.cancel();
    if (_playing && _error == null) {
      _hideControlsTimer = Timer(const Duration(seconds: 4), () {
        if (mounted && _playing) {
          setState(() => _showControls = false);
        }
      });
    }
  }

  Future<void> _initPlayer({required bool useSoftwareDecode}) async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _buffering = true;
      _hasVideoFrames = false;
      _error = null;
      _swDecode = useSoftwareDecode;
      _showControls = true;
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
    await _applyMpvLiveOptions(player, useSoftwareDecode: useSoftwareDecode);

    _player = player;
    _videoController = controller;

    _loadTimeoutTimer = Timer(const Duration(seconds: 16), () {
      if (!mounted || _hasVideoFrames || _error != null) return;
      if (!useSoftwareDecode && !_triedSwFallback) {
        _triedSwFallback = true;
        _initPlayer(useSoftwareDecode: true);
      } else {
        setState(() {
          _loading = false;
          _buffering = false;
          _error = 'Stream took too long to respond. Try MX / VLC or Retry.';
          _showControls = true;
        });
      }
    });

    _subs.add(
      player.stream.playing.listen((isPlaying) {
        if (!mounted) return;
        setState(() {
          _playing = isPlaying;
          if (isPlaying) _loading = false;
        });
        if (isPlaying) _scheduleHideControls();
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
        if (w != null && w > 0) {
          _loadTimeoutTimer?.cancel();
          setState(() {
            _hasVideoFrames = true;
            _loading = false;
            _error = null;
          });
          _scheduleHideControls();
        }
      }),
    );

    _subs.add(
      player.stream.error.listen((errMsg) {
        if (!mounted || errMsg.trim().isEmpty) return;
        if (_hasVideoFrames || !_isFatalStreamError(errMsg)) return;
        _loadTimeoutTimer?.cancel();

        if (!useSoftwareDecode && !_triedSwFallback) {
          _triedSwFallback = true;
          _initPlayer(useSoftwareDecode: true);
          return;
        }
        setState(() {
          _loading = false;
          _buffering = false;
          _error = errMsg;
          _showControls = true;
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
      _scheduleHideControls();
    } catch (e) {
      _loadTimeoutTimer?.cancel();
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

  Future<void> _setFullscreen(bool enter) async {
    setState(() {
      _fullscreen = enter;
      _showControls = true;
    });
    if (enter) {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    } else {
      await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }
    _scheduleHideControls();
  }

  Future<void> _openExternalPlayer() async {
    if (!Platform.isAndroid) return;
    try {
      final intent = AndroidIntent(
        action: 'action_view',
        data: widget.channel.url,
        type: 'video/*',
      );
      await intent.launch();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('No external video player found (install MX Player or VLC): $e'),
          backgroundColor: const Color(0xFFEF4444),
        ),
      );
    }
  }

  @override
  void dispose() {
    _hideControlsTimer?.cancel();
    _loadTimeoutTimer?.cancel();
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
    _player?.dispose();
    super.dispose();
  }

  Widget _buildVideoSurface(VideoController? controller, Player? player) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        setState(() => _showControls = !_showControls);
        if (_showControls) _scheduleHideControls();
      },
      child: Container(
        color: Colors.black,
        child: Stack(
          alignment: Alignment.center,
          children: [
            if (controller != null && _error == null)
              SizedBox.expand(
                child: Video(
                  controller: controller,
                  controls: NoVideoControls,
                  fit: _fillScreen ? BoxFit.cover : BoxFit.contain,
                ),
              ),
            if ((_loading || _buffering) && _error == null)
              Container(
                color: _loading ? Colors.black87 : Colors.black26,
                alignment: Alignment.center,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const CircularProgressIndicator(color: Color(0xFF3B82F6)),
                    if (_loading) ...[
                      const SizedBox(height: 10),
                      const Text(
                        'Connecting to live stream...',
                        style: TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
                      ),
                    ],
                  ],
                ),
              ),
            if (_error != null)
              Container(
                color: Colors.black87,
                padding: const EdgeInsets.all(20),
                alignment: Alignment.center,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.error_outline,
                      color: Color(0xFFEF4444),
                      size: 36,
                    ),
                    const SizedBox(height: 10),
                    Text(
                      _error!,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Color(0xFFF8FAFC), fontSize: 12),
                    ),
                    const SizedBox(height: 14),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      alignment: WrapAlignment.center,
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
                        ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF10B981),
                            foregroundColor: Colors.white,
                          ),
                          onPressed: _openExternalPlayer,
                          icon: const Icon(Icons.open_in_new, size: 16),
                          label: const Text('MX / VLC'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            if (_fullscreen && _showControls && _error == null)
              Positioned(
                top: 12,
                left: 16,
                right: 16,
                child: SafeArea(
                  bottom: false,
                  child: Row(
                    children: [
                      IconButton(
                        style: IconButton.styleFrom(backgroundColor: Colors.black54),
                        onPressed: () => _setFullscreen(false),
                        icon: const Icon(Icons.arrow_back, color: Colors.white),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          widget.channel.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 15,
                            fontWeight: FontWeight.bold,
                            shadows: [Shadow(color: Colors.black, blurRadius: 6)],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            if (!_loading && _error == null && player != null && _showControls)
              Positioned(
                bottom: 10,
                left: 12,
                right: 12,
                child: SafeArea(
                  top: false,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: Colors.black.withOpacity(0.68),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Row(
                      children: [
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: () {
                            player.playOrPause();
                            _scheduleHideControls();
                          },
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
                            _scheduleHideControls();
                          },
                          icon: Icon(
                            _muted ? Icons.volume_off : Icons.volume_up,
                            color: Colors.white,
                          ),
                        ),
                        const Spacer(),
                        IconButton(
                          tooltip: _fillScreen ? 'Fit Video' : 'Fill Screen',
                          visualDensity: VisualDensity.compact,
                          onPressed: () {
                            setState(() => _fillScreen = !_fillScreen);
                            _scheduleHideControls();
                          },
                          icon: Icon(
                            _fillScreen ? Icons.fit_screen : Icons.crop_free,
                            color: Colors.white,
                          ),
                        ),
                        IconButton(
                          tooltip: _fullscreen ? 'Exit Fullscreen' : 'Fullscreen',
                          visualDensity: VisualDensity.compact,
                          onPressed: () => _setFullscreen(!_fullscreen),
                          icon: Icon(
                            _fullscreen ? Icons.fullscreen_exit : Icons.fullscreen,
                            color: Colors.white,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = _videoController;
    final player = _player;

    return PopScope(
      canPop: !_fullscreen,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _fullscreen) {
          _setFullscreen(false);
        }
      },
      child: Scaffold(
        backgroundColor: _fullscreen ? Colors.black : const Color(0xFF0F172A),
        appBar: _fullscreen
            ? null
            : AppBar(
                backgroundColor: const Color(0xFF020617),
                elevation: 0,
                title: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.channel.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                    ),
                    Text(
                      '${widget.channel.group} · ${_swDecode ? "SW Decode" : "Auto Decode"}',
                      style: const TextStyle(fontSize: 11, color: Color(0xFF94A3B8)),
                    ),
                  ],
                ),
                actions: [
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
                    tooltip: 'Fullscreen',
                    onPressed: () => _setFullscreen(true),
                    icon: const Icon(Icons.fullscreen),
                  ),
                ],
              ),
        body: _fullscreen
            ? SizedBox.expand(child: _buildVideoSurface(controller, player))
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  AspectRatio(
                    aspectRatio: 16 / 9,
                    child: _buildVideoSurface(controller, player),
                  ),
                  Expanded(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Container(
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: const Color(0xFF1E293B),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(color: const Color(0xFF334155)),
                            ),
                            child: Row(
                              children: [
                                Container(
                                  width: 44,
                                  height: 44,
                                  decoration: BoxDecoration(
                                    color: const Color(0xFF0B1220),
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  padding: const EdgeInsets.all(6),
                                  child: widget.channel.logo.isNotEmpty
                                      ? Image.network(
                                          widget.channel.logo,
                                          fit: BoxFit.contain,
                                          errorBuilder: (_, __, ___) =>
                                              const Icon(Icons.tv, color: Color(0xFF94A3B8)),
                                        )
                                      : const Icon(Icons.tv, color: Color(0xFF94A3B8)),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        widget.channel.name,
                                        style: const TextStyle(
                                          fontSize: 15,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        '${widget.channel.group} · Live FTA Stream',
                                        style: const TextStyle(
                                          fontSize: 12,
                                          color: Color(0xFF94A3B8),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 14),
                          SizedBox(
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
                          const SizedBox(height: 10),
                          SizedBox(
                            height: 46,
                            child: OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                side: const BorderSide(color: Color(0xFF334155)),
                                foregroundColor: const Color(0xFFE2E8F0),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12),
                                ),
                              ),
                              onPressed: _openExternalPlayer,
                              icon: const Icon(Icons.open_in_new, size: 18),
                              label: const Text('Open in MX Player / VLC'),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}
