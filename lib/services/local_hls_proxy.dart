import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart' show rootBundle;
import 'trai_service.dart';

class LocalHlsProxy {
  LocalHlsProxy._();
  static final LocalHlsProxy instance = LocalHlsProxy._();

  HttpServer? _server;
  HttpClient? _client;
  String? _hlsJs;
  int _port = 0;

  int get port => _port;

  Future<int> ensureStarted() async {
    if (_server != null && _port > 0) return _port;

    _hlsJs ??= await rootBundle.loadString('assets/hls.min.js');
    _client ??= HttpClient()
      ..connectionTimeout = const Duration(seconds: 12)
      ..idleTimeout = const Duration(seconds: 30)
      ..maxConnectionsPerHost = 6
      ..badCertificateCallback = (cert, host, port) => true;

    final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = srv;
    _port = srv.port;

    srv.listen(_handleRequest);
    return _port;
  }

  String buildPlayerUrl(String streamUrl, {String userAgent = ''}) {
    final q = Uri(
      queryParameters: {
        'url': streamUrl,
        'ua': userAgent,
      },
    ).query;
    return 'http://127.0.0.1:$_port/player.html?$q';
  }

  Future<void> _handleRequest(HttpRequest req) async {
    final res = req.response;
    res.headers.set('Access-Control-Allow-Origin', '*');
    res.headers.set('Cache-Control', 'no-store');

    try {
      final path = req.uri.path;
      if (path == '/hls.min.js') {
        res.headers.contentType = ContentType('application', 'javascript', charset: 'utf-8');
        res.write(_hlsJs ?? '');
        await res.close();
        return;
      }

      if (path == '/player.html') {
        final targetUrl = req.uri.queryParameters['url'] ?? '';
        final ua = req.uri.queryParameters['ua'] ?? '';
        res.headers.contentType = ContentType.html;
        res.write(_buildPlayerHtml(targetUrl, ua));
        await res.close();
        return;
      }

      if (path == '/proxy') {
        await _handleProxy(req);
        return;
      }

      res.statusCode = HttpStatus.notFound;
      await res.close();
    } catch (_) {
      try {
        await res.close();
      } catch (_) {}
    }
  }

  Future<void> _handleProxy(HttpRequest req) async {
    final res = req.response;
    final targetUrl = req.uri.queryParameters['url'] ?? '';
    final ua = req.uri.queryParameters['ua'] ?? '';

    final uri = Uri.tryParse(targetUrl);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      res.statusCode = HttpStatus.badRequest;
      res.write('Invalid stream URL');
      await res.close();
      return;
    }

    final client = _client!;
    final upstreamReq = await client.getUrl(uri);
    upstreamReq.followRedirects = true;
    upstreamReq.maxRedirects = 6;
    upstreamReq.headers.set(
      HttpHeaders.userAgentHeader,
      ua.isNotEmpty ? ua : TraiService.userAgent,
    );

    final upstream = await upstreamReq.close().timeout(const Duration(seconds: 15));
    if (upstream.statusCode < 200 || upstream.statusCode >= 400) {
      res.statusCode = upstream.statusCode;
      res.write('Upstream HTTP ${upstream.statusCode}');
      await res.close();
      return;
    }

    final ctype = (upstream.headers.contentType?.mimeType ?? '').toLowerCase();
    final finalUri = upstream.redirects.isNotEmpty
        ? upstream.redirects.last.location
        : uri;
    final finalStr = finalUri.toString();

    final isPlaylist = finalStr.toLowerCase().contains('.m3u8') ||
        ctype.contains('mpegurl') ||
        ctype.contains('x-mpegurl');

    if (isPlaylist) {
      final rawBytes = await upstream.fold<List<int>>(
        <int>[],
        (acc, chunk) => acc..addAll(chunk),
      );
      final text = utf8.decode(rawBytes, allowMalformed: true);
      final rewritten = const LineSplitter().convert(text).map((line) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) return line;
        if (trimmed.startsWith('#')) {
          return trimmed.replaceAllMapped(
            RegExp(r'URI="([^"]+)"'),
            (m) {
              try {
                final abs = finalUri.resolve(m.group(1)!).toString();
                final q = Uri(queryParameters: {'url': abs, 'ua': ua}).query;
                return 'URI="/proxy?$q"';
              } catch (_) {
                return m.group(0)!;
              }
            },
          );
        }
        try {
          final abs = finalUri.resolve(trimmed).toString();
          final q = Uri(queryParameters: {'url': abs, 'ua': ua}).query;
          return '/proxy?$q';
        } catch (_) {
          return line;
        }
      }).join('\n');

      res.headers.set('Content-Type', 'application/vnd.apple.mpegurl; charset=utf-8');
      res.write(rewritten);
      await res.close();
      return;
    }

    if (upstream.headers.contentType != null) {
      res.headers.contentType = upstream.headers.contentType;
    } else {
      res.headers.set('Content-Type', 'video/mp2t');
    }

    try {
      await upstream.pipe(res);
    } catch (_) {
      try {
        await res.close();
      } catch (_) {}
    }
  }

  String _buildPlayerHtml(String streamUrl, String ua) {
    final proxyQ = Uri(queryParameters: {'url': streamUrl, 'ua': ua}).query;
    final proxyPath = jsonEncode('/proxy?$proxyQ');

    return '''<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
<style>
  html, body {
    margin: 0;
    padding: 0;
    width: 100%;
    height: 100%;
    background: #000;
    overflow: hidden;
  }
  video {
    width: 100%;
    height: 100%;
    object-fit: contain;
    background: #000;
  }
</style>
<script src="/hls.min.js"></script>
</head>
<body>
<video id="v" playsinline autoplay></video>
<script>
  const video = document.getElementById('v');
  const src = $proxyPath;
  let hls = null;
  let mediaRecoverCount = 0;

  function notify(msg) {
    try {
      if (window.CastidoPlayer) window.CastidoPlayer.postMessage(msg);
    } catch (_) {}
  }

  document.body.addEventListener('click', function () {
    notify('tap');
  });

  let sentPlaying = false;
  video.addEventListener('playing', function () { sentPlaying = true; notify('playing'); });
  video.addEventListener('timeupdate', function () {
    if (!video.paused && !sentPlaying) {
      sentPlaying = true;
      notify('playing');
    }
  });
  video.addEventListener('waiting', function () { sentPlaying = false; notify('buffering'); });
  video.addEventListener('stalled', function () { sentPlaying = false; notify('buffering'); });
  video.addEventListener('pause', function () { sentPlaying = false; notify('paused'); });

  window.__castidoPlayToggle = function () {
    if (video.paused) {
      video.play().catch(function () {});
    } else {
      video.pause();
    }
  };
  window.__castidoSetMuted = function (m) {
    video.muted = !!m;
  };
  window.__castidoSetFit = function (fill) {
    video.style.objectFit = fill ? 'cover' : 'contain';
  };

  if (window.Hls && Hls.isSupported()) {
    hls = new Hls({
      enableWorker: true,
      lowLatencyMode: false,
      liveSyncDurationCount: 3,
      liveMaxLatencyDurationCount: 8,
      maxBufferLength: 20,
      maxMaxBufferLength: 40,
      fragLoadingTimeOut: 20000,
      fragLoadingMaxRetry: 6,
      fragLoadingRetryDelay: 700,
      manifestLoadingTimeOut: 15000,
      manifestLoadingMaxRetry: 4,
      levelLoadingTimeOut: 15000,
      levelLoadingMaxRetry: 4
    });
    hls.loadSource(src);
    hls.attachMedia(video);
    hls.on(Hls.Events.MANIFEST_PARSED, function () {
      video.play().catch(function () {
        video.muted = true;
        notify('muted');
        video.play().catch(function () {});
      });
    });
    hls.on(Hls.Events.ERROR, function (_e, data) {
      if (data && data.fatal) {
        if (data.type === Hls.ErrorTypes.NETWORK_ERROR) {
          hls.startLoad();
        } else if (data.type === Hls.ErrorTypes.MEDIA_ERROR && mediaRecoverCount < 2) {
          mediaRecoverCount++;
          hls.recoverMediaError();
        } else {
          notify('fatal:' + (data.details || 'hls_error'));
          hls.destroy();
        }
      }
    });
  } else {
    video.src = src;
    video.play().catch(function () {
      video.muted = true;
      notify('muted');
      video.play().catch(function () {});
    });
    video.addEventListener('error', function () {
      notify('fatal:native_video_error');
    });
  }
</script>
</body>
</html>''';
  }
}
