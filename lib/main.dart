import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show FontFeature;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'models/channel_models.dart';
import 'services/iptv_service.dart';
import 'services/remote_api_service.dart';
import 'services/trai_service.dart';
import 'widgets/preview_player_sheet.dart';

class CastidoHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return super.createHttpClient(context)
      ..badCertificateCallback = (cert, host, port) => true;
  }
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  HttpOverrides.global = CastidoHttpOverrides();
  runApp(const CastidoApp());
}

class CastidoApp extends StatelessWidget {
  const CastidoApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Castido',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF0F172A),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF3B82F6),
          secondary: Color(0xFF10B981),
          surface: Color(0xFF1E293B),
          error: Color(0xFFEF4444),
        ),
        cardColor: const Color(0xFF1E293B),
      ),
      home: const RemoteHomeScreen(),
    );
  }
}

class RemoteHomeScreen extends StatefulWidget {
  const RemoteHomeScreen({super.key});

  @override
  State<RemoteHomeScreen> createState() => _RemoteHomeScreenState();
}

class _RemoteHomeScreenState extends State<RemoteHomeScreen> {
  int _tabIndex = 0;
  final TextEditingController _apiCtrl =
      TextEditingController(text: 'http://tvremote.local:5000');
  final TextEditingController _searchCtrl = TextEditingController();
  final TextEditingController _homeFilterCtrl = TextEditingController();

  RemoteStatus _status = const RemoteStatus();
  bool _remoteDockOpen = false;
  String _bannerText =
      'Preview FTA streams directly here, or connect to your TV remote over local Wi-Fi.';
  Color _bannerTone = const Color(0xFF3B82F6);

  List<ChannelItem> _homeChannels = [];
  List<ChannelItem> _iptvDb = [];
  List<ChannelItem> _searchResults = [];
  List<String> _availableGroups = ['All'];
  String _selectedGroup = 'All';
  IptvSourceConfig _selectedSource = kIptvSources.first;
  Set<String> _traiNorms = {};
  String _traiMessage = 'Checking Official TRAI FTA List online...';
  bool _traiOk = false;
  String _iptvStatusMsg = 'Instant Search! Stream verified on Save.';
  bool _loadingPlaylist = false;
  bool _detectingIp = false;
  bool _connecting = false;
  String _verifyingUrl = '';
  String _logsText = '';
  Timer? _pollTimer;

  @override
  void initState() {
    super.initState();
    _bootstrap();
  }

  Future<void> _bootstrap() async {
    await _loadHomeChannels();
    await _loadSavedApiUrl();
    final cachedNorms = await TraiService.loadCachedTraiNorms();
    if (cachedNorms.isNotEmpty && mounted) {
      setState(() {
        _traiNorms = cachedNorms;
        _traiMessage = 'TRAI Cached (${cachedNorms.length} FTA channels)';
        _traiOk = true;
      });
    }
    _syncTrai();
    _loadPlaylist(forceRefresh: false);
    _pollOnce();
    _pollTimer = Timer.periodic(
      const Duration(milliseconds: 1500),
      (_) => _pollOnce(),
    );
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _apiCtrl.dispose();
    _searchCtrl.dispose();
    _homeFilterCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadSavedApiUrl() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString('api_url') ?? '';
    if (saved.isNotEmpty) {
      _apiCtrl.text = saved;
    } else {
      await _autoDetectIp(silent: true);
    }
  }

  Future<void> _saveApiUrl(String url) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('api_url', url.trim());
  }

  Future<void> _autoDetectIp({bool silent = false}) async {
    if (mounted) setState(() => _detectingIp = true);
    try {
      final res = await RemoteApiService.autoDetectApiUrl();
      if (!mounted) return;
      _apiCtrl.text = res.url;
      await _saveApiUrl(res.url);
      final ok = await _pollOnce();
      if (!silent) {
        _showToast(
          ok
              ? 'Connected to ${res.url} via ${res.source}'
              : 'Found ${res.url} via ${res.source}',
        );
      }
    } finally {
      if (mounted) setState(() => _detectingIp = false);
    }
  }

  Future<File> _channelsFile() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/channels.json');
  }

  Future<void> _loadHomeChannels() async {
    try {
      final f = await _channelsFile();
      if (await f.exists()) {
        final raw = jsonDecode(await f.readAsString()) as List<dynamic>;
        final items = raw
            .map((e) => ChannelItem.fromJson(e as Map<String, dynamic>))
            .where((c) => !IptvService.isYoutubeUrl(c.url))
            .toList();
        if (mounted) setState(() => _homeChannels = items);
      }
    } catch (_) {}
  }

  Future<void> _saveHomeChannels() async {
    final f = await _channelsFile();
    await f.writeAsString(
      jsonEncode(_homeChannels.map((c) => c.toJson()).toList()),
    );
  }

  Future<bool> _pollOnce() async {
    final base = _apiCtrl.text.trim();
    if (base.isEmpty) return false;

    try {
      final st = await RemoteApiService.fetchStatus(base);
      var logs = _logsText;
      if (_tabIndex == 2) {
        try {
          logs = await RemoteApiService.fetchLogs(base);
        } catch (_) {}
      }
      if (!mounted) return true;
      setState(() {
        _status = st;
        _logsText = logs;
        if (st.bufferReady) {
          _bannerText =
              '25MB BUFFER READY on File 0${st.currentTvIdx}! Press NEXT on TV Remote!';
          _bannerTone = const Color(0xFF10B981);
        } else if (st.mode == 'buffering') {
          _bannerText =
              'Buffering File 0${st.currentTvIdx}... (${st.mbWritten} / 25 MB)';
          _bannerTone = const Color(0xFFF59E0B);
        } else if (st.mode == 'logo') {
          _bannerText =
              'Logo Active on File 0${st.currentTvIdx} (${st.mbWritten} MB). Ready to Cast!';
          _bannerTone = const Color(0xFF3B82F6);
        } else if (st.mode == 'error') {
          _bannerText = 'Stream Failed! Switched to Logo Fallback.';
          _bannerTone = const Color(0xFFEF4444);
        }
      });
      return true;
    } catch (_) {
      if (!mounted) return false;
      if (_status.online) {
        setState(() => _status = const RemoteStatus(online: false));
      }
      return false;
    }
  }

  Future<void> _onConnectPressed() async {
    final url = _apiCtrl.text.trim();
    if (url.isEmpty) {
      _showToast('Enter a valid device URL', isError: true);
      return;
    }
    setState(() => _connecting = true);
    await _saveApiUrl(url);
    final ok = await _pollOnce();
    if (!mounted) return;
    setState(() => _connecting = false);
    if (ok) {
      _showToast('Connected to $url');
    } else {
      setState(() {
        _bannerText = 'Connection failed for $url. Check Wi-Fi or hotspot.';
        _bannerTone = const Color(0xFFEF4444);
      });
      _showToast('Connection failed: $url unreachable', isError: true);
    }
  }

  Future<void> _syncTrai() async {
    setState(() {
      _traiMessage = 'Checking Official TRAI FTA List online...';
      _traiOk = false;
    });
    try {
      final res = await TraiService.syncTraiFtaList();
      if (!mounted) return;
      setState(() {
        if (res.norms.isNotEmpty) _traiNorms = res.norms;
        _traiMessage = res.message;
        _traiOk = res.ok;
      });
      _applySearch();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _traiMessage = 'TRAI Sync error: $e';
        _traiOk = false;
      });
    }
  }

  Future<void> _importTraiXlsx() async {
    final picked = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['xlsx'],
      withData: true,
    );
    if (picked == null || picked.files.single.bytes == null) return;
    try {
      final res = await TraiService.importManualXlsx(picked.files.single.bytes!);
      if (!mounted) return;
      setState(() {
        _traiNorms = res.norms;
        _traiMessage = res.message;
        _traiOk = true;
      });
      _applySearch();
    } catch (e) {
      _showToast('Import failed: $e', isError: true);
    }
  }

  Future<void> _loadPlaylist({bool forceRefresh = false}) async {
    setState(() {
      _loadingPlaylist = true;
      _selectedGroup = 'All';
      _iptvStatusMsg = 'Loading ${_selectedSource.label}...';
    });
    try {
      final list = await IptvService.loadPlaylist(
        _selectedSource,
        forceRefresh: forceRefresh,
      );
      if (!mounted) return;
      setState(() {
        _iptvDb = list;
        _loadingPlaylist = false;
        _iptvStatusMsg = 'Loaded ${list.length} channels. Ready!';
      });
      _applySearch();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingPlaylist = false;
        _iptvStatusMsg = 'Load failed: $e';
      });
    }
  }

  void _applySearch() {
    if (!_selectedSource.trustedFta && _traiNorms.isEmpty) {
      setState(() {
        _searchResults = [];
        _availableGroups = ['All'];
        _iptvStatusMsg =
            'TRAI Official FTA list required for this source — tap Sync or Import .xlsx.';
      });
      return;
    }

    final allowed = <ChannelItem>[];
    final groupCounts = <String, int>{};
    for (final ch in _iptvDb) {
      if (IptvService.isChannelAllowedFta(
        ch,
        _selectedSource.trustedFta,
        _traiNorms,
      )) {
        allowed.add(ch);
        final g = ch.group.trim().isEmpty ? 'FTA' : ch.group.trim();
        groupCounts[g] = (groupCounts[g] ?? 0) + 1;
      }
    }

    final topGroups = groupCounts.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final groups = ['All', ...topGroups.take(6).map((e) => e.key)];

    final q = _searchCtrl.text.trim().toLowerCase();
    final matches = allowed.where((ch) {
      final g = ch.group.trim().isEmpty ? 'FTA' : ch.group.trim();
      if (_selectedGroup != 'All' && g != _selectedGroup) return false;
      if (q.isEmpty) return true;
      return ch.name.toLowerCase().contains(q) || g.toLowerCase().contains(q);
    }).toList();

    setState(() {
      _availableGroups = groups;
      _searchResults = matches.take(100).toList();
      _iptvStatusMsg = matches.isEmpty
          ? 'No legal FTA channels matched.'
          : 'Found ${matches.length} FTA channels${matches.length > 100 ? " (showing 100)" : ""}.';
    });
  }

  Future<void> _castChannel(ChannelItem ch) async {
    setState(() {
      _bannerText = 'Sending "${ch.name}" to TV...';
      _bannerTone = const Color(0xFFF59E0B);
    });
    try {
      await RemoteApiService.castUrl(_apiCtrl.text, ch.url);
      _showToast('Casting "${ch.name}" to TV');
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _bannerText = 'Cast Failed: $e';
        _bannerTone = const Color(0xFFEF4444);
      });
      _showToast('Device offline — tap Preview to watch on phone.', isError: true);
    }
  }

  void _openPreview(ChannelItem ch) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PreviewPlayerPage(
          channel: ch,
          onCastToTv: () => _castChannel(ch),
        ),
      ),
    );
  }

  Future<bool> _verifyAndSaveToHome(ChannelItem ch) async {
    if (_homeChannels.any((e) => e.url == ch.url)) {
      _showToast('"${ch.name}" is already saved to Home.');
      return true;
    }
    setState(() => _verifyingUrl = ch.url);
    final res = await IptvService.verifyStreamRealData(
      ch.url,
      userAgent: ch.userAgent,
    );
    if (!mounted) return false;
    setState(() => _verifyingUrl = '');

    if (!res.ok) {
      final proceed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: const Color(0xFF1E293B),
          title: const Text('Stream Verification Failed'),
          content: Text(
            'Could not pull live video data from "${ch.name}":\n${res.info}\n\nSave to Home anyway?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Save Anyway'),
            ),
          ],
        ),
      );
      if (proceed != true) return false;
    }

    setState(() => _homeChannels.add(ch));
    await _saveHomeChannels();
    _showToast(
      res.ok
          ? '"${ch.name}" ${res.info} & saved!'
          : '"${ch.name}" saved to Home.',
    );
    return true;
  }

  void _openAddStreamSheet() {
    final urlCtrl = TextEditingController();
    final nameCtrl = TextEditingController();
    final logoCtrl = TextEditingController();
    var submitting = false;

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1E293B),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) => Padding(
          padding: EdgeInsets.only(
            left: 18,
            right: 18,
            top: 16,
            bottom: MediaQuery.of(ctx).viewInsets.bottom + 20,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'Add Direct Stream Link',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: urlCtrl,
                decoration: InputDecoration(
                  labelText: 'Stream URL (.m3u8 / IPTV)',
                  filled: true,
                  fillColor: const Color(0xFF0B1220),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: nameCtrl,
                decoration: InputDecoration(
                  labelText: 'Channel Name (Optional)',
                  filled: true,
                  fillColor: const Color(0xFF0B1220),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: logoCtrl,
                decoration: InputDecoration(
                  labelText: 'Logo URL (Optional)',
                  filled: true,
                  fillColor: const Color(0xFF0B1220),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
              const SizedBox(height: 14),
              SizedBox(
                height: 48,
                child: ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF10B981),
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  onPressed: submitting
                      ? null
                      : () async {
                          final url = urlCtrl.text.trim();
                          if (url.isEmpty) return;
                          if (IptvService.isYoutubeUrl(url)) {
                            _showToast(
                              'YouTube links are disabled for ToS compliance.',
                              isError: true,
                            );
                            return;
                          }
                          setSheetState(() => submitting = true);
                          final uri = Uri.tryParse(url);
                          final host = uri?.host ?? '';
                          final name = nameCtrl.text.trim().isNotEmpty
                              ? nameCtrl.text.trim()
                              : (host.isNotEmpty ? host : 'Live FTA Stream');
                          final logo = logoCtrl.text.trim().isNotEmpty
                              ? logoCtrl.text.trim()
                              : (host.isNotEmpty
                                  ? 'https://www.google.com/s2/favicons?domain=$host&sz=128'
                                  : '');
                          final item = ChannelItem(
                            name: name,
                            url: url,
                            logo: logo,
                            group: 'FTA Stream',
                          );
                          final saved = await _verifyAndSaveToHome(item);
                          if (saved && ctx.mounted) {
                            Navigator.pop(ctx);
                          } else if (ctx.mounted) {
                            setSheetState(() => submitting = false);
                          }
                        },
                  child: Text(submitting ? 'Verifying...' : 'Verify & Add'),
                ),
              ),
            ],
          ),
        ),
      ),
    ).whenComplete(() {
      urlCtrl.dispose();
      nameCtrl.dispose();
      logoCtrl.dispose();
    });
  }

  Future<void> _callApiAction(
    String path,
    String label, {
    bool confirm = false,
  }) async {
    if (confirm) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: const Color(0xFF1E293B),
          title: const Text('Confirm Action'),
          content: Text('Are you sure you want to $label?'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFEF4444),
              ),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Confirm'),
            ),
          ],
        ),
      );
      if (ok != true) return;
    }

    try {
      final msg = await RemoteApiService.callAction(_apiCtrl.text, path);
      _showToast(msg);
    } catch (e) {
      _showToast('API Error: $e', isError: true);
    }
  }

  void _showToast(String msg, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        backgroundColor:
            isError ? const Color(0xFFEF4444) : const Color(0xFF1E293B),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bufferProgress = (_status.mbWritten / 25).clamp(0.0, 1.0).toDouble();

    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF020617),
        elevation: 0,
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(7),
              child: Image.asset(
                'assets/castido_logo.png',
                width: 28,
                height: 28,
                fit: BoxFit.cover,
              ),
            ),
            const SizedBox(width: 10),
            const Text(
              'Castido',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
          ],
        ),
        actions: [
          Center(
            child: Padding(
              padding: const EdgeInsets.only(right: 14),
              child: Text(
                _status.online
                    ? 'ONLINE · ${_status.ip}'
                    : 'OFFLINE · Preview Ready',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: _status.online
                      ? const Color(0xFF10B981)
                      : const Color(0xFFF59E0B),
                ),
              ),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          // Compact Collapsible TV Remote Dock (keeps channels above the fold!)
          Container(
            margin: const EdgeInsets.fromLTRB(12, 8, 12, 6),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: const Color(0xFF1E293B),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: const Color(0xFF334155)),
            ),
            child: Column(
              children: [
                Row(
                  children: [
                    Icon(
                      _status.online ? Icons.wifi : Icons.wifi_off,
                      size: 16,
                      color: _status.online
                          ? const Color(0xFF10B981)
                          : const Color(0xFFF59E0B),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'USB: ${_status.usbConnected ? "On" : "Off"} · File 0${_status.currentTvIdx} · ${_status.mbWritten} / 25 MB',
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFFCBD5E1),
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                    OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 34),
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        side: const BorderSide(color: Color(0xFF334155)),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      onPressed: () =>
                          setState(() => _remoteDockOpen = !_remoteDockOpen),
                      child: Text(
                        _remoteDockOpen ? 'Hide Remote' : 'TV Remote',
                        style: const TextStyle(fontSize: 11),
                      ),
                    ),
                  ],
                ),
                if (_remoteDockOpen) ...[
                  const SizedBox(height: 10),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: bufferProgress,
                      minHeight: 5,
                      backgroundColor: const Color(0xFF0B1220),
                      color: _status.bufferReady
                          ? const Color(0xFF10B981)
                          : const Color(0xFF3B82F6),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: _bannerTone.withOpacity(0.14),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: _bannerTone.withOpacity(0.35)),
                    ),
                    child: Text(
                      _bannerText,
                      style: const TextStyle(
                        fontSize: 12,
                        color: Color(0xFFF8FAFC),
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _apiCtrl,
                    style: const TextStyle(fontSize: 12),
                    decoration: InputDecoration(
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 11,
                      ),
                      filled: true,
                      fillColor: const Color(0xFF0B1220),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: SizedBox(
                          height: 42,
                          child: ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF3B82F6),
                              foregroundColor: Colors.white,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                            onPressed: _connecting ? null : _onConnectPressed,
                            child: Text(_connecting ? 'Connecting...' : 'Connect'),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: SizedBox(
                          height: 42,
                          child: OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              side: const BorderSide(color: Color(0xFF334155)),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                            onPressed:
                                _detectingIp ? null : () => _autoDetectIp(),
                            icon: const Icon(Icons.refresh, size: 15),
                            label: Text(_detectingIp ? 'Detecting...' : 'Auto IP'),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: _usbBtn(
                          'Connect USB',
                          Icons.usb,
                          const Color(0xFF3B82F6),
                          () => _callApiAction('/connect', 'Connect USB'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _usbBtn(
                          'Disconnect',
                          Icons.usb_off,
                          const Color(0xFFEF4444),
                          () => _callApiAction('/disconnect', 'Disconnect USB'),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: _usbBtn(
                          'Stop (Logo)',
                          Icons.stop_circle_outlined,
                          const Color(0xFFF59E0B),
                          () => _callApiAction('/stop', 'Stop (Logo)'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: _usbBtn(
                          'Restart API',
                          Icons.restart_alt,
                          const Color(0xFF94A3B8),
                          () => _callApiAction('/restart', 'Restart API'),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
          Expanded(
            child: IndexedStack(
              index: _tabIndex,
              children: [
                _buildHomeTab(),
                _buildIptvTab(),
                _buildLogsTab(),
              ],
            ),
          ),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        backgroundColor: const Color(0xFF020617),
        selectedIndex: _tabIndex,
        onDestinationSelected: (i) => setState(() => _tabIndex = i),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.home_outlined), label: 'Home'),
          NavigationDestination(
            icon: Icon(Icons.live_tv_outlined),
            label: 'FTA Search',
          ),
          NavigationDestination(
            icon: Icon(Icons.terminal_outlined),
            label: 'Logs & Power',
          ),
        ],
      ),
    );
  }

  Widget _usbBtn(String text, IconData icon, Color iconColor, VoidCallback onTap) {
    return SizedBox(
      height: 40,
      child: OutlinedButton.icon(
        style: OutlinedButton.styleFrom(
          backgroundColor: const Color(0xFF0F172A),
          side: const BorderSide(color: Color(0xFF334155)),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        ),
        onPressed: onTap,
        icon: Icon(icon, size: 15, color: iconColor),
        label: Text(
          text,
          style: const TextStyle(fontSize: 12, color: Color(0xFFE2E8F0)),
        ),
      ),
    );
  }

  Widget _buildHomeTab() {
    final q = _homeFilterCtrl.text.trim().toLowerCase();
    final filtered = q.isEmpty
        ? _homeChannels
        : _homeChannels
            .where(
              (c) =>
                  c.name.toLowerCase().contains(q) ||
                  c.group.toLowerCase().contains(q),
            )
            .toList();

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Home Channels',
                      style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
                    ),
                    Text(
                      '${_homeChannels.length} saved · Watch or cast to TV',
                      style: const TextStyle(
                        fontSize: 11,
                        color: Color(0xFF94A3B8),
                      ),
                    ),
                  ],
                ),
              ),
              SizedBox(
                height: 40,
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF10B981),
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  onPressed: _openAddStreamSheet,
                  icon: const Icon(Icons.add, size: 16),
                  label: const Text('Add Stream', style: TextStyle(fontSize: 12)),
                ),
              ),
            ],
          ),
        ),
        if (_homeChannels.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: TextField(
              controller: _homeFilterCtrl,
              onChanged: (_) => setState(() {}),
              style: const TextStyle(fontSize: 13),
              decoration: InputDecoration(
                hintText: 'Filter saved channels...',
                prefixIcon: const Icon(Icons.search, size: 18),
                isDense: true,
                filled: true,
                fillColor: const Color(0xFF1E293B),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
        Expanded(
          child: _homeChannels.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Container(
                      padding: const EdgeInsets.all(20),
                      decoration: BoxDecoration(
                        color: const Color(0xFF1E293B).withOpacity(0.55),
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(color: const Color(0xFF334155)),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.tv,
                            size: 36,
                            color: Color(0xFF3B82F6),
                          ),
                          const SizedBox(height: 10),
                          const Text(
                            'No channels saved to Home yet',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 15,
                            ),
                          ),
                          const SizedBox(height: 6),
                          const Text(
                            'Browse Free-To-Air channels in FTA Search, preview live streams, and save your favorites here.',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 12,
                              color: Color(0xFF94A3B8),
                            ),
                          ),
                          const SizedBox(height: 14),
                          ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF3B82F6),
                              foregroundColor: Colors.white,
                            ),
                            onPressed: () => setState(() => _tabIndex = 1),
                            icon: const Icon(Icons.live_tv, size: 16),
                            label: const Text('Browse Legal FTA Channels'),
                          ),
                        ],
                      ),
                    ),
                  ),
                )
              : GridView.builder(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 2,
                    mainAxisSpacing: 10,
                    crossAxisSpacing: 10,
                    childAspectRatio: 0.74,
                  ),
                  itemCount: filtered.length,
                  itemBuilder: (_, idx) {
                    final ch = filtered[idx];
                    final realIdx = _homeChannels.indexOf(ch);
                    return Container(
                      clipBehavior: Clip.antiAlias,
                      decoration: BoxDecoration(
                        color: const Color(0xFF1E293B),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: const Color(0xFF334155)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(
                            child: InkWell(
                              onTap: () => _openPreview(ch),
                              child: Stack(
                                fit: StackFit.expand,
                                children: [
                                  Container(
                                    decoration: const BoxDecoration(
                                      color: Color(0xFF0B1220),
                                      gradient: RadialGradient(
                                        colors: [
                                          Color(0x1F3B82F6),
                                          Color(0xFF0B1220),
                                        ],
                                        radius: 0.85,
                                      ),
                                    ),
                                    padding: const EdgeInsets.all(10),
                                    child: ch.logo.isNotEmpty
                                        ? Image.network(
                                            ch.logo,
                                            fit: BoxFit.contain,
                                            errorBuilder: (_, __, ___) =>
                                                const Icon(
                                              Icons.tv,
                                              size: 32,
                                              color: Color(0xFF94A3B8),
                                            ),
                                          )
                                        : const Icon(
                                            Icons.tv,
                                            size: 32,
                                            color: Color(0xFF94A3B8),
                                          ),
                                  ),
                                  Positioned(
                                    right: 6,
                                    bottom: 6,
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 7,
                                        vertical: 3,
                                      ),
                                      decoration: BoxDecoration(
                                        color: Colors.black87,
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: const Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            Icons.play_arrow,
                                            size: 12,
                                            color: Colors.white,
                                          ),
                                          SizedBox(width: 2),
                                          Text(
                                            'Preview',
                                            style: TextStyle(
                                              fontSize: 10,
                                              color: Colors.white,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.all(10),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  ch.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 13,
                                  ),
                                ),
                                Text(
                                  '${ch.group} · Saved',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 11,
                                    color: Color(0xFF94A3B8),
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Row(
                                  children: [
                                    SizedBox(
                                      height: 38,
                                      width: 38,
                                      child: OutlinedButton(
                                        style: OutlinedButton.styleFrom(
                                          padding: EdgeInsets.zero,
                                          side: const BorderSide(
                                            color: Color(0xFF334155),
                                          ),
                                          shape: RoundedRectangleBorder(
                                            borderRadius:
                                                BorderRadius.circular(10),
                                          ),
                                        ),
                                        onPressed: () => _openPreview(ch),
                                        child: const Icon(
                                          Icons.visibility_outlined,
                                          size: 17,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Expanded(
                                      child: SizedBox(
                                        height: 38,
                                        child: ElevatedButton(
                                          style: ElevatedButton.styleFrom(
                                            backgroundColor:
                                                const Color(0xFF3B82F6),
                                            foregroundColor: Colors.white,
                                            padding: EdgeInsets.zero,
                                            shape: RoundedRectangleBorder(
                                              borderRadius:
                                                  BorderRadius.circular(10),
                                            ),
                                          ),
                                          onPressed: () => _castChannel(ch),
                                          child: const Text(
                                            'Cast',
                                            style: TextStyle(fontSize: 12),
                                          ),
                                        ),
                                      ),
                                    ),
                                    IconButton(
                                      visualDensity: VisualDensity.compact,
                                      onPressed: () async {
                                        if (realIdx < 0) return;
                                        final confirm = await showDialog<bool>(
                                          context: context,
                                          builder: (ctx) => AlertDialog(
                                            backgroundColor: const Color(0xFF1E293B),
                                            title: const Text('Remove Channel'),
                                            content: Text('Remove "${ch.name}" from Home?'),
                                            actions: [
                                              TextButton(
                                                onPressed: () => Navigator.pop(ctx, false),
                                                child: const Text('Cancel'),
                                              ),
                                              ElevatedButton(
                                                style: ElevatedButton.styleFrom(
                                                  backgroundColor: const Color(0xFFEF4444),
                                                ),
                                                onPressed: () => Navigator.pop(ctx, true),
                                                child: const Text('Remove'),
                                              ),
                                            ],
                                          ),
                                        );
                                        if (confirm == true && mounted) {
                                          setState(() => _homeChannels.removeWhere((e) => e.url == ch.url));
                                          await _saveHomeChannels();
                                        }
                                      },
                                      icon: const Icon(
                                        Icons.delete_outline,
                                        color: Color(0xFFEF4444),
                                        size: 19,
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildIptvTab() {
    return Column(
      children: [
        Container(
          margin: const EdgeInsets.symmetric(horizontal: 12),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: const Color(0xFF0B1220),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: const Color(0xFF1E293B)),
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  _traiMessage,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: _traiOk
                        ? const Color(0xFF10B981)
                        : const Color(0xFFF59E0B),
                  ),
                ),
              ),
              TextButton(onPressed: _syncTrai, child: const Text('Sync')),
              TextButton(
                onPressed: _importTraiXlsx,
                child: const Text('Import .xlsx'),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
          child: Column(
            children: [
              Row(
                children: [
                  Expanded(
                    child: DropdownButtonFormField<IptvSourceConfig>(
                      value: _selectedSource,
                      isExpanded: true,
                      decoration: InputDecoration(
                        isDense: true,
                        filled: true,
                        fillColor: const Color(0xFF1E293B),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide.none,
                        ),
                      ),
                      items: kIptvSources
                          .map(
                            (s) => DropdownMenuItem(
                              value: s,
                              child: Text(
                                s.label,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 13),
                              ),
                            ),
                          )
                          .toList(),
                      onChanged: (val) {
                        if (val != null) {
                          setState(() => _selectedSource = val);
                          _loadPlaylist(forceRefresh: false);
                        }
                      },
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    height: 44,
                    child: OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        side: const BorderSide(color: Color(0xFF334155)),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      onPressed: () => _loadPlaylist(forceRefresh: true),
                      child: const Icon(Icons.refresh),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _searchCtrl,
                      onChanged: (_) => _applySearch(),
                      onSubmitted: (_) => _applySearch(),
                      decoration: InputDecoration(
                        hintText: 'Search FTA channels...',
                        isDense: true,
                        filled: true,
                        fillColor: const Color(0xFF1E293B),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide.none,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    height: 44,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF3B82F6),
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      onPressed: _applySearch,
                      child: const Text('Search'),
                    ),
                  ),
                ],
              ),
              if (_availableGroups.length > 1) ...[
                const SizedBox(height: 8),
                SizedBox(
                  height: 34,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    itemCount: _availableGroups.length,
                    separatorBuilder: (_, __) => const SizedBox(width: 6),
                    itemBuilder: (_, idx) {
                      final grp = _availableGroups[idx];
                      final active = grp == _selectedGroup;
                      return ChoiceChip(
                        label: Text(grp, style: const TextStyle(fontSize: 11)),
                        selected: active,
                        selectedColor: const Color(0xFF3B82F6),
                        backgroundColor: const Color(0xFF1E293B),
                        onSelected: (_) {
                          setState(() => _selectedGroup = grp);
                          _applySearch();
                        },
                      );
                    },
                  ),
                ),
              ],
              const SizedBox(height: 6),
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  _iptvStatusMsg,
                  style: const TextStyle(fontSize: 11, color: Color(0xFF94A3B8)),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: _loadingPlaylist
              ? const Center(child: CircularProgressIndicator())
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
                  itemCount: _searchResults.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 8),
                  itemBuilder: (_, idx) {
                    final ch = _searchResults[idx];
                    final isVerifying = _verifyingUrl == ch.url;
                    return Container(
                      decoration: BoxDecoration(
                        color: const Color(0xFF1E293B),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: const Color(0xFF334155)),
                      ),
                      padding: const EdgeInsets.all(10),
                      child: Row(
                        children: [
                          Container(
                            width: 56,
                            height: 42,
                            decoration: BoxDecoration(
                              color: const Color(0xFF0B1220),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            padding: const EdgeInsets.all(4),
                            child: ch.logo.isNotEmpty
                                ? Image.network(
                                    ch.logo,
                                    fit: BoxFit.contain,
                                    errorBuilder: (_, __, ___) =>
                                        const Icon(Icons.tv, size: 20),
                                  )
                                : const Icon(Icons.tv, size: 20),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  ch.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 13,
                                  ),
                                ),
                                Text(
                                  '${ch.group} · ${_selectedSource.trustedFta ? "Free-TV FTA" : "TRAI Official FTA"}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 11,
                                    color: Color(0xFF94A3B8),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            tooltip: 'Preview',
                            onPressed: () => _openPreview(ch),
                            icon: const Icon(Icons.visibility_outlined),
                          ),
                          IconButton(
                            tooltip: 'Cast Now',
                            onPressed: () => _castChannel(ch),
                            icon: const Icon(
                              Icons.cast,
                              color: Color(0xFF3B82F6),
                            ),
                          ),
                          IconButton(
                            tooltip: 'Save to Home',
                            onPressed: isVerifying
                                ? null
                                : () => _verifyAndSaveToHome(ch),
                            icon: isVerifying
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(
                                    Icons.bookmark_add_outlined,
                                    color: Color(0xFF10B981),
                                  ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildLogsTab() {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
          child: Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 44,
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFFF59E0B),
                      foregroundColor: Colors.black,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    onPressed: () => _callApiAction(
                      '/reboot_device',
                      'REBOOT the rooted phone',
                      confirm: true,
                    ),
                    child: const Text('Reboot Phone'),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: SizedBox(
                  height: 44,
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFFEF4444),
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    onPressed: () => _callApiAction(
                      '/poweroff_device',
                      'POWER OFF the rooted phone',
                      confirm: true,
                    ),
                    child: const Text('Power Off Phone'),
                  ),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: Container(
            width: double.infinity,
            margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.black,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0xFF334155)),
            ),
            child: SingleChildScrollView(
              reverse: true,
              child: Text(
                _logsText.isEmpty ? 'Waiting for device logs...' : _logsText,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12,
                  color: Color(0xFF4ADE80),
                ),
              ),
            ),
          ),
        ),
        const Padding(
          padding: EdgeInsets.only(bottom: 10),
          child: Text(
            'Castido · AS-INVENTIONS · Hafiz Amanudeen Pallimukku',
            style: TextStyle(fontSize: 11, color: Color(0xFF94A3B8)),
          ),
        ),
      ],
    );
  }
}
