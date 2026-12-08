import 'dart:async';

import 'package:flutter/material.dart';

import '../core/app_controller.dart';
import '../theme/idj_theme.dart';

class FootballLiveScreen extends StatefulWidget {
  final AppController ctrl;
  const FootballLiveScreen({super.key, required this.ctrl});

  @override
  State<FootballLiveScreen> createState() => _FootballLiveScreenState();
}

class _FootballLiveScreenState extends State<FootballLiveScreen> with WidgetsBindingObserver {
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
  bool _appResumed = true;
  int _loadGeneration = 0;
  Timer? _refreshTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refreshTimer = Timer.periodic(const Duration(seconds: 45), (_) {
      if (_appResumed && widget.ctrl.activeTab == NavTab.football && !_loading) {
        _load();
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _loadLeagueCatalog();
      if (mounted) await _load();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appResumed = state == AppLifecycleState.resumed;
    if (_appResumed && widget.ctrl.activeTab == NavTab.football && !_loading) {
      _load();
    }
  }

  @override
  void dispose() {
    _loadGeneration++;
    _refreshTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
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
    if (!mounted || _selected.isEmpty || widget.ctrl.core == null) return;
    final generation = ++_loadGeneration;
    final requestedDate = _dateKey;
    final requestedLeagues = _selected.toList(growable: false);
    setState(() { _loading = true; _error = null; });
    try {
      final result = await widget.ctrl.core!.invoke('football.espn_scoreboards', {
        'leagueSlugs': requestedLeagues,
        'date': requestedDate,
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
      if (mounted && generation == _loadGeneration) {
        setState(() { _matches = matches; _loading = false; });
      }
    } catch (e) {
      if (mounted && generation == _loadGeneration) {
        setState(() { _error = e.toString(); _loading = false; });
      }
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
    setState(() {
      _date = DateTime(picked.year, picked.month, picked.day);
      _matches = [];
      _error = null;
    });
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

  Future<Map<String, dynamic>> _fetchMatchChannels(Map<String, dynamic> match) async {
    final core = widget.ctrl.core;
    if (core == null) throw StateError('赛事服务尚未初始化');
    final kickoff = (match['kickoffAt'] ?? '').toString();
    final home = (match['homeTeam'] as Map?) ?? const {};
    final away = (match['awayTeam'] as Map?) ?? const {};
    final competition = (match['competition'] as Map?) ?? const {};
    final rawDate = kickoff.length >= 10 ? kickoff.substring(0, 10) : _dateKey;
    final rawTime = kickoff.length >= 16 ? kickoff.substring(11, 16) : '';
    final state = (match['state'] ?? '').toString();
    final espnMatch = <String, dynamic>{
      'home': {'name': home['name'] ?? ''},
      'away': {'name': away['name'] ?? ''},
      'date': rawDate,
      'kickoff': rawTime,
      'league': competition['name'] ?? '',
      'leagueSlug': match['leagueSlug'] ?? '',
      'status': const ['live', 'halftime', 'extraTime', 'penalties'].contains(state)
          ? 'live'
          : state == 'finished' ? 'finished' : 'upcoming',
      'homeScore': match['homeScore'],
      'awayScore': match['awayScore'],
    };

    final indexResult = await core.invoke('football.plugin_matches', {'date': rawDate});
    final sourceMatches = indexResult is Map ? (indexResult['matches'] as List? ?? const []) : const [];
    final matched = await core.invoke('football.match_event', {
      'espnMatch': espnMatch,
      'matches': sourceMatches,
    });
    if (matched is! Map || matched['matched'] != true || (matched['eventId'] ?? '').toString().isEmpty) {
      final message = matched is Map ? (matched['message'] ?? '暂无匹配的直播赛事') : '暂无匹配的直播赛事';
      throw StateError(message.toString());
    }
    final eventId = matched['eventId'].toString();
    final channelResult = await core.invoke('football.channels', {
      'eventId': eventId,
      'espnMatch': espnMatch,
    });
    final lines = channelResult is Map ? (channelResult['lines'] as List? ?? const []) : const [];
    return {
      'eventId': eventId,
      'espnMatch': espnMatch,
      'lines': lines,
      'message': channelResult is Map ? channelResult['message'] : null,
    };
  }

  Future<void> _playFootballChannel(
    String eventId,
    Map<String, dynamic> espnMatch,
    Map line,
    Map channel,
  ) async {
    final result = await widget.ctrl.core!.invoke('football.resolve', {
      'eventId': eventId,
      'lineId': line['id'],
      'channelId': channel['id'],
    });
    final streams = result is Map ? (result['streams'] as List? ?? const []) : const [];
    if (streams.isEmpty || streams.first is! Map) {
      widget.ctrl.showToast('直播线路解析失败');
      return;
    }
    final stream = streams.first as Map;
    final url = (stream['url'] ?? '').toString();
    final headers = <String, String>{};
    if (stream['headers'] is Map) {
      (stream['headers'] as Map).forEach((key, value) {
        headers[key.toString()] = value.toString();
      });
    }
    final home = (espnMatch['home'] as Map?)?['name'] ?? '';
    final away = (espnMatch['away'] as Map?)?['name'] ?? '';
    await widget.ctrl.playFootballStream(
      title: '$home vs $away · ${line['name'] ?? '赛事直播'}',
      url: url,
      headers: headers,
    );
  }

  Future<Map<String, dynamic>> _fetchMatchDetail(Map<String, dynamic> match) async {
    final core = widget.ctrl.core;
    if (core == null) throw StateError('赛事服务尚未初始化');
    final eventId = (match['providerEventId'] ?? '').toString();
    final leagueSlug = (match['leagueSlug'] ?? '').toString();
    if (eventId.isEmpty || leagueSlug.isEmpty) {
      throw StateError('缺少 ESPN 比赛标识');
    }
    final result = await core.invoke('football.espn_detail', {
      'leagueSlug': leagueSlug,
      'eventId': eventId,
    });
    if (result is! Map) throw StateError('ESPN 详情数据格式无效');
    return Map<String, dynamic>.from(result);
  }

  String _eventLabel(Map event) {
    switch ((event['kind'] ?? '').toString()) {
      case 'goal': return '进球';
      case 'ownGoal': return '乌龙球';
      case 'penalty': return event['isShootoutAttempt'] == true ? '点球大战' : '点球';
      case 'redCard': return '红牌';
      case 'yellowCard': return '黄牌';
      case 'substitution': return '换人';
      default: return '比赛事件';
    }
  }

  Future<void> _openMatch(Map<String, dynamic> match) async {
    final future = _fetchMatchChannels(match);
    final detailFuture = _fetchMatchDetail(match);
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final c = dialogContext.idj;
        final home = (match['homeTeam'] as Map?) ?? const {};
        final away = (match['awayTeam'] as Map?) ?? const {};
        return AlertDialog(
          backgroundColor: c.surface,
          title: Text('${home['chineseName'] ?? home['name'] ?? '主队'}  vs  ${away['chineseName'] ?? away['name'] ?? '客队'}',
              style: TextStyle(color: c.text, fontSize: 17, fontWeight: FontWeight.w700)),
          content: SizedBox(
            width: 560,
            height: 560,
            child: Column(
              children: [
                Expanded(
                  child: FutureBuilder<Map<String, dynamic>>(
                    future: future,
                    builder: (context, snapshot) {
                      if (snapshot.connectionState != ConnectionState.done) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      if (snapshot.hasError) {
                        return Center(child: Text(snapshot.error.toString(), style: TextStyle(color: c.secondary)));
                      }
                      final data = snapshot.data ?? const {};
                      final lines = (data['lines'] as List? ?? const []);
                      if (lines.isEmpty) {
                        return Center(child: Text((data['message'] ?? '暂无直播线路可用').toString(), style: TextStyle(color: c.secondary)));
                      }
                      return ListView(
                        children: [
                          Text('直播线路', style: TextStyle(color: c.text, fontWeight: FontWeight.w700)),
                          for (final rawLine in lines)
                            if (rawLine is Map) ...[
                              Padding(
                                padding: const EdgeInsets.only(top: 8, bottom: 4),
                                child: Text((rawLine['name'] ?? '直播线路').toString(), style: TextStyle(color: c.accent, fontWeight: FontWeight.w700)),
                              ),
                              for (final rawChannel in (rawLine['channels'] as List? ?? const []))
                                if (rawChannel is Map)
                                  ListTile(
                                    dense: true,
                                    contentPadding: EdgeInsets.zero,
                                    title: Text((rawChannel['name'] ?? '线路').toString(), style: TextStyle(color: c.text)),
                                    trailing: Icon(Icons.play_circle_outline_rounded, color: c.accent),
                                    onTap: () async {
                                      Navigator.of(dialogContext).pop();
                                      try {
                                        await _playFootballChannel(
                                          (data['eventId'] ?? '').toString(),
                                          Map<String, dynamic>.from(data['espnMatch'] as Map),
                                          rawLine,
                                          rawChannel,
                                        );
                                      } catch (e) {
                                        widget.ctrl.showToast('线路解析失败：$e');
                                      }
                                    },
                                  ),
                            ],
                        ],
                      );
                    },
                  ),
                ),
                Divider(color: c.hairline),
                SizedBox(
                  height: 220,
                  child: FutureBuilder<Map<String, dynamic>>(
                    future: detailFuture,
                    builder: (context, snapshot) {
                      if (snapshot.connectionState != ConnectionState.done) {
                        return Center(child: Text('正在加载比赛详情…', style: TextStyle(color: c.secondary)));
                      }
                      if (snapshot.hasError) {
                        return Center(child: Text('比赛事件暂不可用', style: TextStyle(color: c.secondary)));
                      }
                      final detail = snapshot.data ?? const {};
                      final events = (detail['events'] as List? ?? const []).whereType<Map>().toList();
                      final stats = (detail['teamStatistics'] as List? ?? const []).whereType<Map>().toList();
                      final players = (detail['players'] as List? ?? const []).whereType<Map>().toList();
                      final formations = (detail['formations'] as List? ?? const []).whereType<Map>().toList();
                      final homeId = (home['id'] ?? '').toString();
                      final awayId = (away['id'] ?? '').toString();
                      String teamName(dynamic id) {
                        if (id?.toString() == homeId) return (home['chineseName'] ?? home['name'] ?? '主队').toString();
                        if (id?.toString() == awayId) return (away['chineseName'] ?? away['name'] ?? '客队').toString();
                        return '';
                      }
                      return ListView(
                        children: [
                          Text('比赛事件', style: TextStyle(color: c.text, fontWeight: FontWeight.w700)),
                          if (events.isEmpty)
                            Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: Text('暂无事件记录', style: TextStyle(color: c.secondary, fontSize: 12))),
                          for (final event in events)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 3),
                              child: Text(
                                '${(event['displayClock'] ?? '').toString()}  ${_eventLabel(event)}  ${teamName(event['teamId'])}  ${(event['description'] ?? '').toString()}',
                                style: TextStyle(color: c.text, fontSize: 11),
                              ),
                            ),
                          if (stats.isNotEmpty) ...[
                            const SizedBox(height: 8),
                            Text('球队统计', style: TextStyle(color: c.text, fontWeight: FontWeight.w700)),
                            for (final team in stats)
                              for (final stat in (team['statistics'] as List? ?? const []).whereType<Map>().take(6))
                                Text('${teamName(team['teamId'])} · ${stat['name'] ?? ''}：${stat['displayValue'] ?? ''}',
                                    style: TextStyle(color: c.secondary, fontSize: 11)),
                          ],
                          if (formations.isNotEmpty || players.isNotEmpty) ...[
                            const SizedBox(height: 8),
                            Text('阵容', style: TextStyle(color: c.text, fontWeight: FontWeight.w700)),
                            for (final formation in formations)
                              Text('${teamName(formation['teamId'])} · ${formation['formation'] ?? ''}',
                                  style: TextStyle(color: c.secondary, fontSize: 11)),
                            for (final player in players.where((p) => p['isStarter'] == true))
                              Text('${teamName(player['teamId'])}  ${player['jersey'] ?? ''}  ${player['name'] ?? ''}  ${player['position'] ?? ''}',
                                  style: TextStyle(color: c.secondary, fontSize: 11)),
                          ],
                        ],
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
          actions: [TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: const Text('关闭'))],
        );
      },
    );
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
                      return InkWell(
                        borderRadius: BorderRadius.circular(16),
                        onTap: () => _openMatch(m),
                        child: Container(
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
