import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'models/channel_models.dart';
import 'services/iptv_service.dart';
import 'services/remote_api_service.dart';
import 'services/trai_service.dart';
import 'widgets/preview_player_sheet.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SmartTvCastProApp());
}

class SmartTvCastProApp extends StatelessWidget {
  const SmartTvCastProApp({super.key});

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

  RemoteStatus _status = const RemoteStatus();
  String _bannerText =
      'Search Free-To-Air channels or preview streams directly on your phone.';
  Color _bannerColor = const Color(0xFF3B82F6);
  Color _bannerTextColor = Colors.white;

  List<ChannelItem> _homeChannels = [];
  List<ChannelItem> _iptvDb = [];
  List<ChannelItem> _searchResults = [];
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
      if (!silent) {
        _showToast('Found ${res.url} via ${res.source}');
      }
      _pollOnce();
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
          _bannerColor = const Color(0xFF10B981);
          _bannerTextColor = Colors.white;
        } else if (st.mode == 'buffering') {
          _bannerText =
              'Buffering File 0${st.currentTvIdx}... (${st.mbWritten} / 25 MB)';
          _bannerColor = const Color(0xFFF59E0B);
          _bannerTextColor = Colors.black;
        } else if (st.mode == 'logo') {
          _bannerText =
              'Logo Active on File 0${st.currentTvIdx} (${st.mbWritten} MB). Ready to Cast!';
          _bannerColor = const Color(0xFF3B82F6);
          _bannerTextColor = Colors.white;
        } else if (st.mode == 'error') {
          _bannerText = 'Stream Failed! Switched to Logo Fallback.';
          _bannerColor = const Color(0xFFEF4444);
          _bannerTextColor = Colors.white;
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
      setState(() => _searchResults = []);
      return;
    }
    final q = _searchCtrl.text.trim().toLowerCase();
    final matches = <ChannelItem>[];
    for (final ch in _iptvDb) {
      if (q.isNotEmpty &&
          !ch.name.toLowerCase().contains(q) &&
          !ch.group.toLowerCase().contains(q)) {
        continue;
      }
      if (IptvService.isChannelAllowedFta(
        ch,
        _selectedSource.trustedFta,
        _traiNorms,
      )) {
        matches.add(ch);
      }
    }
    setState(() {
      _searchResults = matches.take(100).toList();
      _iptvStatusMsg = matches.isEmpty
          ? 'No legal FTA channels matched "$q".'
          : 'Found ${matches.length} FTA channels${matches.length > 100 ? " (showing 100)" : ""}.';
    });
  }

  Future<void> _castChannel(ChannelItem ch) async {
    setState(() {
      _bannerText = 'Sending "${ch.name}" to TV...';
      _bannerColor = const Color(0xFFF59E0B);
      _bannerTextColor = Colors.black;
    });
    try {
      await RemoteApiService.castUrl(_apiCtrl.text, ch.url);
      _showToast('Casting "${ch.name}" to TV');
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _bannerText = 'Cast Failed: $e';
        _bannerColor = const Color(0xFFEF4444);
        _bannerTextColor = Colors.white;
      });
    }
  }

  void _openPreview(ChannelItem ch) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => PreviewPlayerSheet(
        channel: ch,
        onCastToTv: () => _castChannel(ch),
      ),
    );
  }

  Future<void> _verifyAndSaveToHome(ChannelItem ch) async {
    if (_homeChannels.any((e) => e.url == ch.url)) {
      _showToast('"${ch.name}" is already saved to Home.');
      return;
    }
    setState(() => _verifyingUrl = ch.url);
    final res = await IptvService.verifyStreamRealData(
      ch.url,
      userAgent: ch.userAgent,
    );
    if (!mounted) return;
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
      if (proceed != true) return;
    }

    setState(() => _homeChannels.add(ch));
    await _saveHomeChannels();
    _showToast(
      res.ok
          ? '"${ch.name}" ${res.info} & saved!'
          : '"${ch.name}" saved to Home.',
    );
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
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) => Padding(
          padding: EdgeInsets.only(
            left: 16,
            right: 16,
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
                decoration: const InputDecoration(
                  labelText: 'Stream URL (.m3u8 / IPTV)',
                  filled: true,
                  fillColor: Color(0xFF0B1220),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: nameCtrl,
                decoration: const InputDecoration(
                  labelText: 'Channel Name (Optional)',
                  filled: true,
                  fillColor: Color(0xFF0B1220),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: logoCtrl,
                decoration: const InputDecoration(
                  labelText: 'Logo URL (Optional)',
                  filled: true,
                  fillColor: Color(0xFF0B1220),
                ),
              ),
              const SizedBox(height: 14),
              SizedBox(
                height: 48,
                child: ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF10B981),
                    foregroundColor: Colors.white,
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
                          await _verifyAndSaveToHome(item);
                          if (ctx.mounted) Navigator.pop(ctx);
                        },
                  child: Text(submitting ? 'Verifying...' : 'Verify & Add'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _callApiAction(String path, String label, {bool confirm = false}) async {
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
              style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFEF4444)),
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
    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF1E293B),
        elevation: 0,
        title: const Text(
          'Castido',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        actions: [
          Center(
            child: Padding(
              padding: const EdgeInsets.only(right: 12),
              child: Text(
                _status.online
                    ? 'ONLINE (${_status.ip})'
                    : 'OFFLINE · Preview Ready',
                style: TextStyle(
                  fontSize: 12,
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
          Container(
            width: double.infinity,
            color: _bannerColor,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Text(
              _bannerText,
              style: TextStyle(
                color: _bannerTextColor,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          Container(
            color: const Color(0xFF1E293B),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _apiCtrl,
                    style: const TextStyle(fontSize: 13),
                    decoration: const InputDecoration(
                      isDense: true,
                      contentPadding:
                          EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                      filled: true,
                      fillColor: Color(0xFF0B1220),
                      border: OutlineInputBorder(borderSide: BorderSide.none),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                SizedBox(
                  height: 40,
                  child: ElevatedButton(
                    onPressed: _connecting ? null : _onConnectPressed,
                    child: Text(_connecting ? '...' : 'Connect'),
                  ),
                ),
                const SizedBox(width: 6),
                SizedBox(
                  height: 40,
                  child: OutlinedButton(
                    onPressed: _detectingIp ? null : () => _autoDetectIp(),
                    child: Text(_detectingIp ? '...' : 'Auto IP'),
                  ),
                ),
              ],
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                Text(
                  'USB: ${_status.usbConnected ? "Connected" : "Off"} · File 0${_status.currentTvIdx} · ${_status.mbWritten} MB',
                  style: const TextStyle(
                    fontSize: 12,
                    color: Color(0xFF94A3B8),
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(width: 12),
                _quickBtn('Connect USB', () => _callApiAction('/connect', 'Connect USB')),
                _quickBtn('Disconnect', () => _callApiAction('/disconnect', 'Disconnect USB')),
                _quickBtn('Stop', () => _callApiAction('/stop', 'Stop (Logo)')),
                _quickBtn('Restart API', () => _callApiAction('/restart', 'Restart API')),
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
      floatingActionButton: _tabIndex == 0
          ? FloatingActionButton.extended(
              backgroundColor: const Color(0xFF10B981),
              foregroundColor: Colors.white,
              onPressed: _openAddStreamSheet,
              icon: const Icon(Icons.add),
              label: const Text('Add Stream'),
            )
          : null,
      bottomNavigationBar: NavigationBar(
        backgroundColor: const Color(0xFF1E293B),
        selectedIndex: _tabIndex,
        onDestinationSelected: (i) => setState(() => _tabIndex = i),
        destinations: const [
          NavigationDestination(icon: Icon(Icons.home_outlined), label: 'Home'),
          NavigationDestination(icon: Icon(Icons.live_tv_outlined), label: 'FTA Search'),
          NavigationDestination(icon: Icon(Icons.terminal_outlined), label: 'Logs & Power'),
        ],
      ),
    );
  }

  Widget _quickBtn(String text, VoidCallback onTap) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: OutlinedButton(
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(44, 36),
          padding: const EdgeInsets.symmetric(horizontal: 10),
        ),
        onPressed: onTap,
        child: Text(text, style: const TextStyle(fontSize: 12)),
      ),
    );
  }

  Widget _buildHomeTab() {
    if (_homeChannels.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'No saved channels yet.\nGo to FTA Search to preview and save Free-to-Air channels!',
            textAlign: TextAlign.center,
            style: TextStyle(color: Color(0xFF94A3B8)),
          ),
        ),
      );
    }

    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 88),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        mainAxisSpacing: 10,
        crossAxisSpacing: 10,
        childAspectRatio: 0.78,
      ),
      itemCount: _homeChannels.length,
      itemBuilder: (_, idx) {
        final ch = _homeChannels[idx];
        return Container(
          decoration: BoxDecoration(
            color: const Color(0xFF1E293B),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: const Color(0xFF334155)),
          ),
          padding: const EdgeInsets.all(10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: Container(
                  decoration: BoxDecoration(
                    color: const Color(0xFF0B1220),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: ch.logo.isNotEmpty
                      ? Image.network(
                          ch.logo,
                          fit: BoxFit.contain,
                          errorBuilder: (_, __, ___) =>
                              const Icon(Icons.tv, size: 34, color: Color(0xFF94A3B8)),
                        )
                      : const Icon(Icons.tv, size: 34, color: Color(0xFF94A3B8)),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                ch.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
              ),
              Text(
                ch.group,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11, color: Color(0xFF94A3B8)),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: SizedBox(
                      height: 40,
                      child: OutlinedButton(
                        style: OutlinedButton.styleFrom(padding: EdgeInsets.zero),
                        onPressed: () => _openPreview(ch),
                        child: const Icon(Icons.visibility_outlined, size: 18),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    flex: 2,
                    child: SizedBox(
                      height: 40,
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF3B82F6),
                          foregroundColor: Colors.white,
                          padding: EdgeInsets.zero,
                        ),
                        onPressed: () => _castChannel(ch),
                        child: const Text('Cast', style: TextStyle(fontSize: 12)),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    onPressed: () async {
                      setState(() => _homeChannels.removeAt(idx));
                      await _saveHomeChannels();
                    },
                    icon: const Icon(Icons.delete_outline,
                        color: Color(0xFFEF4444), size: 20),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildIptvTab() {
    return Column(
      children: [
        Container(
          color: const Color(0xFF0B1220),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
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
              TextButton(onPressed: _importTraiXlsx, child: const Text('Import .xlsx')),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            children: [
              Row(
                children: [
                  Expanded(
                    child: DropdownButtonFormField<IptvSourceConfig>(
                      value: _selectedSource,
                      isExpanded: true,
                      decoration: const InputDecoration(
                        isDense: true,
                        filled: true,
                        fillColor: Color(0xFF1E293B),
                        border: OutlineInputBorder(borderSide: BorderSide.none),
                      ),
                      items: kIptvSources
                          .map((s) => DropdownMenuItem(
                                value: s,
                                child: Text(s.label, overflow: TextOverflow.ellipsis),
                              ))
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
                      onSubmitted: (_) => _applySearch(),
                      decoration: const InputDecoration(
                        hintText: 'Search FTA channels...',
                        isDense: true,
                        filled: true,
                        fillColor: Color(0xFF1E293B),
                        border: OutlineInputBorder(borderSide: BorderSide.none),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    height: 44,
                    child: ElevatedButton(
                      onPressed: _applySearch,
                      child: const Text('Search'),
                    ),
                  ),
                ],
              ),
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
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
                  itemCount: _searchResults.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 8),
                  itemBuilder: (_, idx) {
                    final ch = _searchResults[idx];
                    final isVerifying = _verifyingUrl == ch.url;
                    return Container(
                      decoration: BoxDecoration(
                        color: const Color(0xFF1E293B),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: const Color(0xFF334155)),
                      ),
                      padding: const EdgeInsets.all(10),
                      child: Row(
                        children: [
                          Container(
                            width: 52,
                            height: 40,
                            decoration: BoxDecoration(
                              color: const Color(0xFF0B1220),
                              borderRadius: BorderRadius.circular(8),
                            ),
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
                                      fontWeight: FontWeight.bold, fontSize: 13),
                                ),
                                Text(
                                  '${ch.group} · ${_selectedSource.trustedFta ? "Free-TV FTA" : "TRAI Official FTA"}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      fontSize: 11, color: Color(0xFF94A3B8)),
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
                            icon: const Icon(Icons.cast, color: Color(0xFF3B82F6)),
                          ),
                          IconButton(
                            tooltip: 'Save to Home',
                            onPressed:
                                isVerifying ? null : () => _verifyAndSaveToHome(ch),
                            icon: isVerifying
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  )
                                : const Icon(Icons.bookmark_add_outlined,
                                    color: Color(0xFF10B981)),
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
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 44,
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFFF59E0B),
                      foregroundColor: Colors.black,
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
            margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.black,
              borderRadius: BorderRadius.circular(12),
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
          padding: EdgeInsets.only(bottom: 12),
          child: Text(
            'Castido · AS-INVENTIONS · Hafiz Amanudeen Pallimukku',
            style: TextStyle(fontSize: 11, color: Color(0xFF94A3B8)),
          ),
        ),
      ],
    );
  }
}
