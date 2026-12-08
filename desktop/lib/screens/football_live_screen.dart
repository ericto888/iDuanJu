import 'package:flutter/material.dart';

import '../core/app_controller.dart';
import '../theme/idj_theme.dart';

class FootballLiveScreen extends StatefulWidget {
  final AppController ctrl;
  const FootballLiveScreen({super.key, required this.ctrl});

  @override
  State<FootballLiveScreen> createState() => _FootballLiveScreenState();
}

class _FootballLiveScreenState extends State<FootballLiveScreen> {
  static const _leagues = <(String, String)>[
    ('eng.1', '英超'),
    ('esp.1', '西甲'),
    ('ger.1', '德甲'),
    ('ita.1', '意甲'),
    ('fra.1', '法甲'),
    ('uefa.champions', '欧冠'),
    ('uefa.europa', '欧联'),
    ('fifa.world', '世界杯'),
    ('usa.1', '美职联'),
  ];

  List<(String, String)> _leagueOptions = _leagues;
  DateTime _date = DateTime.now();
  final Set<String> _selected = {'eng.1', 'esp.1', 'ger.1', 'ita.1', 'fra.1', 'uefa.champions', 'fifa.world'};
  List<Map<String, dynamic>> _matches = [];
  bool _loading = false;
  String? _error;
  bool _showLeaguePicker = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _loadLeagueCatalog();
      await _load();
    });
  }

  String get _dateKey =>
      '${_date.year.toString().padLeft(4, '0')}${_date.month.toString().padLeft(2, '0')}${_date.day.toString().padLeft(2, '0')}';

  Future<void> _loadLeagueCatalog() async {
    final core = widget.ctrl.core;
    if (core == null) return;
    try {
      final result = await core.invoke('football.league_catalog');
      if (result is Map) {
        final rows = (result['leagues'] as List? ?? const [])
            .whereType<Map>()
            .map((row) => (
                  (row['slug'] ?? '').toString(),
                  (row['name'] ?? row['slug'] ?? '').toString(),
                ))
            .where((row) => row.$1.isNotEmpty && row.$2.isNotEmpty)
            .toList();
        if (rows.isNotEmpty && mounted) {
          setState(() {
            _leagueOptions = rows;
            _selected.removeWhere((slug) => !rows.any((row) => row.$1 == slug));
            if (_selected.isEmpty) _selected.add(rows.first.$1);
          });
        }
      }
    } catch (_) {
      // The ESPN feed remains available when the optional live plugin is absent.
    }
  }

  Future<void> _load({bool force = false}) async {
    if (_selected.isEmpty || widget.ctrl.core == null) return;
    setState(() { _loading = true; _error = null; });
    try {
      final result = await widget.ctrl.core!.invoke('football.espn_scoreboards', {
        'leagueSlugs': _selected.toList(),
        'date': _dateKey,
        'force': force,
      });
      final data = result is Map ? result : const {};
      final items = (data['items'] as List? ?? const []);
      final matches = <Map<String, dynamic>>[];
      for (final item in items) {
        if (item is! Map) continue;
        final rows = item['matches'] as List? ?? const [];
        for (final row in rows) {
          if (row is Map) matches.add(Map<String, dynamic>.from(row));
        }
      }
      // Team names are localized only through the installed football plugin's
      // confirmed local map; ESPN IDs and original names remain untouched.
      try {
        final teamInputs = <Map<String, dynamic>>[];
        for (final match in matches) {
          for (final side in ['homeTeam', 'awayTeam']) {
            final team = match[side];
            if (team is Map && team['id'] != null && team['name'] != null) {
              teamInputs.add({
                'id': team['id'],
                'name': team['name'],
                'shortName': team['shortName'],
                'abbreviation': team['abbreviation'],
              });
            }
          }
        }
        final localized = await widget.ctrl.core!.invoke('football.localize_teams', {'teams': teamInputs});
        final mapped = <String, String>{};
        if (localized is Map) {
          for (final item in (localized['teams'] as List? ?? const [])) {
            if (item is Map && item['confirmed'] == true && item['id'] != null && item['chineseName'] != null) {
              mapped[item['id'].toString()] = item['chineseName'].toString();
            }
          }
        }
        for (final match in matches) {
          for (final side in ['homeTeam', 'awayTeam']) {
            final team = match[side];
            if (team is Map && mapped.containsKey(team['id']?.toString())) {
              team['chineseName'] = mapped[team['id'].toString()];
            }
          }
        }
      } catch (_) {
        // Missing/disabled plugin must not prevent ESPN scoreboard display.
      }
      matches.sort((a, b) {
        final stateRank = (String s) => const ['live', 'halftime', 'extraTime', 'penalties'].contains(s) ? 0 : (s == 'scheduled' ? 1 : 2);
        final rank = stateRank((a['state'] ?? '').toString()).compareTo(stateRank((b['state'] ?? '').toString()));
        if (rank != 0) return rank;
        return (a['kickoffAt'] ?? '').toString().compareTo((b['kickoffAt'] ?? '').toString());
      });
      if (mounted) setState(() { _matches = matches; _loading = false; });
    } catch (e) {
      if (mounted) setState(() { _error = e.toString(); _loading = false; });
    }
  }

  Future<void> _chooseDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _date,
      firstDate: DateTime(2020),
      lastDate: DateTime(2035),
    );
    if (picked == null || !mounted) return;
    setState(() { _date = DateTime(picked.year, picked.month, picked.day); });
    await _load();
  }

  String _status(Map<String, dynamic> match) {
    switch ((match['state'] ?? 'unknown').toString()) {
      case 'live': return (match['displayClock'] ?? '进行中').toString();
      case 'halftime': return '中场';
      case 'extraTime': return '加时';
      case 'penalties': return '点球大战';
      case 'finished': return '完场';
      case 'scheduled': return '未开始';
      case 'postponed': return '延期';
      case 'cancelled': return '取消';
      case 'suspended': return '中断';
      default: return '状态待更新';
    }
  }

  String _kickoff(Map<String, dynamic> match) {
    final raw = DateTime.tryParse((match['kickoffAt'] ?? '').toString());
    if (raw == null) return '';
    final local = raw.toLocal();
    return '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.idj;
    return Container(
      color: c.bg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(28, 24, 28, 16),
            child: Row(
              children: [
                Text('赛事', style: TextStyle(color: c.text, fontSize: 25, fontWeight: FontWeight.w800)),
                const Spacer(),
                OutlinedButton.icon(
                  onPressed: _chooseDate,
                  icon: const Icon(Icons.calendar_today_rounded, size: 15),
                  label: Text('${_date.year}-${_date.month.toString().padLeft(2, '0')}-${_date.day.toString().padLeft(2, '0')}'),
                ),
                const SizedBox(width: 8),
                IconButton(onPressed: _loading ? null : () => _load(force: true), icon: const Icon(Icons.refresh_rounded), tooltip: '刷新赛程和比分'),
                IconButton(
                  onPressed: () => setState(() => _showLeaguePicker = !_showLeaguePicker),
                  icon: Icon(Icons.tune_rounded, color: _showLeaguePicker ? c.accent : c.text),
                  tooltip: '选择联赛',
                ),
              ],
            ),
          ),
          if (_showLeaguePicker)
            Padding(
              padding: const EdgeInsets.fromLTRB(28, 0, 28, 14),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final league in _leagueOptions)
                    FilterChip(
                      label: Text(league.$2),
                      selected: _selected.contains(league.$1),
                      onSelected: (value) {
                        setState(() {
                          if (value) { _selected.add(league.$1); } else { _selected.remove(league.$1); }
                        });
                        _load();
                      },
                    ),
                ],
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(28, 0, 28, 12),
            child: Row(
              children: [
                Text('比赛', style: TextStyle(color: c.secondary, fontSize: 12, fontWeight: FontWeight.w700)),
                const SizedBox(width: 8),
                Text('${_matches.length}', style: TextStyle(color: c.tertiary, fontSize: 12)),
                const Spacer(),
                if (_loading) const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
              ],
            ),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 8),
              child: Text('赛事数据暂时不可用：$_error', style: TextStyle(color: c.danger, fontSize: 12)),
            ),
          Expanded(
            child: _matches.isEmpty && !_loading
                ? Center(child: Text(_error == null ? '当天暂无比赛数据' : '无法加载赛事数据', style: TextStyle(color: c.secondary)))
                : ListView.separated(
                    padding: const EdgeInsets.fromLTRB(28, 0, 28, 28),
                    itemCount: _matches.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 9),
                    itemBuilder: (context, index) {
                      final m = _matches[index];
                      final home = (m['homeTeam'] as Map?) ?? const {};
                      final away = (m['awayTeam'] as Map?) ?? const {};
                      final competition = (m['competition'] as Map?) ?? const {};
                      final state = (m['state'] ?? '').toString();
                      final live = const ['live', 'halftime', 'extraTime', 'penalties'].contains(state);
                      final homeScore = m['homeScore']?.toString() ?? '–';
                      final awayScore = m['awayScore']?.toString() ?? '–';
                      final shootout = m['homeShootoutScore'] != null && m['awayShootoutScore'] != null;
                      return Container(
                        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 15),
                        decoration: BoxDecoration(
                          color: c.surface,
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(color: live ? c.accentLine : c.hairline),
                        ),
                        child: Row(
                          children: [
                            SizedBox(
                              width: 116,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text((competition['name'] ?? '赛事').toString(), maxLines: 1, overflow: TextOverflow.ellipsis,
                                      style: TextStyle(color: c.secondary, fontSize: 11, fontWeight: FontWeight.w600)),
                                  const SizedBox(height: 5),
                                  Text(_status(m), style: TextStyle(color: live ? c.accent : c.tertiary, fontSize: 12, fontWeight: FontWeight.w700)),
                                  if (!live && _kickoff(m).isNotEmpty)
                                    Text(_kickoff(m), style: TextStyle(color: c.tertiary, fontSize: 11)),
                                ],
                              ),
                            ),
                            Expanded(child: Text((home['chineseName'] ?? home['name'] ?? '主队').toString(), textAlign: TextAlign.end,
                                maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: c.text, fontSize: 14, fontWeight: FontWeight.w600))),
                            const SizedBox(width: 16),
                            Column(
                              children: [
                                Text('$homeScore  :  $awayScore', style: TextStyle(color: c.text, fontSize: 18, fontWeight: FontWeight.w800)),
                                if (shootout)
                                  Text('点球 ${m['homeShootoutScore']}:${m['awayShootoutScore']}', style: TextStyle(color: c.secondary, fontSize: 10)),
                              ],
                            ),
                            const SizedBox(width: 16),
                            Expanded(child: Text((away['chineseName'] ?? away['name'] ?? '客队').toString(), maxLines: 1, overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: c.text, fontSize: 14, fontWeight: FontWeight.w600))),
                          ],
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
