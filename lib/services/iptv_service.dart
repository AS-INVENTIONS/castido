import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import '../models/channel_models.dart';
import 'trai_service.dart';

class StreamVerifyResult {
  final bool ok;
  final String info;

  const StreamVerifyResult({required this.ok, required this.info});
}

class IptvService {
  static bool isYoutubeUrl(String url) {
    final low = url.toLowerCase();
    return low.contains('youtube.com') || low.contains('youtu.be');
  }

  static List<ChannelItem> parseM3uContent(String text) {
    final channels = <ChannelItem>[];
    String? name;
    String logo = '';
    String group = 'IPTV';
    String userAgent = '';

    for (final rawLine in const LineSplitter().convert(text)) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;

      if (line.startsWith('#EXTINF:')) {
        final idx = line.indexOf(',');
        name = idx >= 0 ? line.substring(idx + 1).trim() : 'Unknown Channel';
        logo = RegExp(r'tvg-logo="([^"]*)"').firstMatch(line)?.group(1)?.trim() ?? '';
        group = RegExp(r'group-title="([^"]*)"').firstMatch(line)?.group(1)?.trim() ?? 'IPTV';
        userAgent = '';
      } else if (line.startsWith('#EXTVLCOPT:http-user-agent=')) {
        if (name != null) {
          userAgent = line.split('=').skip(1).join('=').trim();
        }
      } else if (!line.startsWith('#')) {
        if (name != null) {
          channels.add(ChannelItem(
            name: name.isEmpty ? 'Unknown Channel' : name,
            url: line,
            logo: logo,
            group: group.isEmpty ? 'IPTV' : group,
            userAgent: userAgent,
          ));
          name = null;
        }
      }
    }
    return channels;
  }

  static bool isChannelAllowedFta(
    ChannelItem ch,
    bool isTrustedSource,
    Set<String> traiNorms,
  ) {
    if (isYoutubeUrl(ch.url)) return false;
    if (isTrustedSource) return true;
    if (traiNorms.isEmpty) return false;

    final norm = TraiService.normalizeChannelName(ch.name);
    if (norm.isEmpty) return false;
    if (traiNorms.contains(norm)) return true;

    if (norm.length >= 5) {
      for (final t in traiNorms) {
        if (t == norm || (t.length >= 5 && (t.contains(norm) || norm.contains(t)))) {
          return true;
        }
      }
    }
    return false;
  }

  static Future<List<ChannelItem>> loadPlaylist(
    IptvSourceConfig source, {
    bool forceRefresh = false,
  }) async {
    final base = await getApplicationDocumentsDirectory();
    final cacheDir = Directory('${base.path}/iptv_cache');
    if (!await cacheDir.exists()) await cacheDir.create(recursive: true);

    final hash = md5.convert(utf8.encode(source.url)).toString();
    final cacheFile = File('${cacheDir.path}/$hash.m3u');

    String raw = '';
    if (!forceRefresh && await cacheFile.exists()) {
      raw = await cacheFile.readAsString();
    }
    if (raw.trim().isEmpty) {
      final res = await http
          .get(Uri.parse(source.url), headers: {'User-Agent': TraiService.userAgent})
          .timeout(const Duration(seconds: 15));
      if (res.statusCode < 200 || res.statusCode >= 300) {
        throw Exception('HTTP ${res.statusCode}');
      }
      raw = res.body;
      if (raw.trim().isNotEmpty) {
        await cacheFile.writeAsString(raw);
      }
    }

    return parseM3uContent(raw);
  }

  static Future<List<int>> _readBytesSample(
    String url,
    Map<String, String> headers,
    int maxBytes,
  ) async {
    final client = HttpClient()
      ..badCertificateCallback = (cert, host, port) => true;
    try {
      final req = await client.getUrl(Uri.parse(url)).timeout(const Duration(seconds: 8));
      headers.forEach((k, v) => req.headers.set(k, v));
      final resp = await req.close().timeout(const Duration(seconds: 8));
      if (resp.statusCode < 200 || resp.statusCode >= 400) {
        throw Exception('HTTP ${resp.statusCode}');
      }
      final bytes = <int>[];
      await for (final chunk in resp) {
        bytes.addAll(chunk);
        if (bytes.length >= maxBytes) break;
      }
      return bytes;
    } finally {
      client.close(force: true);
    }
  }

  static Future<StreamVerifyResult> verifyStreamRealData(
    String url, {
    String userAgent = '',
  }) async {
    final hdrs = {
      'User-Agent': userAgent.isNotEmpty ? userAgent : TraiService.userAgent,
    };

    try {
      final head = await _readBytesSample(url, hdrs, 65536);
      if (head.isEmpty) {
        return const StreamVerifyResult(ok: false, info: 'Empty response');
      }
      final headText = utf8.decode(head, allowMalformed: true);
      final headLow = headText.substring(0, headText.length > 300 ? 300 : headText.length).toLowerCase();
      if (headLow.contains('<html') || headLow.contains('<!doctype')) {
        return const StreamVerifyResult(ok: false, info: 'Returned HTML error page');
      }

      final isM3u8 =
          url.toLowerCase().contains('.m3u8') || headText.trimLeft().startsWith('#EXTM3U');

      if (isM3u8) {
        var playlistUrl = url;
        var text = headText;
        if (!text.contains('#EXTM3U')) {
          return const StreamVerifyResult(ok: false, info: 'Invalid M3U8 playlist');
        }

        for (var i = 0; i < 2; i++) {
          final lines = const LineSplitter()
              .convert(text)
              .map((l) => l.trim())
              .where((l) => l.isNotEmpty)
              .toList();
          final infIdx = lines.indexWhere((l) => l.startsWith('#EXT-X-STREAM-INF'));
          if (infIdx != -1) {
            final variantRel = lines
                .skip(infIdx + 1)
                .firstWhere((l) => !l.startsWith('#'), orElse: () => '');
            if (variantRel.isEmpty) {
              return const StreamVerifyResult(ok: false, info: 'No variant stream URL');
            }
            playlistUrl = Uri.parse(playlistUrl).resolve(variantRel).toString();
            final vBytes = await _readBytesSample(playlistUrl, hdrs, 65536);
            text = utf8.decode(vBytes, allowMalformed: true);
          } else {
            break;
          }
        }

        final segLines = const LineSplitter()
            .convert(text)
            .map((l) => l.trim())
            .where((l) => l.isNotEmpty && !l.startsWith('#'))
            .toList();
        if (segLines.isEmpty) {
          return const StreamVerifyResult(ok: false, info: 'No media segments in playlist');
        }

        final segUrl = Uri.parse(playlistUrl).resolve(segLines.first).toString();
        final segBytes = await _readBytesSample(segUrl, hdrs, 32768);
        if (segBytes.length < 512) {
          return const StreamVerifyResult(ok: false, info: 'Media segment too small');
        }
        final segHead = utf8
            .decode(segBytes.take(200).toList(), allowMalformed: true)
            .toLowerCase();
        if (segHead.contains('<html') || segHead.contains('<!doctype')) {
          return const StreamVerifyResult(ok: false, info: 'Segment returned HTML');
        }
        final kb = (segBytes.length ~/ 1024).clamp(1, 9999);
        return StreamVerifyResult(ok: true, info: 'Verified (${kb}KB pulled)');
      } else {
        if (head.length < 1024) {
          return const StreamVerifyResult(ok: false, info: 'Insufficient stream data');
        }
        final kb = (head.length ~/ 1024).clamp(1, 9999);
        return StreamVerifyResult(ok: true, info: 'Verified (${kb}KB pulled)');
      }
    } catch (e) {
      return StreamVerifyResult(ok: false, info: e.toString());
    }
  }
}
