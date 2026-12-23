import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app/ui.dart';
import '../../core/api_client.dart';
import '../../core/device_actions.dart';

/// Home screen content: local weather + live news (AI and top stories).
/// Loads in the background; a failure just shows nothing — never an error.
class HomeFeed extends StatefulWidget {
  const HomeFeed({super.key, required this.onAsk});

  /// Ask vyuan about a headline.
  final void Function(String question) onAsk;

  @override
  State<HomeFeed> createState() => _HomeFeedState();
}

class _HomeFeedState extends State<HomeFeed> {
  // survives the widget being rebuilt (e.g. after the first chat message)
  static Map<String, dynamic>? _cache;
  static DateTime? _cacheAt;

  Map<String, dynamic>? _data = _cache;
  bool _loading = false;
  bool _askedLocation = false;

  @override
  void initState() {
    super.initState();
    final fresh = _cacheAt != null &&
        DateTime.now().difference(_cacheAt!) < const Duration(minutes: 10);
    if (!fresh) _load();
  }

  Future<({double lat, double lon})?> _where({required bool ask}) async {
    final prefs = await SharedPreferences.getInstance();
    var st = await Permission.locationWhenInUse.status;
    if (!st.isGranted && ask && !_askedLocation) {
      _askedLocation = true;
      st = await Permission.locationWhenInUse.request();
    }
    if (st.isGranted) {
      final p = await DeviceActions.lastLocation();
      if (p != null) {
        await prefs.setDouble('feed_lat', p.lat);
        await prefs.setDouble('feed_lon', p.lon);
        return p;
      }
    }
    // fall back to the last place we knew
    final lat = prefs.getDouble('feed_lat'), lon = prefs.getDouble('feed_lon');
    return (lat != null && lon != null) ? (lat: lat, lon: lon) : null;
  }

  Future<void> _load({bool ask = true}) async {
    if (_loading) return;
    setState(() => _loading = true);
    try {
      final p = await _where(ask: ask);
      final d = await ApiClient().feed(lat: p?.lat, lon: p?.lon);
      _cache = d;
      _cacheAt = DateTime.now();
      if (mounted) setState(() => _data = d);
    } catch (_) {
      // offline / backend down: keep whatever we already show
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final d = _data;
    final theme = Theme.of(context);
    final weather = d?['weather'] as Map<String, dynamic>?;
    final news = d?['news'] as Map<String, dynamic>?;
    final ai = ((news?['ai'] as List?) ?? const []).cast<Map<String, dynamic>>();
    final top = ((news?['top'] as List?) ?? const []).cast<Map<String, dynamic>>();

    if (d == null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 20),
        child: Center(
          child: _loading
              ? const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2))
              : TextButton.icon(
                  onPressed: _load,
                  icon: const Icon(Icons.refresh, size: 18),
                  label: const Text('Load weather & news'),
                ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (weather != null)
          _WeatherCard(w: weather)
        else if (d['needs_location'] == true)
          _LocationPrompt(onTap: () => _load()),
        if (ai.isNotEmpty) ...[
          _Header('AI & models', Icons.auto_awesome, _loading, () => _load(ask: false)),
          for (final n in ai.take(5)) _NewsTile(n: n, onAsk: widget.onAsk),
        ],
        if (top.isNotEmpty) ...[
          _Header('Top stories', Icons.public, false, null),
          for (final n in top.take(5)) _NewsTile(n: n, onAsk: widget.onAsk),
        ],
        if (ai.isEmpty && top.isEmpty && weather == null)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text('Nothing to show right now.',
                style: TextStyle(color: theme.colorScheme.onSurfaceVariant)),
          ),
      ],
    );
  }
}

IconData _icon(String? name, bool day) => switch (name) {
      'clear' => day ? Icons.wb_sunny : Icons.nightlight_round,
      'partly' => day ? Icons.wb_cloudy : Icons.nights_stay,
      'cloud' => Icons.cloud,
      'fog' => Icons.foggy,
      'rain' => Icons.water_drop,
      'snow' => Icons.ac_unit,
      'storm' => Icons.thunderstorm,
      _ => Icons.cloud_queue,
    };

class _WeatherCard extends StatelessWidget {
  const _WeatherCard({required this.w});
  final Map<String, dynamic> w;

  static const _days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

  @override
  Widget build(BuildContext context) {
    final cur = Map<String, dynamic>.from(w['current'] as Map);
    final daily = (w['daily'] as List).cast<Map<String, dynamic>>();
    final day = cur['is_day'] == true;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(28),
        gradient: LinearGradient(
          colors: day
              ? const [Color(0xFF3B82F6), Color(0xFF22D3EE)]
              : const [Color(0xFF312E81), Color(0xFF7C6CFF)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        boxShadow: [
          BoxShadow(
            color: (day ? const Color(0xFF3B82F6) : Palette.violet)
                .withValues(alpha: 0.35),
            blurRadius: 26,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            const Icon(Icons.place, color: Colors.white70, size: 16),
            const SizedBox(width: 4),
            Expanded(
              child: Text(w['location']?.toString() ?? '',
                  style: const TextStyle(color: Colors.white70, fontSize: 13)),
            ),
          ]),
          const SizedBox(height: 6),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Icon(_icon(cur['icon']?.toString(), day),
                  color: Colors.white, size: 44),
              const SizedBox(width: 12),
              Text('${cur['temp']}°',
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 46,
                      fontWeight: FontWeight.w300)),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(cur['text']?.toString() ?? '',
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 15,
                            fontWeight: FontWeight.w600)),
                    Text(
                        'Feels ${cur['feels']}° · ${cur['humidity']}% humidity · ${cur['wind']} km/h',
                        style: const TextStyle(
                            color: Colors.white70, fontSize: 11.5)),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              for (var i = 0; i < daily.length; i++)
                _DayChip(d: daily[i], today: i == 0),
            ],
          ),
        ],
      ),
    );
  }
}

class _DayChip extends StatelessWidget {
  const _DayChip({required this.d, required this.today});
  final Map<String, dynamic> d;
  final bool today;

  @override
  Widget build(BuildContext context) {
    final date = DateTime.tryParse(d['date']?.toString() ?? '');
    final label = today
        ? 'Today'
        : date == null
            ? ''
            : _WeatherCard._days[date.weekday - 1];
    final rain = (d['rain_chance'] as num?)?.toInt() ?? 0;
    return Column(
      children: [
        Text(label,
            style: const TextStyle(color: Colors.white70, fontSize: 11)),
        const SizedBox(height: 4),
        Icon(_icon(d['icon']?.toString(), true), color: Colors.white, size: 22),
        const SizedBox(height: 4),
        Text('${d['max']}° / ${d['min']}°',
            style: const TextStyle(color: Colors.white, fontSize: 11)),
        Text(rain > 0 ? '$rain% rain' : ' ',
            style: const TextStyle(color: Colors.white70, fontSize: 10)),
      ],
    );
  }
}

class _LocationPrompt extends StatelessWidget {
  const _LocationPrompt({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Glass(
      margin: const EdgeInsets.only(bottom: 6),
      padding: EdgeInsets.zero,
      child: ListTile(
        leading: const Icon(Icons.wb_sunny_outlined),
        title: const Text('Weather for your area'),
        subtitle: const Text('Allow location to see today\'s forecast'),
        trailing: TextButton(onPressed: onTap, child: const Text('Allow')),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header(this.title, this.icon, this.loading, this.onRefresh);
  final String title;
  final IconData icon;
  final bool loading;
  final VoidCallback? onRefresh;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 20, 0, 6),
      child: Row(
        children: [
          Container(
            width: 26,
            height: 26,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(9),
              gradient: const LinearGradient(colors: Palette.accent),
            ),
            child: Icon(icon, size: 15, color: Colors.white),
          ),
          const SizedBox(width: 10),
          Text(title,
              style: theme.textTheme.titleSmall
                  ?.copyWith(fontWeight: FontWeight.w800, fontSize: 15)),
          const Spacer(),
          if (loading)
            const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 2))
          else if (onRefresh != null)
            IconButton(
              visualDensity: VisualDensity.compact,
              iconSize: 18,
              tooltip: 'Refresh',
              onPressed: onRefresh,
              icon: const Icon(Icons.refresh),
            ),
        ],
      ),
    );
  }
}

class _NewsTile extends StatelessWidget {
  const _NewsTile({required this.n, required this.onAsk});
  final Map<String, dynamic> n;
  final void Function(String) onAsk;

  String _ago(num? ts) {
    if (ts == null || ts <= 0) return '';
    final d = DateTime.now()
        .difference(DateTime.fromMillisecondsSinceEpoch((ts * 1000).toInt()));
    if (d.inMinutes < 60) return '${d.inMinutes.clamp(1, 59)}m ago';
    if (d.inHours < 24) return '${d.inHours}h ago';
    return '${d.inDays}d ago';
  }

  @override
  Widget build(BuildContext context) {
    final title = n['title']?.toString() ?? '';
    final meta = [n['source']?.toString() ?? '', _ago(n['ts'] as num?)]
        .where((e) => e.isNotEmpty)
        .join(' · ');
    return Glass(
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: EdgeInsets.zero,
      radius: 18,
      child: InkWell(
      borderRadius: BorderRadius.circular(18),
      onTap: () {
        final url = n['url']?.toString() ?? '';
        if (url.startsWith('http')) {
          DeviceActions.perform(AgentAction(
            type: 'open_url',
            args: {'url': url},
            label: title,
            riskLevel: 0,
            requiresConfirmation: false,
          ));
        }
      },
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 4, 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 14.5, fontWeight: FontWeight.w600, height: 1.3)),
                  const SizedBox(height: 4),
                  Text(meta,
                      style: const TextStyle(
                          fontSize: 11.5, color: Palette.muted)),
                ],
              ),
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              iconSize: 18,
              tooltip: 'Ask vyuan about this',
              color: Palette.cyan,
              onPressed: () => onAsk('Tell me more about this news: $title'),
              icon: const Icon(Icons.auto_awesome),
            ),
          ],
        ),
      ),
      ),
    );
  }
}
