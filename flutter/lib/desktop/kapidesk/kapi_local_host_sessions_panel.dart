import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/models/platform_model.dart';

const String kOptionKapiHostActiveSessions = 'kapi-host-active-sessions';
const String kOptionKapiHostDisconnectSession = 'kapi-host-disconnect-session';

Future<List<KapiLocalHostSession>> defaultFetchKapiLocalHostSessions() async {
  try {
    return await fetchKapiLocalHostSessionsForPolling();
  } catch (_) {
    return const <KapiLocalHostSession>[];
  }
}

// Pollers need to distinguish a failed bridge read from a successful empty list.
Future<List<KapiLocalHostSession>>
    fetchKapiLocalHostSessionsForPolling() async {
  final raw = await bind.mainGetOption(key: kOptionKapiHostActiveSessions);
  return KapiLocalHostSession.parseJson(raw);
}

Future<void> defaultDisconnectKapiLocalHostSession(String target) async {
  try {
    await bind.mainSetOption(
        key: kOptionKapiHostDisconnectSession, value: target);
  } catch (_) {
    // The next snapshot remains authoritative if the bridge is unavailable.
  }
}

enum _HostMode {
  controlling('控制中', 'Controlling'),
  connecting('连接中', 'Connecting'),
  viewOnly('仅观看', 'View only'),
  fileTransfer('文件传输', 'File transfer'),
  portForward('端口转发', 'Port forward'),
  camera('摄像头', 'Camera'),
  terminal('终端', 'Terminal'),
  coControl('协同控制', 'Co-control');

  const _HostMode(this.zh, this.en);
  final String zh;
  final String en;

  String label(bool isZh) => isZh ? zh : en;
}

@immutable
class KapiLocalHostSession {
  final int connId;
  final String state;
  final String controllerName;
  final String controllerPeerId;
  final String controllerPlatform;
  final String actorName;
  final String peerAddr;
  final String transport;
  final bool viewOnly;
  final bool coConnect;
  final bool privacyActive;
  final int connectedAtEpochSecs;

  const KapiLocalHostSession({
    required this.connId,
    this.state = 'controlling',
    this.controllerName = '',
    this.controllerPeerId = '',
    this.controllerPlatform = '',
    this.actorName = '',
    this.peerAddr = '',
    this.transport = '',
    this.viewOnly = false,
    this.coConnect = false,
    this.privacyActive = false,
    this.connectedAtEpochSecs = 0,
  });

  static List<KapiLocalHostSession> parseJson(String raw) {
    if (raw.trim().isEmpty) return const [];
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return const [];
    }
    if (decoded is! List) return const [];
    final sessions = <KapiLocalHostSession>[];
    for (final item in decoded) {
      if (item is! Map<String, dynamic>) continue;
      final id = item['conn_id'];
      final connId = id is int
          ? id
          : id is String
              ? int.tryParse(id.trim(), radix: 10)
              : null;
      if (connId == null) continue;

      String field(String key) => (item[key] ?? '').toString().trim();
      final start = num.tryParse(field('connected_at_epoch_secs'));
      sessions.add(KapiLocalHostSession(
        connId: connId,
        state: field('state'),
        controllerName: field('controller_name'),
        controllerPeerId: trimID(field('controller_peer_id')),
        controllerPlatform: field('controller_platform'),
        actorName: field('actor_name'),
        peerAddr: field('peer_addr'),
        transport: field('transport'),
        viewOnly: item['view_only'] == true,
        coConnect: item['co_connect'] == true,
        privacyActive: item['privacy_active'] == true,
        connectedAtEpochSecs:
            start != null && start.isFinite ? start.toInt() : 0,
      ));
    }
    return sessions;
  }

  String displayTitle({required bool isZh}) {
    if (controllerName.trim().isNotEmpty) return controllerName.trim();
    if (actorName.trim().isNotEmpty) return actorName.trim();
    if (controllerPeerId.trim().isNotEmpty) {
      return formatID(controllerPeerId.trim());
    }
    if (peerAddr.trim().isNotEmpty) return peerAddr.trim();
    return isZh ? '控制端 #$connId' : 'Controller #$connId';
  }

  String subtitleText({required bool isZh}) {
    final title = displayTitle(isZh: isZh);
    return [
      formatID(controllerPeerId.trim()),
      actorName.trim(),
      peerAddr.trim()
    ].where((part) => part.isNotEmpty && part != title).join(' · ');
  }

  String get platformLabel => switch (controllerPlatform.trim().toLowerCase()) {
        'ios' || 'iphone' || 'ipad' || 'ipados' => 'iOS',
        'android' => 'Android',
        'mac' || 'macos' || 'mac os' || 'darwin' => 'macOS',
        'win' || 'windows' || 'win32' || 'win64' => 'Windows',
        'linux' || 'ubuntu' => 'Linux',
        'web' => 'Web',
        '' => 'Other',
        _ => controllerPlatform.trim(),
      };

  IconData get platformIcon => switch (platformLabel) {
        'iOS' => Icons.phone_iphone_rounded,
        'Android' => Icons.phone_android_rounded,
        'macOS' => Icons.laptop_mac_rounded,
        'Windows' => Icons.desktop_windows_rounded,
        'Linux' => Icons.computer_rounded,
        'Web' => Icons.language_rounded,
        _ => Icons.devices_other_rounded,
      };

  _HostMode get _mode => switch (state.trim().toLowerCase()) {
        'connecting' => _HostMode.connecting,
        'file_transfer' => _HostMode.fileTransfer,
        'port_forward' => _HostMode.portForward,
        'camera' => _HostMode.camera,
        'terminal' => _HostMode.terminal,
        'view_only' => _HostMode.viewOnly,
        _ when viewOnly => _HostMode.viewOnly,
        _ when coConnect => _HostMode.coControl,
        _ => _HostMode.controlling,
      };

  String transportLabel({required bool isZh}) =>
      switch (transport.trim().toLowerCase()) {
        'udp_relay' => isZh ? 'UDP 中继' : 'UDP Relay',
        'tcp_relay' => isZh ? 'TCP 中继' : 'TCP Relay',
        'wss_relay' => isZh ? 'WSS 中继' : 'WSS Relay',
        'direct' => isZh ? '直连' : 'Direct',
        'webrtc' => 'WebRTC',
        _ => transport.trim(),
      };

  @override
  bool operator ==(Object other) =>
      other is KapiLocalHostSession &&
      connId == other.connId &&
      state == other.state &&
      controllerName == other.controllerName &&
      controllerPeerId == other.controllerPeerId &&
      controllerPlatform == other.controllerPlatform &&
      actorName == other.actorName &&
      peerAddr == other.peerAddr &&
      transport == other.transport &&
      viewOnly == other.viewOnly &&
      coConnect == other.coConnect &&
      privacyActive == other.privacyActive &&
      connectedAtEpochSecs == other.connectedAtEpochSecs;

  @override
  int get hashCode => Object.hash(
        connId,
        state,
        controllerName,
        controllerPeerId,
        controllerPlatform,
        actorName,
        peerAddr,
        transport,
        viewOnly,
        coConnect,
        privacyActive,
        connectedAtEpochSecs,
      );
}

String formatKapiLocalHostDuration(int connectedAtEpochSecs, DateTime now) {
  if (connectedAtEpochSecs <= 0) return '';
  final seconds = now.millisecondsSinceEpoch ~/ 1000 - connectedAtEpochSecs;
  if (seconds <= 0) return '00:00';
  String pad(int value) => value.toString().padLeft(2, '0');
  final mmss = '${pad(seconds ~/ 60 % 60)}:${pad(seconds % 60)}';
  return seconds < 3600 ? mmss : '${pad(seconds ~/ 3600)}:$mmss';
}

String formatKapiLocalHostSessionsSummary(
  List<KapiLocalHostSession> sessions, {
  required bool isZh,
}) {
  if (sessions.isEmpty) {
    return isZh ? '当前无控制端连入' : 'No incoming controllers';
  }
  final count = sessions.length;
  final counts = <_HostMode, int>{};
  for (final session in sessions) {
    final mode = session._mode;
    final key = mode == _HostMode.coControl ? _HostMode.controlling : mode;
    counts[key] = (counts[key] ?? 0) + 1;
  }
  return [
    isZh
        ? '当前有 $count 台控制端连入'
        : '$count incoming ${count == 1 ? 'controller' : 'controllers'}',
    for (final mode in _HostMode.values)
      if (counts.containsKey(mode))
        isZh
            ? '${counts[mode]} 台${mode.zh}'
            : '${counts[mode]} ${mode.en.toLowerCase()}',
  ].join(' · ');
}

/// The home header and a standalone panel use the same polling contract.
/// A controlled panel has no fetcher and never starts a second poll.
class KapiLocalHostSessionsPoller {
  KapiLocalHostSessionsPoller(this._onChanged);

  final VoidCallback _onChanged;
  Future<List<KapiLocalHostSession>> Function()? _fetch;
  Duration? _interval;
  Timer? _timer;
  bool _inFlight = false;
  bool _refreshPending = false;
  Completer<void>? _pendingRefreshCompleter;
  List<KapiLocalHostSession> _sessions = const [];

  List<KapiLocalHostSession> get sessions => _sessions;

  void update(
    Future<List<KapiLocalHostSession>> Function()? fetch,
    Duration interval,
  ) {
    if (_fetch == fetch && _interval == interval) return;
    _timer?.cancel();
    if (_fetch != fetch) _sessions = const [];
    _fetch = fetch;
    _interval = interval;
    if (fetch == null) {
      _completePendingRefresh();
      return;
    }
    _timer = Timer.periodic(interval, (_) {
      if (!_inFlight) unawaited(refresh());
    });
    unawaited(refresh());
  }

  Future<void> refresh() async {
    if (_fetch == null) return;
    if (_inFlight) {
      _refreshPending = true;
      return (_pendingRefreshCompleter ??= Completer<void>()).future;
    }
    _inFlight = true;
    try {
      do {
        _refreshPending = false;
        final List<KapiLocalHostSession> next;
        try {
          next = await _fetch!();
        } catch (_) {
          // Keep the last snapshot, but still honor a queued disconnect refresh.
          continue;
        }
        if (_fetch == null || _refreshPending || listEquals(next, _sessions)) {
          continue;
        }
        _sessions = List.unmodifiable(next);
        _onChanged();
      } while (_refreshPending);
    } finally {
      _inFlight = false;
      _completePendingRefresh();
    }
  }

  void _completePendingRefresh() {
    _refreshPending = false;
    _pendingRefreshCompleter?.complete();
    _pendingRefreshCompleter = null;
  }

  void dispose() {
    _timer?.cancel();
    _fetch = null;
    _completePendingRefresh();
  }
}

class KapiLocalHostSessionsPanel extends StatefulWidget {
  final List<KapiLocalHostSession>? sessions;
  final Future<List<KapiLocalHostSession>> Function()? fetchSessions;
  final Future<void> Function(String target)? disconnectSession;
  final Duration pollInterval;
  final DateTime Function()? nowProvider;
  final bool compact;
  final bool showEmptyState;
  final bool expanded;
  final VoidCallback? onToggleExpanded;
  final bool? isZhOverride;

  const KapiLocalHostSessionsPanel({
    super.key,
    this.sessions,
    this.fetchSessions,
    this.disconnectSession,
    this.pollInterval = const Duration(seconds: 2),
    this.nowProvider,
    this.compact = false,
    this.showEmptyState = true,
    this.expanded = true,
    this.onToggleExpanded,
    this.isZhOverride,
  });

  @override
  State<KapiLocalHostSessionsPanel> createState() =>
      _KapiLocalHostSessionsPanelState();
}

class _KapiLocalHostSessionsPanelState
    extends State<KapiLocalHostSessionsPanel> {
  late final _poller = KapiLocalHostSessionsPoller(() {
    if (mounted) setState(_syncDurationTimer);
  });
  final _now = ValueNotifier(DateTime.now());
  Timer? _durationTimer;
  final _disconnecting = <int>{};
  bool _disconnectingAll = false;

  List<KapiLocalHostSession> get _sessions =>
      widget.sessions ?? _poller.sessions;

  @override
  void initState() {
    super.initState();
    _syncSessions();
  }

  @override
  void didUpdateWidget(covariant KapiLocalHostSessionsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncSessions();
  }

  void _syncSessions() {
    _poller.update(
      widget.sessions == null ? widget.fetchSessions : null,
      widget.pollInterval,
    );
    _syncDurationTimer();
  }

  void _syncDurationTimer() {
    if (!widget.expanded || !_sessions.any((s) => s.connectedAtEpochSecs > 0)) {
      _durationTimer?.cancel();
      _durationTimer = null;
      return;
    }
    void tick() => _now.value = widget.nowProvider?.call() ?? DateTime.now();
    tick();
    _durationTimer ??=
        Timer.periodic(const Duration(seconds: 1), (_) => tick());
  }

  @override
  void dispose() {
    _poller.dispose();
    _durationTimer?.cancel();
    _now.dispose();
    super.dispose();
  }

  bool _canDisconnect(int? id) =>
      widget.disconnectSession != null &&
      !_disconnectingAll &&
      (id == null ? _disconnecting.isEmpty : !_disconnecting.contains(id));

  Future<void> _disconnect(int? id) async {
    if (!_canDisconnect(id)) return;
    setState(() {
      if (id == null) {
        _disconnectingAll = true;
      } else {
        _disconnecting.add(id);
      }
    });
    try {
      await widget.disconnectSession!(id?.toString() ?? 'all');
    } catch (_) {
      // Refresh even if the bridge failed after sending the command.
    }
    if (!mounted) return;
    await _poller.refresh();
    if (!mounted) return;
    setState(() {
      if (id == null) {
        _disconnectingAll = false;
      } else {
        _disconnecting.remove(id);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final sessions = _sessions;
    if (sessions.isEmpty && !widget.showEmptyState) {
      return const SizedBox.shrink();
    }
    final p = KapiDesktopPalette.of(context);
    final isZh = widget.isZhOverride ??
        (Localizations.maybeLocaleOf(context)?.languageCode == 'zh');
    return LayoutBuilder(builder: (context, constraints) {
      final compact = widget.compact || constraints.maxWidth < 390;
      final summary = _buildSummary(p, isZh);
      final panel = Container(
        key: const Key('kapi_local_host_sessions_panel'),
        padding:
            EdgeInsets.symmetric(horizontal: compact ? 12 : 16, vertical: 12),
        decoration: BoxDecoration(
          color: p.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: p.border),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (sessions.isEmpty)
              summary
            else if (compact) ...[
              summary,
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerRight,
                child: _disconnectButton(p, isZh),
              ),
            ] else
              Row(
                children: [
                  Expanded(child: summary),
                  const SizedBox(width: 10),
                  _disconnectButton(p, isZh),
                ],
              ),
            if (widget.expanded)
              for (final session in sessions)
                _buildSessionRow(p, session, isZh, compact),
          ],
        ),
      );
      return constraints.hasBoundedHeight
          ? SingleChildScrollView(primary: false, child: panel)
          : panel;
    });
  }

  Widget _buildSummary(KapiDesktopPalette p, bool isZh) {
    final empty = _sessions.isEmpty;
    final toggle = empty ? null : widget.onToggleExpanded;
    return InkWell(
      key: empty ? const Key('kapi_local_host_sessions_empty') : null,
      onTap: toggle,
      borderRadius: BorderRadius.circular(6),
      child: Row(
        children: [
          Icon(Icons.devices_rounded,
              size: 17, color: empty ? p.textMuted : p.green),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              formatKapiLocalHostSessionsSummary(_sessions, isZh: isZh),
              key: const Key('kapi_local_host_sessions_summary'),
              style: TextStyle(
                color: empty ? p.textSecondary : p.textPrimary,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                height: 1.4,
              ),
            ),
          ),
          if (toggle != null)
            Icon(
              widget.expanded
                  ? Icons.expand_less_rounded
                  : Icons.expand_more_rounded,
              size: 18,
              color: p.textSecondary,
            ),
        ],
      ),
    );
  }

  Widget _disconnectButton(
    KapiDesktopPalette p,
    bool isZh, {
    int? id,
    bool compact = false,
  }) {
    final key = id == null
        ? const Key('kapi_local_host_disconnect_all_btn')
        : Key('kapi_local_host_disconnect_btn_$id');
    final label = id == null
        ? (isZh ? '全部断开' : 'Disconnect all')
        : (isZh ? '断开' : 'Disconnect');
    final onPressed = _canDisconnect(id) ? () => _disconnect(id) : null;
    if (compact) {
      return IconButton(
        key: key,
        tooltip: label,
        color: p.danger,
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints.tightFor(width: 30, height: 30),
        icon: const Icon(Icons.link_off_rounded, size: 17),
        onPressed: onPressed,
      );
    }
    return OutlinedButton(
      key: key,
      onPressed: onPressed,
      style: OutlinedButton.styleFrom(
        foregroundColor: p.danger,
        side: BorderSide(color: p.dangerBorder),
        padding: const EdgeInsets.symmetric(horizontal: 9),
        minimumSize: const Size(0, 26),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
      ),
      child: Text(
        label,
        style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600),
      ),
    );
  }

  Widget _buildSessionRow(
    KapiDesktopPalette p,
    KapiLocalHostSession session,
    bool isZh,
    bool compact,
  ) {
    final subtitle = session.subtitleText(isZh: isZh);
    final mode = session._mode;
    final (fg, bg) = switch (mode) {
      _HostMode.connecting => (p.amber, p.amberSoft),
      _HostMode.controlling => (p.green, p.greenSoft),
      _HostMode.viewOnly => (p.textSecondary, p.subtle),
      _ => (p.accentText, p.accentSoft),
    };
    final transport = session.transportLabel(isZh: isZh);
    return Column(
      key: Key('kapi_local_host_session_row_${session.connId}'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Divider(height: 20, color: p.border),
        Row(
          children: [
            Expanded(
              child: Text(
                session.displayTitle(isZh: isZh),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: p.textPrimary,
                ),
              ),
            ),
            if (session.connectedAtEpochSecs > 0) ...[
              const SizedBox(width: 6),
              ValueListenableBuilder<DateTime>(
                valueListenable: _now,
                builder: (_, now, __) => Text(
                  formatKapiLocalHostDuration(
                      session.connectedAtEpochSecs, now),
                  key: Key('kapi_local_host_duration_${session.connId}'),
                  style: TextStyle(
                    fontFeatures: const [FontFeature.tabularFigures()],
                    fontSize: 11.5,
                    color: p.textSecondary,
                  ),
                ),
              ),
            ],
            const SizedBox(width: 8),
            _disconnectButton(p, isZh, id: session.connId, compact: compact),
          ],
        ),
        if (subtitle.isNotEmpty)
          Text(
            subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11.5, color: p.textSecondary),
          ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 6,
          runSpacing: 5,
          children: [
            _badge(session.platformLabel, p.textSecondary, p.subtle,
                icon: session.platformIcon),
            _badge(mode.label(isZh), fg, bg),
            if (session.privacyActive)
              _badge(isZh ? '隐私屏' : 'Privacy', p.accentText, p.accentSoft,
                  icon: Icons.visibility_off_outlined),
            if (session.coConnect && mode != _HostMode.coControl)
              _badge(
                  _HostMode.coControl.label(isZh), p.accentText, p.accentSoft),
            if (transport.isNotEmpty)
              _badge(transport, p.textSecondary, p.subtle),
          ],
        ),
      ],
    );
  }

  Widget _badge(String text, Color color, Color background, {IconData? icon}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 13, color: color),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  fontSize: 11, color: color, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}
