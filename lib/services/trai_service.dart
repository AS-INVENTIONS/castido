import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:xml/xml.dart';

class TraiSyncResult {
  final Set<String> norms;
  final String message;
  final bool ok;

  const TraiSyncResult({
    required this.norms,
    required this.message,
    required this.ok,
  });
}

class TraiService {
  static const String userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36';
  static const String tariffUrl =
      'https://www.trai.gov.in/consumer-info/broadcasting/tariff-related-info';
  static const String searchUrl =
      'https://www.trai.gov.in/search?search_api_fulltext=List+of+FTA+Channels+permitted+by+MIB';

  static String normalizeChannelName(String name) {
    var s = name.toLowerCase();
    s = s.replaceAll(RegExp(r'\([^)]*\)'), ' ');
    s = s.replaceAll(RegExp(r'\[[^\]]*\]'), ' ');
    s = s.replaceAll(
      RegExp(r'\b(hd|sd|uhd|4k|fhd|tv|channel|india|live|official)\b'),
      ' ',
    );
    s = s.replaceAll(RegExp(r'[^a-z0-9]'), '');
    return s;
  }

  static List<Map<String, String>> parseTraiXlsxBytes(Uint8List bytes) {
    final archive = ZipDecoder().decodeBytes(bytes);
    final sharedStrings = <String>[];

    final ssFile = archive.findFile('xl/sharedStrings.xml');
    if (ssFile != null) {
      final ssDoc = XmlDocument.parse(utf8.decode(ssFile.content as List<int>));
      for (final si in ssDoc.findAllElements('si')) {
        final buf = StringBuffer();
        for (final t in si.findAllElements('t')) {
          buf.write(t.innerText);
        }
        sharedStrings.add(buf.toString());
      }
    }

    ArchiveFile? sheetFile;
    final sheetFiles = archive.files
        .where((f) =>
            f.name.startsWith('xl/worksheets/sheet') && f.name.endsWith('.xml'))
        .toList()
      ..sort((a, b) => a.name.compareTo(b.name));
    if (sheetFiles.isEmpty) return [];
    sheetFile = sheetFiles.first;

    final sDoc = XmlDocument.parse(utf8.decode(sheetFile.content as List<int>));
    final rows = <Map<String, String>>[];

    for (final rowEl in sDoc.findAllElements('row')) {
      final rowDict = <String, String>{};
      for (final cEl in rowEl.findElements('c')) {
        final ref = cEl.getAttribute('r') ?? '';
        final colMatch = RegExp(r'^([A-Z]+)').firstMatch(ref);
        final colKey = colMatch != null ? colMatch.group(1)! : '${rowDict.length}';
        final ctype = cEl.getAttribute('t') ?? '';
        var val = '';

        if (ctype == 's') {
          final vEl = cEl.getElement('v');
          final idx = int.tryParse(vEl?.innerText ?? '');
          if (idx != null && idx >= 0 && idx < sharedStrings.length) {
            val = sharedStrings[idx];
          }
        } else if (ctype == 'inlineStr') {
          val = cEl.findAllElements('t').map((t) => t.innerText).join();
        } else {
          val = cEl.getElement('v')?.innerText ?? '';
        }
        rowDict[colKey] = val.trim();
      }
      if (rowDict.isNotEmpty) {
        rows.add(rowDict);
      }
    }

    String? channelCol;
    var headerIdx = -1;
    for (var i = 0; i < rows.length && i < 15; i++) {
      for (final entry in rows[i].entries) {
        final low = entry.value.toLowerCase();
        if (low.contains('channel') &&
            (low.contains('name') || !low.contains('permitted'))) {
          channelCol = entry.key;
          headerIdx = i;
          break;
        }
      }
      if (channelCol != null) break;
    }

    channelCol ??= 'C';
    if (headerIdx == -1) headerIdx = 2;

    final channels = <Map<String, String>>[];
    final seenNorm = <String>{};

    for (var i = headerIdx + 1; i < rows.length; i++) {
      final rawName = (rows[i][channelCol] ?? '').trim();
      final low = rawName.toLowerCase();
      if (rawName.isEmpty ||
          low.startsWith('s.no') ||
          low.startsWith('total') ||
          low.startsWith('list of fta')) {
        continue;
      }

      final variants = <String>[
        rawName.replaceAll(RegExp(r'\([^)]*\)'), '').trim(),
      ];
      for (final m in RegExp(r'\(([^)]+)\)').allMatches(rawName)) {
        final cleaned = m.group(1)!.replaceAll(
              RegExp(r'earlier|formerly', caseSensitive: false),
              '',
            );
        for (final part in cleaned.split(',')) {
          if (part.trim().isNotEmpty) variants.add(part.trim());
        }
      }

      for (final v in variants) {
        final norm = normalizeChannelName(v);
        if (norm.length >= 2 && !seenNorm.contains(norm)) {
          seenNorm.add(norm);
          channels.add({'raw': rawName, 'name': v, 'norm': norm});
        }
      }
    }

    return channels;
  }

  static Future<Directory> _traiCacheDir() async {
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/trai_cache');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  static Future<String?> _findLatestTraiXlsxUrl() async {
    final pages = [tariffUrl, searchUrl];
    final subpages = <String>[];

    for (final pageUrl in pages) {
      try {
        final res = await http
            .get(Uri.parse(pageUrl), headers: {'User-Agent': userAgent})
            .timeout(const Duration(seconds: 15));
        final html = res.body;

        for (final m
            in RegExp(r'''href=["']([^"']*\.xlsx[^"']*)["']''', caseSensitive: false)
                .allMatches(html)) {
          final href = m.group(1)!;
          if (href.toLowerCase().contains('fta')) {
            return Uri.parse('https://www.trai.gov.in').resolve(href).toString();
          }
        }

        for (final m in RegExp(
          r'''<a[^>]+href=["']([^"']+)["'][^>]*>(.*?)</a>''',
          caseSensitive: false,
          dotAll: true,
        ).allMatches(html)) {
          final href = m.group(1)!;
          final txt = m.group(2)!.replaceAll(RegExp(r'<[^>]+>'), ' ').toLowerCase();
          if ((txt.contains('fta') || href.toLowerCase().contains('fta')) &&
              !txt.contains('pay')) {
            final full = Uri.parse('https://www.trai.gov.in').resolve(href).toString();
            if (!subpages.contains(full)) subpages.add(full);
          }
        }
      } catch (_) {}
    }

    for (final sub in subpages.take(5)) {
      try {
        final res = await http
            .get(Uri.parse(sub), headers: {'User-Agent': userAgent})
            .timeout(const Duration(seconds: 15));
        final m = RegExp(r'''href=["']([^"']*\.xlsx[^"']*)["']''', caseSensitive: false)
            .firstMatch(res.body);
        if (m != null) {
          return Uri.parse('https://www.trai.gov.in').resolve(m.group(1)!).toString();
        }
      } catch (_) {}
    }

    return null;
  }

  static Future<Set<String>> loadCachedTraiNorms() async {
    try {
      final dir = await _traiCacheDir();
      final jsonFile = File('${dir.path}/trai_fta_channels.json');
      if (!await jsonFile.exists()) return {};
      final list = jsonDecode(await jsonFile.readAsString()) as List<dynamic>;
      return list
          .map((e) => (e as Map<String, dynamic>)['norm']?.toString() ?? '')
          .where((n) => n.isNotEmpty)
          .toSet();
    } catch (_) {
      return {};
    }
  }

  static Future<TraiSyncResult> syncTraiFtaList() async {
    final dir = await _traiCacheDir();
    final jsonFile = File('${dir.path}/trai_fta_channels.json');
    final metaFile = File('${dir.path}/trai_meta.json');
    final xlsxFile = File('${dir.path}/trai_fta_latest.xlsx');

    Map<String, dynamic> localMeta = {};
    if (await metaFile.exists()) {
      try {
        localMeta = jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
      } catch (_) {}
    }

    Future<Set<String>> readCachedNorms() async {
      if (!await jsonFile.exists()) return {};
      try {
        final list = jsonDecode(await jsonFile.readAsString()) as List<dynamic>;
        return list
            .map((e) => (e as Map<String, dynamic>)['norm']?.toString() ?? '')
            .where((n) => n.isNotEmpty)
            .toSet();
      } catch (_) {
        return {};
      }
    }

    final onlineUrl = await _findLatestTraiXlsxUrl();
    if (onlineUrl == null) {
      final cached = await readCachedNorms();
      if (cached.isNotEmpty) {
        return TraiSyncResult(
          norms: cached,
          message: 'TRAI Cached (${cached.length} FTA channels)',
          ok: true,
        );
      }
      return const TraiSyncResult(
        norms: {},
        message: 'TRAI site slow/unreachable — tap Sync or Import .xlsx',
        ok: false,
      );
    }

    var etag = '';
    var lastMod = '';
    var clen = '';
    try {
      final hRes = await http
          .head(Uri.parse(onlineUrl), headers: {'User-Agent': userAgent})
          .timeout(const Duration(seconds: 8));
      etag = hRes.headers['etag'] ?? '';
      lastMod = hRes.headers['last-modified'] ?? '';
      clen = hRes.headers['content-length'] ?? '';
    } catch (_) {}

    final unchanged = await jsonFile.exists() &&
        localMeta['url'] == onlineUrl &&
        ((etag.isNotEmpty && localMeta['etag'] == etag) ||
            (lastMod.isNotEmpty && localMeta['last_modified'] == lastMod) ||
            (clen.isNotEmpty && localMeta['content_length'] == clen));

    if (unchanged) {
      final cached = await readCachedNorms();
      return TraiSyncResult(
        norms: cached,
        message: 'TRAI Up-to-date (${cached.length} FTA channels)',
        ok: true,
      );
    }

    final res = await http
        .get(Uri.parse(onlineUrl), headers: {'User-Agent': userAgent})
        .timeout(const Duration(seconds: 15));
    final parsed = parseTraiXlsxBytes(res.bodyBytes);
    if (parsed.isEmpty) {
      throw Exception('Downloaded TRAI .xlsx contained 0 channel rows.');
    }

    await xlsxFile.writeAsBytes(res.bodyBytes);
    await jsonFile.writeAsString(jsonEncode(parsed));
    await metaFile.writeAsString(jsonEncode({
      'url': onlineUrl,
      'etag': res.headers['etag'] ?? etag,
      'last_modified': res.headers['last-modified'] ?? lastMod,
      'content_length': res.headers['content-length'] ?? '${res.bodyBytes.length}',
      'count': parsed.length,
    }));

    final norms = parsed.map((e) => e['norm'] ?? '').where((e) => e.isNotEmpty).toSet();
    return TraiSyncResult(
      norms: norms,
      message: 'TRAI Updated (${norms.length} official FTA channels)',
      ok: true,
    );
  }

  static Future<TraiSyncResult> importManualXlsx(Uint8List bytes) async {
    final parsed = parseTraiXlsxBytes(bytes);
    if (parsed.isEmpty) {
      throw Exception('Could not find channel names in this .xlsx file.');
    }
    final dir = await _traiCacheDir();
    await File('${dir.path}/trai_fta_latest.xlsx').writeAsBytes(bytes);
    await File('${dir.path}/trai_fta_channels.json').writeAsString(jsonEncode(parsed));
    final norms = parsed.map((e) => e['norm'] ?? '').where((e) => e.isNotEmpty).toSet();
    return TraiSyncResult(
      norms: norms,
      message: 'Imported ${norms.length} official TRAI FTA channels!',
      ok: true,
    );
  }
}
