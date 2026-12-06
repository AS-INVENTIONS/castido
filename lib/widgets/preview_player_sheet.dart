import 'dart:async';
import 'dart:io';
import 'package:android_intent_plus/android_intent.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import '../models/channel_models.dart';
import '../services/local_hls_proxy.dart';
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
  // Web HLS.js engine
  WebViewController? _webCtrl;
  bool _useWebHls = true;
  bool _triedMpvFallback = false;

  // Native MPV (media_kit) fallback engine
  Player? _player;
  VideoController? _videoController;
  final List<StreamSubscription<dynamic>> _subs = [];
  Timer? _mpvWatchdogTimer;
  Duration? _lastMpvPos;
  int _mpvStuckTicks = 0;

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
    _startWebHlsEngine();
  }

  Future<void> _cleanupEngines() async {
    _hideControlsTimer?.cancel();
    _loadTimeoutTimer?.cancel();
    _mpvWatchdogTimer?.cancel();

    final web = _webCtrl;
    _webCtrl = null;
    if (web != null) {
      try {
        await web.loadRequest(Uri.parse('about:blank'));
      } catch (_) {}
    }

    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    final oldPlayer = _player;
    _player = null;
    _videoController = null;
    if (oldPlayer != null) {
      await oldPlayer.dispose();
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

  Future<void> _startWebHlsEngine() async {
    if (!mounted) return;
    setState(() {
      _useWebHls = true;
      _loading = true;
      _buffering = true;
      _playing = false;
      _hasVideoFrames = false;
      _error = null;
      _showControls = true;
    });

    await _cleanupEngines();

    try {
      await LocalHlsProxy.instance.ensureStarted();
      final ua = widget.channel.userAgent.isNotEmpty
          ? widget.channel.userAgent
          : TraiService.userAgent;
      final playerUrl = LocalHlsProxy.instance.buildPlayerUrl(
        widget.channel.url,
        userAgent: ua,
      );

      final ctrl = WebViewController();
      await ctrl.setJavaScriptMode(JavaScriptMode.unrestricted);
      await ctrl.setBackgroundColor(Colors.black);
      await ctrl.addJavaScriptChannel(
        'CastidoPlayer',
        onMessageReceived: (JavaScriptMessage msg) {
          if (!mounted || !_useWebHls) return;
          final text = msg.message;
          if (text == 'playing') {
            _loadTimeoutTimer?.cancel();
            setState(() {
              _loading = false;
              _buffering = false;
              _playing = true;
              _hasVideoFrames = true;
              _error = null;
            });
            _scheduleHideControls();
          } else if (text == 'buffering') {
            setState(() => _buffering = true);
          } else if (text == 'paused') {
            setState(() {
              _playing = false;
              _showControls = true;
            });
          } else if (text == 'muted') {
            setState(() => _muted = true);
          } else if (text == 'tap') {
            setState(() => _showControls = !_showControls);
            if (_showControls) _scheduleHideControls();
          } else if (text.startsWith('fatal:')) {
            _loadTimeoutTimer?.cancel();
            if (!_triedMpvFallback) {
              _triedMpvFallback = true;
              _startMpvEngine(useSoftwareDecode: false);
            } else {
              setState(() {
                _loading = false;
                _buffering = false;
                _error = 'Stream failed (${text.substring(6)})';
                _showControls = true;
              });
            }
          }
        },
      );

      if (ctrl.platform is AndroidWebViewController) {
        final androidCtrl = ctrl.platform as AndroidWebViewController;
        await androidCtrl.setMediaPlaybackRequiresUserGesture(false);
      }

      _loadTimeoutTimer = Timer(const Duration(seconds: 18), () {
        if (!mounted || !_useWebHls || _hasVideoFrames || _error != null) return;
        if (!_triedMpvFallback) {
          _triedMpvFallback = true;
          _startMpvEngine(useSoftwareDecode: false);
        } else {
          setState(() {
            _loading = false;
            _buffering = false;
            _error = 'Stream took too long to load. Try MPV or MX / VLC.';
            _showControls = true;
          });
        }
      });

      if (!mounted) return;
      setState(() => _webCtrl = ctrl);
      await ctrl.loadRequest(Uri.parse(playerUrl));
    } catch (e) {
      if (!_triedMpvFallback) {
        _triedMpvFallback = true;
        await _startMpvEngine(useSoftwareDecode: false);
        return;
      }
      if (!mounted) return;
      setState(() {
        _loading = false;
        _buffering = false;
        _error = 'Preview failed: $e';
      });
    }
  }

  bool _isFatalMpvError(String raw) {
    final low = raw.toLowerCase();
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
    // Live HLS tuning for media_kit: disable static-file buffer lockup
    final props = <String, String>{
      'cache': 'no',
      'untimed': 'yes',
      'hwdec': useSoftwareDecode ? 'no' : 'mediacodec',
      'framedrop': 'vo',
      'video-sync': 'display-resample',
      if (useSoftwareDecode) 'vd-lavc-threads': '4',
      if (useSoftwareDecode) 'vd-lavc-fast': 'yes',
      'tls-verify': 'no',
      'network-timeout': '15',
      'demuxer-lavf-o':
          'http_persistent=1,live_start_index=-1,reconnect=1,reconnect_streamed=1,reconnect_delay_max=5',
    };
    for (final entry in props.entries) {
      try {
        await np.setProperty(entry.key, entry.value);
      } catch (_) {}
    }
  }

  Future<void> _startMpvEngine({required bool useSoftwareDecode}) async {
    if (!mounted) return;
    setState(() {
      _useWebHls = false;
      _loading = true;
      _buffering = true;
      _playing = false;
      _hasVideoFrames = false;
      _error = null;
      _swDecode = useSoftwareDecode;
      _showControls = true;
    });

    await _cleanupEngines();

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
    _lastMpvPos = null;
    _mpvStuckTicks = 0;

    _loadTimeoutTimer = Timer(const Duration(seconds: 16), () {
      if (!mounted || _useWebHls || _hasVideoFrames || _error != null) return;
      if (!useSoftwareDecode && !_triedSwFallback) {
        _triedSwFallback = true;
        _startMpvEngine(useSoftwareDecode: true);
      } else {
        setState(() {
          _loading = false;
          _buffering = false;
          _error = 'Stream took too long to respond. Try HLS.js or MX / VLC.';
          _showControls = true;
        });
      }
    });

    _mpvWatchdogTimer = Timer.periodic(const Duration(seconds: 4), (_) async {
      if (!mounted || _useWebHls || _player == null) return;
      if (_playing) {
        final pos = _player!.state.position;
        if (_lastMpvPos != null && pos == _lastMpvPos) {
          _mpvStuckTicks++;
          if (_mpvStuckTicks >= 3) {
            _mpvStuckTicks = 0;
            try {
              await _player!.open(
                Media(widget.channel.url, httpHeaders: {'User-Agent': ua}),
                play: true,
              );
            } catch (_) {}
          }
        } else {
          _mpvStuckTicks = 0;
        }
        _lastMpvPos = pos;
      }
    });

    _subs.add(
      player.stream.playing.listen((isPlaying) {
        if (!mounted || _useWebHls) return;
        setState(() {
          _playing = isPlaying;
          if (isPlaying) _loading = false;
        });
        if (isPlaying) _scheduleHideControls();
      }),
    );

    _subs.add(
      player.stream.buffering.listen((isBuffering) {
        if (!mounted || _useWebHls) return;
        setState(() => _buffering = isBuffering);
      }),
    );

    _subs.add(
      player.stream.width.listen((w) {
        if (!mounted || _useWebHls) return;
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
        if (!mounted || _useWebHls || errMsg.trim().isEmpty) return;
        if (_hasVideoFrames || !_isFatalMpvError(errMsg)) return;
        _loadTimeoutTimer?.cancel();

        if (!useSoftwareDecode && !_triedSwFallback) {
          _triedSwFallback = true;
          _startMpvEngine(useSoftwareDecode: true);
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
        await _startMpvEngine(useSoftwareDecode: true);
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

  Future<void> _togglePlayPause() async {
    if (_useWebHls && _webCtrl != null) {
      await _webCtrl!.runJavaScript('window.__castidoPlayToggle && window.__castidoPlayToggle();');
    } else if (_player != null) {
      await _player!.playOrPause();
    }
    _scheduleHideControls();
  }

  Future<void> _toggleMute() async {
    final nextMuted = !_muted;
    if (_useWebHls && _webCtrl != null) {
      await _webCtrl!.runJavaScript('window.__castidoSetMuted && window.__castidoSetMuted($nextMuted);');
    } else if (_player != null) {
      await _player!.setVolume(nextMuted ? 0.0 : 100.0);
    }
    if (!mounted) return;
    setState(() => _muted = nextMuted);
    _scheduleHideControls();
  }

  Future<void> _toggleFitFill() async {
    final nextFill = !_fillScreen;
    if (_useWebHls && _webCtrl != null) {
      await _webCtrl!.runJavaScript('window.__castidoSetFit && window.__castidoSetFit($nextFill);');
    }
    if (!mounted) return;
    setState(() => _fillScreen = nextFill);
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
    _mpvWatchdogTimer?.cancel();
    _webCtrl?.loadRequest(Uri.parse('about:blank'));
    _webCtrl = null;
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
    _player?.dispose();
    super.dispose();
  }

  Widget _buildVideoSurface() {
    final videoChild = _useWebHls
        ? (_webCtrl != null && _error == null
            ? WebViewWidget(controller: _webCtrl!)
            : const SizedBox.shrink())
        : (_videoController != null && _error == null
            ? SizedBox.expand(
                child: Video(
                  controller: _videoController!,
                  controls: NoVideoControls,
                  fit: _fillScreen ? BoxFit.cover : BoxFit.contain,
                ),
              )
            : const SizedBox.shrink());

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: () {
        if (!_useWebHls) {
          setState(() => _showControls = !_showControls);
          if (_showControls) _scheduleHideControls();
        }
      },
      child: Container(
        color: Colors.black,
        child: Stack(
          alignment: Alignment.center,
          children: [
            videoChild,
            if ((_loading || _buffering) && _error == null)
              IgnorePointer(
                child: Container(
                  color: _loading ? Colors.black87 : Colors.black26,
                  alignment: Alignment.center,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const CircularProgressIndicator(color: Color(0xFF3B82F6)),
                      if (_loading) ...[
                        const SizedBox(height: 10),
                        Text(
                          _useWebHls
                              ? 'Starting HLS.js web player...'
                              : 'Starting MPV player...',
                          style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
                        ),
                      ],
                    ],
                  ),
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
                            if (_useWebHls) {
                              _startWebHlsEngine();
                            } else {
                              _triedSwFallback = false;
                              _startMpvEngine(useSoftwareDecode: false);
                            }
                          },
                          child: const Text('Retry'),
                        ),
                        ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF334155),
                            foregroundColor: Colors.white,
                          ),
                          onPressed: () {
                            if (_useWebHls) {
                              _startMpvEngine(useSoftwareDecode: false);
                            } else {
                              _startWebHlsEngine();
                            }
                          },
                          child: Text(_useWebHls ? 'Try MPV' : 'Try HLS.js'),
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
            if (!_loading && _error == null && _showControls)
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
                          onPressed: _togglePlayPause,
                          icon: Icon(
                            _playing ? Icons.pause : Icons.play_arrow,
                            color: Colors.white,
                          ),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          onPressed: _toggleMute,
                          icon: Icon(
                            _muted ? Icons.volume_off : Icons.volume_up,
                            color: Colors.white,
                          ),
                        ),
                        const Spacer(),
                        IconButton(
                          tooltip: _fillScreen ? 'Fit Video' : 'Fill Screen',
                          visualDensity: VisualDensity.compact,
                          onPressed: _toggleFitFill,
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
    final engineLabel = _useWebHls
        ? 'HLS.js (Web Engine)'
        : (_swDecode ? 'MPV · SW Decode' : 'MPV · Auto Decode');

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
                      '${widget.channel.group} · $engineLabel',
                      style: const TextStyle(fontSize: 11, color: Color(0xFF94A3B8)),
                    ),
                  ],
                ),
                actions: [
                  TextButton(
                    onPressed: () {
                      if (_useWebHls) {
                        _triedSwFallback = false;
                        _startMpvEngine(useSoftwareDecode: false);
                      } else {
                        _triedMpvFallback = false;
                        _startWebHlsEngine();
                      }
                    },
                    child: Text(
                      _useWebHls ? 'MPV' : 'HLS.js',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF3B82F6),
                      ),
                    ),
                  ),
                  if (!_useWebHls)
                    IconButton(
                      tooltip: _swDecode ? 'Switch to Auto Decode' : 'Force SW Decode',
                      onPressed: () {
                        _triedSwFallback = true;
                        _startMpvEngine(useSoftwareDecode: !_swDecode);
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
            ? SizedBox.expand(child: _buildVideoSurface())
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  AspectRatio(
                    aspectRatio: 16 / 9,
                    child: _buildVideoSurface(),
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
                                        '${widget.channel.group} · $engineLabel',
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
