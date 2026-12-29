import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' hide Dialog;
import 'package:flutter_hbb/desktop/kapidesk/kapi_desktop_ui_config.dart';
import 'package:flutter_hbb/desktop/kapidesk/kapi_peers_panel.dart';
import 'package:flutter_hbb/models/kapi_assist_service.dart';

bool _isZhAssistUi() =>
    kapiTranslate('Configure') == '配置' || kapiTranslate('Login') == '登录';

/// Persistent top banner displayed on the guest client during an active
/// temporary external assist session.
class KapiGuestAssistBanner extends StatefulWidget {
  final KapiGuestAssistSession session;
  final VoidCallback onLeave;
  final void Function(String peerId)? onConnectTarget;
  final DateTime Function()? nowProvider;

  const KapiGuestAssistBanner({
    Key? key,
    required this.session,
    required this.onLeave,
    this.onConnectTarget,
    this.nowProvider,
  }) : super(key: key);

  @override
  State<KapiGuestAssistBanner> createState() => _KapiGuestAssistBannerState();
}

class _KapiGuestAssistBannerState extends State<KapiGuestAssistBanner> {
  Timer? _tickTimer;
  bool _leaving = false;

  @override
  void initState() {
    super.initState();
    _tickTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tickTimer?.cancel();
    super.dispose();
  }

  DateTime _now() => (widget.nowProvider ?? () => DateTime.now().toUtc())();

  @override
  Widget build(BuildContext context) {
    final p = KapiDesktopPalette.of(context);
    final isZh = _isZhAssistUi();
    final session = widget.session;
    final remaining = formatKapiAssistRemaining(session.remainingAt(_now()));

    final String summary;
    if (session.isGuestToEmployee) {
      final target = session.targetDeviceName.isNotEmpty
          ? '${session.targetDeviceName} (${session.targetPeerId})'
          : session.targetPeerId;
      summary = isZh
          ? '外部协助模式 · ${session.creatorLabel} 授权你连接 $target'
          : 'External Assist · Authorized by ${session.creatorLabel} to connect $target';
    } else {
      summary = isZh
          ? '外部协助模式 · 等待 ${session.creatorLabel} 协助本机'
          : 'External Assist · ${session.creatorLabel} assisting this device';
    }

    return Container(
      key: const Key('kapi_guest_assist_banner'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: p.accentSoft,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: p.accent.withOpacity(0.32)),
      ),
      child: Row(
        children: [
          Icon(Icons.support_agent_rounded, size: 17, color: p.accentText),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  summary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: p.textPrimary,
                  ),
                ),
                const SizedBox(height: 1),
                Text(
                  isZh ? '剩余有效时间 $remaining · 退出后自动清除临时服务器配置' : 'Remaining $remaining · Temporary server config clears on exit',
                  key: const Key('kapi_guest_assist_countdown'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: p.textSecondary),
                ),
              ],
            ),
          ),
          if (session.isGuestToEmployee &&
              session.targetPeerId.isNotEmpty &&
              widget.onConnectTarget != null) ...[
            const SizedBox(width: 8),
            SizedBox(
              height: 28,
              child: ElevatedButton.icon(
                key: const Key('kapi_guest_assist_connect_btn'),
                onPressed: () => widget.onConnectTarget!(session.targetPeerId),
                style: ElevatedButton.styleFrom(
                  backgroundColor: p.accent,
                  foregroundColor: Colors.white,
                  elevation: 0,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(7),
                  ),
                ),
                icon: const Icon(Icons.play_arrow_rounded, size: 14),
                label: Text(
                  isZh ? '一键连接' : 'Connect',
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ],
          const SizedBox(width: 8),
          SizedBox(
            height: 28,
            child: OutlinedButton(
              key: const Key('kapi_guest_assist_leave_btn'),
              onPressed: _leaving
                  ? null
                  : () {
                      setState(() => _leaving = true);
                      widget.onLeave();
                    },
              style: OutlinedButton.styleFrom(
                foregroundColor: p.danger,
                backgroundColor: p.surface,
                side: BorderSide(color: p.dangerBorder),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(7),
                ),
              ),
              child: Text(
                isZh ? '退出协助' : 'Leave Assist',
                style: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Modal content for redeeming an 8-character employee-issued external assist code.
class KapiRedeemAssistCodeDialogContent extends StatefulWidget {
  final Future<KapiGuestAssistSession> Function(String code) onRedeem;
  final VoidCallback onClose;

  const KapiRedeemAssistCodeDialogContent({
    Key? key,
    required this.onRedeem,
    required this.onClose,
  }) : super(key: key);

  @override
  State<KapiRedeemAssistCodeDialogContent> createState() =>
      _KapiRedeemAssistCodeDialogContentState();
}

class _KapiRedeemAssistCodeDialogContentState
    extends State<KapiRedeemAssistCodeDialogContent> {
  final TextEditingController _controller = TextEditingController();
  bool _submitting = false;
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final isZh = _isZhAssistUi();
    final normalized = normalizeKapiAssistCode(_controller.text);
    if (normalized.isEmpty) {
      setState(() {
        _error = isZh
            ? '请输入有效的 8 位外部协助码（例如 KP48-92TX）'
            : 'Please enter a valid 8-character assist code (e.g. KP48-92TX)';
      });
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await widget.onRedeem(normalized);
      if (mounted) {
        widget.onClose();
      }
    } on KapiAssistException catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = e.localizedMessage(isZh: isZh);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = e.toString();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = KapiDesktopPalette.of(context);
    final isZh = _isZhAssistUi();

    return Container(
      key: const Key('kapi_redeem_assist_dialog'),
      width: 360,
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: p.borderStrong),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.24),
            blurRadius: 36,
            offset: const Offset(0, 16),
          ),
        ],
      ),
      padding: const EdgeInsets.all(20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.vpn_key_outlined, size: 17, color: p.accent),
              const SizedBox(width: 8),
              Text(
                isZh ? '输入外部协助码' : 'Enter External Assist Code',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: p.textPrimary,
                ),
              ),
              const Spacer(),
              InkWell(
                key: const Key('kapi_redeem_assist_close_btn'),
                borderRadius: BorderRadius.circular(7),
                onTap: _submitting ? null : widget.onClose,
                child: SizedBox(
                  width: 26,
                  height: 26,
                  child: Icon(Icons.close_rounded, size: 16, color: p.textMuted),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            isZh
                ? '向内部员工索取 8 位临时协助码，验证后自动接入临时协助通道，退出或到期后自动清除。'
                : 'Enter the 8-character temporary assist code issued by an employee.',
            style: TextStyle(fontSize: 12, color: p.textSecondary, height: 1.4),
          ),
          const SizedBox(height: 14),
          TextField(
            key: const Key('kapi_redeem_assist_input'),
            controller: _controller,
            autofocus: true,
            enabled: !_submitting,
            textCapitalization: TextCapitalization.characters,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              letterSpacing: 1.6,
              color: p.textPrimary,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
            decoration: InputDecoration(
              hintText: 'KP48-92TX',
              hintStyle: TextStyle(
                color: p.textMuted,
                letterSpacing: 1.6,
                fontWeight: FontWeight.w500,
              ),
              filled: true,
              fillColor: p.subtle,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(9),
                borderSide: BorderSide(color: p.borderStrong),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(9),
                borderSide: BorderSide(color: p.borderStrong),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(9),
                borderSide: BorderSide(color: p.accent, width: 1.5),
              ),
            ),
            onSubmitted: (_) => unawaited(_submit()),
          ),
          if (_error != null) ...[
            const SizedBox(height: 10),
            Container(
              key: const Key('kapi_redeem_assist_error'),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: p.dangerSoft,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: p.dangerBorder),
              ),
              child: Text(
                _error!,
                style: TextStyle(fontSize: 11.5, color: p.danger),
              ),
            ),
          ],
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 38,
                  child: OutlinedButton(
                    key: const Key('kapi_redeem_assist_cancel_btn'),
                    onPressed: _submitting ? null : widget.onClose,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: p.textSecondary,
                      side: BorderSide(color: p.borderStrong),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(9),
                      ),
                    ),
                    child: Text(isZh ? '取消' : kapiTranslate('Cancel')),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: SizedBox(
                  height: 38,
                  child: ElevatedButton(
                    key: const Key('kapi_redeem_assist_submit_btn'),
                    onPressed: _submitting ? null : () => unawaited(_submit()),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: p.accent,
                      foregroundColor: Colors.white,
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(9),
                      ),
                    ),
                    child: _submitting
                        ? const SizedBox(
                            width: 15,
                            height: 15,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : Text(
                            isZh ? '加入协助' : 'Join Assist',
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Opens the external assist code redeem modal and returns the activated session.
Future<KapiGuestAssistSession?> showKapiRedeemAssistCodeDialog(
  BuildContext context, {
  KapiAssistService? service,
}) async {
  final svc = service ?? KapiAssistService.instance;
  KapiGuestAssistSession? redeemed;
  await showDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierColor: Colors.black.withOpacity(0.36),
    builder: (dialogCtx) => Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.all(24),
      child: KapiRedeemAssistCodeDialogContent(
        onRedeem: (code) async {
          redeemed = await svc.redeemCode(code: code);
          return redeemed!;
        },
        onClose: () => Navigator.of(dialogCtx).pop(),
      ),
    ),
  );
  if (redeemed != null) {
    final isZh = _isZhAssistUi();
    showToast(isZh ? '已接入外部临时协助模式' : 'Joined external assist session');
  }
  return redeemed;
}

/// Employee-side card inside `临时协助（设备码）` for generating, monitoring,
/// connecting to, and revoking short-lived external assist sessions.
class KapiEmployeeExternalAssistCard extends StatefulWidget {
  final List<KapiPeerEntry> myDevices;
  final String myPeerId;
  final void Function(String peerId) onConnectGuest;
  final KapiAssistService? service;

  const KapiEmployeeExternalAssistCard({
    Key? key,
    required this.myDevices,
    required this.myPeerId,
    required this.onConnectGuest,
    this.service,
  }) : super(key: key);

  @override
  State<KapiEmployeeExternalAssistCard> createState() =>
      _KapiEmployeeExternalAssistCardState();
}

class _KapiEmployeeExternalAssistCardState
    extends State<KapiEmployeeExternalAssistCard> {
  String _direction = kAssistDirectionEmployeeToGuest;
  int _ttlMinutes = 60;
  String _selectedTargetPeerId = '';
  final TextEditingController _noteController = TextEditingController();

  bool _loadingList = false;
  bool _creating = false;
  String? _error;
  String? _latestCode;
  String? _latestAssistId;
  List<KapiAssistSessionRecord> _sessions = const [];
  Timer? _pollTimer;

  KapiAssistService get _svc => widget.service ?? KapiAssistService.instance;

  @override
  void initState() {
    super.initState();
    _syncDefaultTarget();
    unawaited(_refreshSessions());
    _pollTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (mounted && _sessions.any((s) => s.isLive)) {
        unawaited(_refreshSessions(silent: true));
      }
    });
  }

  @override
  void didUpdateWidget(covariant KapiEmployeeExternalAssistCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncDefaultTarget();
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _noteController.dispose();
    super.dispose();
  }

  String _normalizePeerId(String raw) =>
      raw.replaceAll(RegExp(r'\s+'), '').trim();

  List<MapEntry<String, String>> _eligibleTargetDevices(bool isZh) {
    final seen = <String>{};
    final result = <MapEntry<String, String>>[];
    final cleanSelfId = _normalizePeerId(widget.myPeerId);
    for (final dev in widget.myDevices) {
      if (!dev.isSelf && !dev.peer.ownedByMe) continue;
      final id = _normalizePeerId(dev.peer.id);
      if (id.isEmpty || !seen.add(id)) continue;
      result.add(MapEntry(id, '${dev.displayTitle} · $id'));
    }
    if (cleanSelfId.isNotEmpty && seen.add(cleanSelfId)) {
      result.insert(
        0,
        MapEntry(
          cleanSelfId,
          '${isZh ? '本机' : 'This Device'} · $cleanSelfId',
        ),
      );
    }
    return result;
  }

  void _syncDefaultTarget() {
    final eligible = _eligibleTargetDevices(_isZhAssistUi());
    final ids = eligible.map((e) => e.key).toList(growable: false);
    final cleanSelfId = _normalizePeerId(widget.myPeerId);
    if (_selectedTargetPeerId.isNotEmpty &&
        ids.contains(_selectedTargetPeerId)) {
      return;
    }
    if (cleanSelfId.isNotEmpty && ids.contains(cleanSelfId)) {
      _selectedTargetPeerId = cleanSelfId;
    } else if (ids.isNotEmpty) {
      _selectedTargetPeerId = ids.first;
    } else {
      _selectedTargetPeerId = '';
    }
  }

  Future<void> _refreshSessions({bool silent = false}) async {
    if (!silent && mounted) {
      setState(() => _loadingList = true);
    }
    try {
      final list = await _svc.listSessions();
      if (!mounted) return;
      setState(() {
        _sessions = list;
        _loadingList = false;
        if (!silent) _error = null;
        if (_latestAssistId != null &&
            !list.any((s) => s.id == _latestAssistId && s.isLive)) {
          _latestCode = null;
          _latestAssistId = null;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingList = false;
        if (!silent) {
          _error = e is KapiAssistException
              ? e.localizedMessage(isZh: _isZhAssistUi())
              : e.toString();
        }
      });
    }
  }

  Future<void> _createAssist() async {
    final isZh = _isZhAssistUi();
    if (_direction == kAssistDirectionGuestToEmployee &&
        _selectedTargetPeerId.trim().isEmpty) {
      setState(() {
        _error = isZh ? '请选择要被协助的本人设备' : 'Please select your target device';
      });
      return;
    }
    setState(() {
      _creating = true;
      _error = null;
    });
    try {
      final created = await _svc.createSession(
        direction: _direction,
        targetPeerId: _direction == kAssistDirectionGuestToEmployee
            ? _selectedTargetPeerId
            : '',
        ttlMinutes: _ttlMinutes,
        note: _noteController.text.trim(),
      );
      if (!mounted) return;
      setState(() {
        _creating = false;
        _latestCode = created.code;
        _latestAssistId = created.id;
        _noteController.clear();
      });
      await _refreshSessions(silent: true);
    } on KapiAssistException catch (e) {
      if (!mounted) return;
      setState(() {
        _creating = false;
        _error = e.localizedMessage(isZh: isZh);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _creating = false;
        _error = e.toString();
      });
    }
  }

  Future<void> _revoke(String id) async {
    try {
      await _svc.revokeSession(id);
      if (_latestAssistId == id && mounted) {
        setState(() {
          _latestCode = null;
          _latestAssistId = null;
        });
      }
      await _refreshSessions(silent: true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e is KapiAssistException
            ? e.localizedMessage(isZh: _isZhAssistUi())
            : e.toString();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = KapiDesktopPalette.of(context);
    final isZh = _isZhAssistUi();
    final liveSessions = _sessions.where((s) => s.isLive).toList();

    return Container(
      key: const Key('kapi_employee_external_assist_card'),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.border),
      ),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.support_agent_rounded, size: 17, color: p.accent),
              const SizedBox(width: 7),
              Text(
                isZh ? '外部临时协助' : 'External Temporary Assist',
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: p.textPrimary,
                ),
              ),
              const Spacer(),
              IconButton(
                key: const Key('kapi_assist_refresh_btn'),
                tooltip: isZh ? '刷新协助状态' : 'Refresh',
                visualDensity: VisualDensity.compact,
                iconSize: 16,
                onPressed: _loadingList ? null : () => unawaited(_refreshSessions()),
                icon: Icon(Icons.refresh_rounded, color: p.textSecondary),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            isZh
                ? '生成一次性 8 位协助码发给外部人员，对方输入后临时接入，无需公司账号，可随时一键结束。'
                : 'Generate an 8-char code for external guests. Access expires automatically or on revoke.',
            style: TextStyle(fontSize: 11.5, color: p.textSecondary),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _buildDirectionChip(
                p: p,
                value: kAssistDirectionEmployeeToGuest,
                label: isZh ? '我协助对方' : 'I assist guest',
              ),
              _buildDirectionChip(
                p: p,
                value: kAssistDirectionGuestToEmployee,
                label: isZh ? '对方协助我' : 'Guest assists me',
              ),
              const SizedBox(width: 6),
              for (final ttl in const [30, 60, 120])
                _buildTtlChip(p: p, minutes: ttl, isZh: isZh),
            ],
          ),
          if (_direction == kAssistDirectionGuestToEmployee) ...[
            const SizedBox(height: 10),
            Builder(builder: (context) {
              final targetEntries = _eligibleTargetDevices(isZh);
              final selectedValue = targetEntries
                      .any((e) => e.key == _selectedTargetPeerId)
                  ? _selectedTargetPeerId
                  : null;
              return DropdownButtonFormField<String>(
                key: const Key('kapi_assist_target_device_dropdown'),
                value: selectedValue,
                isExpanded: true,
                hint: Text(
                  isZh ? '暂无可选的本人已绑定设备' : 'No owned device available',
                  style: TextStyle(fontSize: 12, color: p.textMuted),
                ),
                decoration: InputDecoration(
                  isDense: true,
                  labelText: isZh ? '允许外部连接的本人设备' : 'Target Device',
                  labelStyle: TextStyle(fontSize: 12, color: p.textSecondary),
                  filled: true,
                  fillColor: p.subtle,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: BorderSide(color: p.borderStrong),
                  ),
                ),
                items: [
                  for (final entry in targetEntries)
                    DropdownMenuItem(
                      value: entry.key,
                      child: Text(
                        entry.value,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12.5, color: p.textPrimary),
                      ),
                    ),
                ],
                onChanged: targetEntries.isEmpty
                    ? null
                    : (v) {
                        if (v != null) setState(() => _selectedTargetPeerId = v);
                      },
              );
            }),
          ],
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: const Key('kapi_assist_note_input'),
                  controller: _noteController,
                  style: TextStyle(fontSize: 12.5, color: p.textPrimary),
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: isZh ? '备注（可选，如排查打印机）' : 'Note (optional)',
                    hintStyle: TextStyle(fontSize: 12, color: p.textMuted),
                    filled: true,
                    fillColor: p.subtle,
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 9),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: BorderSide(color: p.borderStrong),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(8),
                      borderSide: BorderSide(color: p.borderStrong),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                height: 36,
                child: ElevatedButton.icon(
                  key: const Key('kapi_assist_create_btn'),
                  onPressed: _creating ? null : () => unawaited(_createAssist()),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: p.accent,
                    foregroundColor: Colors.white,
                    elevation: 0,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                  icon: _creating
                      ? const SizedBox(
                          width: 13,
                          height: 13,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : const Icon(Icons.add_rounded, size: 15),
                  label: Text(
                    isZh ? '生成协助码' : 'Generate Code',
                    style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (_latestCode != null && _latestCode!.isNotEmpty) ...[
            const SizedBox(height: 12),
            Container(
              key: const Key('kapi_assist_generated_code_box'),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: p.accentSoft,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: p.accent.withOpacity(0.35)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          isZh
                              ? '一次性协助码（请复制发给外部人员）'
                              : 'One-time Assist Code (copy and share)',
                          style: TextStyle(fontSize: 11, color: p.accentText),
                        ),
                        const SizedBox(height: 2),
                        SelectableText(
                          _latestCode!,
                          key: const Key('kapi_assist_generated_code_text'),
                          style: TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w700,
                            letterSpacing: 1.8,
                            color: p.textPrimary,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                  ),
                  OutlinedButton.icon(
                    key: const Key('kapi_assist_copy_code_btn'),
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: _latestCode!));
                      showToast(isZh ? '已复制协助码' : kapiTranslate('Copied'));
                    },
                    style: OutlinedButton.styleFrom(
                      foregroundColor: p.accentText,
                      backgroundColor: p.surface,
                      side: BorderSide(color: p.accent.withOpacity(0.35)),
                      minimumSize: const Size(0, 32),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(7),
                      ),
                    ),
                    icon: const Icon(Icons.copy_rounded, size: 14),
                    label: Text(
                      isZh ? '复制' : 'Copy',
                      style: const TextStyle(
                          fontSize: 12, fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
              ),
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 10),
            Container(
              key: const Key('kapi_assist_card_error'),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: p.dangerSoft,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: p.dangerBorder),
              ),
              child: Text(
                _error!,
                style: TextStyle(fontSize: 11.5, color: p.danger),
              ),
            ),
          ],
          if (liveSessions.isNotEmpty) ...[
            const SizedBox(height: 12),
            Divider(height: 1, color: p.border),
            const SizedBox(height: 10),
            for (var i = 0; i < liveSessions.length; i++) ...[
              if (i > 0) const SizedBox(height: 8),
              _buildSessionRow(p: p, session: liveSessions[i], isZh: isZh),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildDirectionChip({
    required KapiDesktopPalette p,
    required String value,
    required String label,
  }) {
    final selected = _direction == value;
    return ChoiceChip(
      key: Key('kapi_assist_dir_$value'),
      label: Text(
        label,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: selected ? p.accentText : p.textSecondary,
        ),
      ),
      selected: selected,
      selectedColor: p.accentSoft,
      backgroundColor: p.subtle,
      side: BorderSide(
        color: selected ? p.accent.withOpacity(0.45) : p.border,
      ),
      visualDensity: VisualDensity.compact,
      onSelected: (_) => setState(() => _direction = value),
    );
  }

  Widget _buildTtlChip({
    required KapiDesktopPalette p,
    required int minutes,
    required bool isZh,
  }) {
    final selected = _ttlMinutes == minutes;
    return ChoiceChip(
      key: Key('kapi_assist_ttl_$minutes'),
      label: Text(
        isZh ? '$minutes 分钟' : '${minutes}m',
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w500,
          color: selected ? p.accentText : p.textSecondary,
        ),
      ),
      selected: selected,
      selectedColor: p.accentSoft,
      backgroundColor: p.subtle,
      side: BorderSide(
        color: selected ? p.accent.withOpacity(0.45) : p.border,
      ),
      visualDensity: VisualDensity.compact,
      onSelected: (_) => setState(() => _ttlMinutes = minutes),
    );
  }

  Widget _buildSessionRow({
    required KapiDesktopPalette p,
    required KapiAssistSessionRecord session,
    required bool isZh,
  }) {
    final isActive = session.isActive;
    final dirLabel = session.isGuestToEmployee
        ? (isZh
            ? '对方协助我 → ${session.targetDeviceName.isNotEmpty ? session.targetDeviceName : session.targetPeerId}'
            : 'Guest → ${session.targetDeviceName.isNotEmpty ? session.targetDeviceName : session.targetPeerId}')
        : (isZh ? '我协助对方' : 'I assist guest');
    final guestDesc = session.guestPeerId.isNotEmpty
        ? '${session.guestHostname.isNotEmpty ? session.guestHostname : (isZh ? '外部设备' : 'Guest')} (${session.guestPeerId})'
        : (isZh ? '等待外部输入协助码…' : 'Waiting for guest to redeem…');

    return Container(
      key: Key('kapi_assist_session_row_${session.id}'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: p.subtle,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: p.border),
      ),
      child: Row(
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              color: isActive ? p.green : p.amber,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '$dirLabel · ${isActive ? (isZh ? '已接入' : 'Connected') : (isZh ? '待兑换' : 'Pending')}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: p.textPrimary,
                  ),
                ),
                const SizedBox(height: 1),
                Text(
                  session.note.isNotEmpty ? '$guestDesc · ${session.note}' : guestDesc,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: p.textSecondary),
                ),
              ],
            ),
          ),
          if (session.isEmployeeToGuest &&
              isActive &&
              session.guestPeerId.isNotEmpty) ...[
            const SizedBox(width: 8),
            SizedBox(
              height: 28,
              child: ElevatedButton.icon(
                key: Key('kapi_assist_connect_${session.id}'),
                onPressed: () => widget.onConnectGuest(session.guestPeerId),
                style: ElevatedButton.styleFrom(
                  backgroundColor: p.accent,
                  foregroundColor: Colors.white,
                  elevation: 0,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(7),
                  ),
                ),
                icon: const Icon(Icons.play_arrow_rounded, size: 14),
                label: Text(
                  isZh ? '一键连接' : 'Connect',
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ],
          const SizedBox(width: 6),
          SizedBox(
            height: 28,
            child: OutlinedButton(
              key: Key('kapi_assist_revoke_${session.id}'),
              onPressed: () => unawaited(_revoke(session.id)),
              style: OutlinedButton.styleFrom(
                foregroundColor: p.danger,
                backgroundColor: p.surface,
                side: BorderSide(color: p.dangerBorder),
                padding: const EdgeInsets.symmetric(horizontal: 9),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(7),
                ),
              ),
              child: Text(
                isZh ? '结束协助' : 'End',
                style: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
