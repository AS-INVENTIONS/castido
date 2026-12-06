class ChannelItem {
  final String name;
  final String url;
  final String logo;
  final String group;
  final String userAgent;

  const ChannelItem({
    required this.name,
    required this.url,
    required this.logo,
    required this.group,
    this.userAgent = '',
  });

  factory ChannelItem.fromJson(Map<String, dynamic> json) {
    return ChannelItem(
      name: (json['name'] ?? 'Channel').toString(),
      url: (json['url'] ?? '').toString(),
      logo: (json['logo'] ?? '').toString(),
      group: (json['group'] ?? 'FTA').toString(),
      userAgent: (json['user_agent'] ?? '').toString(),
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'url': url,
        'logo': logo,
        'group': group,
        'user_agent': userAgent,
      };
}

class RemoteStatus {
  final bool online;
  final String ip;
  final bool usbConnected;
  final int currentTvIdx;
  final num mbWritten;
  final String mode;
  final bool bufferReady;

  const RemoteStatus({
    this.online = false,
    this.ip = '',
    this.usbConnected = false,
    this.currentTvIdx = 1,
    this.mbWritten = 0,
    this.mode = 'idle',
    this.bufferReady = false,
  });

  factory RemoteStatus.fromJson(Map<String, dynamic> json) {
    return RemoteStatus(
      online: true,
      ip: (json['ip'] ?? '').toString(),
      usbConnected: json['usb_connected'] == true,
      currentTvIdx: (json['current_tv_idx'] is num)
          ? (json['current_tv_idx'] as num).toInt()
          : 1,
      mbWritten: (json['mb_written'] is num) ? json['mb_written'] as num : 0,
      mode: (json['mode'] ?? 'idle').toString(),
      bufferReady: json['buffer_ready'] == true,
    );
  }
}

class IptvSourceConfig {
  final String label;
  final String url;
  final bool trustedFta;

  const IptvSourceConfig({
    required this.label,
    required this.url,
    required this.trustedFta,
  });
}

const List<IptvSourceConfig> kIptvSources = [
  IptvSourceConfig(
    label: 'Free-TV India (Legal FTA)',
    url: 'https://raw.githubusercontent.com/Free-TV/IPTV/master/playlists/playlist_india.m3u8',
    trustedFta: true,
  ),
  IptvSourceConfig(
    label: 'Free-TV Global (Legal FTA)',
    url: 'https://raw.githubusercontent.com/Free-TV/IPTV/master/playlist.m3u8',
    trustedFta: true,
  ),
  IptvSourceConfig(
    label: 'iptv-org India (TRAI Synced)',
    url: 'https://iptv-org.github.io/iptv/countries/in.m3u',
    trustedFta: false,
  ),
  IptvSourceConfig(
    label: 'iptv-org Malayalam (TRAI Synced)',
    url: 'https://iptv-org.github.io/iptv/languages/mal.m3u',
    trustedFta: false,
  ),
];
