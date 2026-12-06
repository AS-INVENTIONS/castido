import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:multicast_dns/multicast_dns.dart';
import '../models/channel_models.dart';
import 'trai_service.dart';

class AutoDetectResult {
  final String url;
  final String source;

  const AutoDetectResult({required this.url, required this.source});
}

class RemoteApiService {
  static Future<String?> discoverMdnsIp() async {
    final MDnsClient client = MDnsClient();
    try {
      await client.start();
      await for (final IPAddressResourceRecord record in client
          .lookup<IPAddressResourceRecord>(
            ResourceRecordQuery.addressIPv4('tvremote.local'),
          )
          .timeout(const Duration(milliseconds: 2200))) {
        return 'http://${record.address.address}:5000';
      }
    } catch (_) {
      return null;
    } finally {
      client.stop();
    }
    return null;
  }

  static Future<AutoDetectResult> autoDetectApiUrl() async {
    final mdnsUrl = await discoverMdnsIp();
    if (mdnsUrl != null) {
      return AutoDetectResult(url: mdnsUrl, source: 'mDNS (tvremote.local)');
    }

    try {
      final res = await http
          .get(
            Uri.parse('https://ntfy.sh/aman-tv-remote-99/json?poll=1'),
            headers: {'User-Agent': TraiService.userAgent},
          )
          .timeout(const Duration(seconds: 5));
      final lines = const LineSplitter()
          .convert(res.body)
          .where((l) => l.trim().isNotEmpty)
          .toList();
      if (lines.isNotEmpty) {
        final obj = jsonDecode(lines.last) as Map<String, dynamic>;
        final rawMsg = (obj['message'] ?? '').toString().trim();
        if (rawMsg.isNotEmpty) {
          final cleanHost = rawMsg
              .replaceFirst(RegExp(r'^https?://', caseSensitive: false), '')
              .replaceFirst(RegExp(r'/.*$'), '');
          final url = cleanHost.contains(':')
              ? 'http://$cleanHost'
              : 'http://$cleanHost:5000';
          return AutoDetectResult(url: url, source: 'ntfy.sh');
        }
      }
    } catch (_) {}

    return const AutoDetectResult(
      url: 'http://tvremote.local:5000',
      source: 'Fallback',
    );
  }

  static Future<RemoteStatus> fetchStatus(String baseUrl) async {
    final clean = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final res = await http
        .get(
          Uri.parse('$clean/status'),
          headers: {'User-Agent': TraiService.userAgent},
        )
        .timeout(const Duration(milliseconds: 2500));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw Exception('HTTP ${res.statusCode}');
    }
    return RemoteStatus.fromJson(jsonDecode(res.body) as Map<String, dynamic>);
  }

  static Future<String> fetchLogs(String baseUrl) async {
    final clean = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final res = await http
        .get(
          Uri.parse('$clean/get_logs'),
          headers: {'User-Agent': TraiService.userAgent},
        )
        .timeout(const Duration(milliseconds: 2500));
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    return (data['logs'] ?? '').toString();
  }

  static Future<void> castUrl(String baseUrl, String streamUrl, {int start = 0}) async {
    final clean = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final res = await http
        .post(
          Uri.parse('$clean/play'),
          headers: {
            'Content-Type': 'application/json',
            'User-Agent': TraiService.userAgent,
          },
          body: jsonEncode({'url': streamUrl, 'start': start}),
        )
        .timeout(const Duration(seconds: 6));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw Exception('HTTP ${res.statusCode}');
    }
  }

  static Future<String> callAction(String baseUrl, String path) async {
    final clean = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final res = await http
        .post(
          Uri.parse('$clean$path'),
          headers: {'Content-Type': 'application/json'},
          body: '{}',
        )
        .timeout(const Duration(seconds: 6));
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    return (data['message'] ?? 'Success').toString();
  }
}
