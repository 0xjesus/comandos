// The terminal pane header's account chip, in the chat dock: «main · 34/40 MCP ·
// 136 skills» next to each pane chip; a tap opens Cuenta · MCPs · Skills, read
// from `GET /pane-extensions?…&summary=1` (the same summary the desktop's pane
// header and the web dock use).
import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/connection.dart';
import '../../ui/theme.dart';
import '../../ui/web_kit.dart';
import 'pane_rows.dart';

/// Tools whose pane header shows the account chip (`ext_harness` on the web).
bool extHarness(String agent) =>
    const <String>{'claude', 'codex', 'grok', 'opencode', 'agy', 'omp', 'muse'}.contains(agent);

/// The chip's two lines: «34/40 MCP» over «136 skills»; «MCPs» over «Skills» before the summary.
(String, String) acctChipText(Map<String, Object?>? summary) {
  if (summary == null || summary['ok'] != true) return ('MCPs', 'Skills');
  final Map<String, Object?> mcps = _map(summary['mcps']);
  final Map<String, Object?> skills = _map(summary['skills']);
  return ('${_n(mcps['on'])}/${_n(mcps['total'])} MCP', '${_n(skills['on'])} skills');
}

/// MCPs that did not connect, from a summary.
int downCount(Map<String, Object?>? summary) => summary == null ? 0 : _list(_map(summary['mcps'])['down']).length;

Map<String, Object?> _map(Object? v) => v is Map ? v.cast<String, Object?>() : const <String, Object?>{};
List<Object?> _list(Object? v) => v is List ? v : const <Object?>[];
int _n(Object? v) => v is num ? v.toInt() : 0;
String _name(Object? v) => v is Map ? (v['name']?.toString() ?? '') : (v?.toString() ?? '');

/// Summaries per `session|pane`, refreshed at most every 10 minutes.
class PaneExtensions extends ChangeNotifier {
  PaneExtensions(this._connection);

  final Connection _connection;
  final Map<String, (DateTime, Map<String, Object?>)> _cache = <String, (DateTime, Map<String, Object?>)>{};
  final Set<String> _busy = <String>{};
  bool _disposed = false;

  Map<String, Object?>? summary(String session, String pane) => _cache['$session|$pane']?.$2;

  /// Fetches what is missing or older than [fresh] for the agent panes in [rows].
  void want(String session, List<PaneRow> rows, {Duration fresh = const Duration(minutes: 10)}) {
    for (final PaneRow r in rows) {
      if (!extHarness(r.agent)) continue;
      final String key = '$session|${r.pane}';
      final (DateTime, Map<String, Object?>)? have = _cache[key];
      if (have != null && DateTime.now().difference(have.$1) < fresh) continue;
      if (!_busy.add(key)) continue;
      unawaited(_fetch(key, session, r));
    }
  }

  Future<void> _fetch(String key, String session, PaneRow r) async {
    try {
      final api = _connection.api;
      if (api == null) return;
      final r0 = await api.request('GET', '/pane-extensions', query: <String, String>{
        'session': session,
        'pane': r.pane,
        'harness': r.agent,
        'account': r.account,
        'summary': '1',
      }, timeout: const Duration(seconds: 20));
      final Object? json = r0.json;
      if (r0.ok && json is Map && json['ok'] == true) {
        _cache[key] = (DateTime.now(), json.cast<String, Object?>());
        if (!_disposed) notifyListeners();
      }
    } catch (_) {
      // No summary: the chip keeps «MCPs · Skills».
    } finally {
      _busy.remove(key);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// The chip beside a pane chip.
class AcctChip extends StatelessWidget {
  const AcctChip({super.key, required this.row, required this.summary, required this.onTap, this.inset = false});

  /// Inside the pane's own (brand) bar: a darker inset with white ink.
  final bool inset;

  final PaneRow row;
  final Map<String, Object?>? summary;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final int down = downCount(summary);
    final (String top, String sub) = acctChipText(summary);
    return Semantics(
      button: true,
      label: 'Cuenta, MCPs y skills de este pane',
      child: WebButton(
        onTap: onTap,
        face: inset ? const Color(0x40000000) : Orbita.panel2,
        ink: inset ? Colors.white : Orbita.text,
        radius: 10,
        lip: inset ? 0 : 2,
        minHeight: inset ? 38 : 44,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(top,
                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 12.5, fontWeight: FontWeight.w700, color: inset ? Colors.white : Orbita.text)),
                if (down > 0) ...<Widget>[
                  const SizedBox(width: 5),
                  Text('⚠$down', style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, fontWeight: FontWeight.w700, color: inset ? const Color(0xFFFFB4B0) : Orbita.err)),
                ],
              ],
            ),
            Text(sub, style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, color: inset ? Colors.white70 : Orbita.dim)),
          ],
        ),
      ),
    );
  }
}

/// Cuenta · MCPs · Skills of one pane, from its summary.
Future<void> showPaneExtensions(BuildContext context, PaneRow row, PaneExtensions ext, String session) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Orbita.panel,
    barrierColor: Colors.black54,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      side: BorderSide(color: Orbita.line2),
    ),
    builder: (BuildContext c) => SizedBox(
      height: MediaQuery.sizeOf(c).height * .6,
      // Fills in when a summary still on its way arrives.
      child: ListenableBuilder(
        listenable: ext,
        builder: (BuildContext _, Widget? _) => PaneExtensionsSheet(row: row, summary: ext.summary(session, row.pane)),
      ),
    ),
  );
}

class PaneExtensionsSheet extends StatelessWidget {
  const PaneExtensionsSheet({super.key, required this.row, required this.summary});

  final PaneRow row;
  final Map<String, Object?>? summary;

  @override
  Widget build(BuildContext context) {
    final Map<String, Object?> mcps = _map(summary?['mcps']);
    final Map<String, Object?> skills = _map(summary?['skills']);
    final List<String> up = _list(mcps['up']).map(_name).where((String s) => s.isNotEmpty).toList();
    final List<String> down = _list(mcps['down']).map(_name).where((String s) => s.isNotEmpty).toList();
    final List<String> skillNames = _list(skills['list']).map(_name).where((String s) => s.isNotEmpty).toList();
    final String account = (summary?['account'] as String?)?.trim().isNotEmpty == true ? summary!['account'] as String : row.account;
    const TextStyle head = TextStyle(fontFamily: Orbita.sans, fontSize: 11.5, fontWeight: FontWeight.w700, letterSpacing: .6, color: Orbita.faint);
    const TextStyle item = TextStyle(fontFamily: Orbita.sans, fontSize: 14, color: Orbita.text);
    Widget list(List<Widget> children) => ListView(padding: const EdgeInsets.fromLTRB(16, 12, 16, 20), children: children);
    Widget line(String t, {Color? dot}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Row(children: <Widget>[
            if (dot != null) ...<Widget>[
              Container(width: 8, height: 8, decoration: BoxDecoration(color: dot, shape: BoxShape.circle)),
              const SizedBox(width: 10),
            ],
            Expanded(child: Text(t, style: item)),
          ]),
        );
    final bool loaded = summary != null && summary!['ok'] == true;
    const Widget waiting = Padding(
      padding: EdgeInsets.all(16),
      child: Text('Leyendo los MCPs y skills de este pane…',
          style: TextStyle(fontFamily: Orbita.sans, fontSize: 14, color: Orbita.dim)),
    );
    return DefaultTabController(
      length: 3,
      child: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
            child: Text('${paneLabel(row)}${row.title.isEmpty ? '' : ' · ${row.title}'}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontFamily: Orbita.sans, fontSize: 15, fontWeight: FontWeight.w700, color: Orbita.text)),
          ),
          TabBar(
            labelColor: Orbita.text,
            unselectedLabelColor: Orbita.dim,
            indicatorColor: Orbita.brand,
            dividerColor: Orbita.line,
            labelStyle: const TextStyle(fontFamily: Orbita.sans, fontSize: 13.5, fontWeight: FontWeight.w600),
            tabs: <Widget>[
              const Tab(text: 'Cuenta'),
              Tab(text: loaded ? 'MCPs ${_n(mcps['on'])}/${_n(mcps['total'])}' : 'MCPs'),
              Tab(text: loaded ? 'Skills ${_n(skills['on'])}' : 'Skills'),
            ],
          ),
          Expanded(
            child: TabBarView(
              children: <Widget>[
                list(<Widget>[
                  const Text('CUENTA', style: head),
                  const SizedBox(height: 6),
                  Text(account.isEmpty ? 'Este CLI no tiene una cuenta que mostrar.' : account, style: item),
                  const SizedBox(height: 14),
                  const Text('Para cambiarla, usa el menú de la cuenta en el escritorio.',
                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, color: Orbita.dim)),
                ]),
                if (!loaded)
                  waiting
                else
                  list(<Widget>[
                    if (down.isNotEmpty) ...<Widget>[
                      Text('SIN CONECTAR (${down.length})', style: head),
                      for (final String n in down) line(n, dot: Orbita.err),
                      const SizedBox(height: 12),
                    ],
                    Text('CONECTADOS (${up.length})', style: head),
                    for (final String n in up) line(n, dot: Orbita.done),
                  ]),
                if (!loaded)
                  waiting
                else
                  list(<Widget>[
                    Text('ACTIVAS (${skillNames.length})', style: head),
                    for (final String n in skillNames) line(n),
                  ]),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
