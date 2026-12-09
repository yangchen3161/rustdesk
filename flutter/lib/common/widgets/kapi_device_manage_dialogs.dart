import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/models/kapi_device_manage_service.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:url_launcher/url_launcher.dart';

String _deviceDisplayTitle(Peer peer) {
  if (peer.alias.trim().isNotEmpty) return peer.alias.trim();
  if (peer.hostname.trim().isNotEmpty) return peer.hostname.trim();
  if (peer.username.trim().isNotEmpty) return peer.username.trim();
  return formatID(peer.id);
}

String _formatShareExpiry(String rawUtc, {required bool isZh}) {
  if (rawUtc.trim().isEmpty) {
    return isZh ? '永久有效' : 'Never expires';
  }
  final parsed = DateTime.tryParse(rawUtc.trim());
  if (parsed == null) return rawUtc.trim();
  final bj = parsed.toUtc().add(const Duration(hours: 8));
  String two(int n) => n.toString().padLeft(2, '0');
  final formatted =
      '${bj.year}-${two(bj.month)}-${two(bj.day)} ${two(bj.hour)}:${two(bj.minute)}';
  return isZh ? '至 $formatted' : 'Until $formatted';
}

Future<void> showKapiShareDeviceDialog(
  BuildContext context, {
  required Peer peer,
  required bool isZh,
  KapiDeviceManageService? service,
  Future<void> Function(Uri uri)? launchConsoleOverride,
}) async {
  await showDialog<void>(
    context: context,
    builder: (ctx) => KapiShareDeviceDialog(
      peer: peer,
      isZh: isZh,
      service: service ?? const KapiDeviceManageService(),
      launchConsoleOverride: launchConsoleOverride,
    ),
  );
}

class KapiShareDeviceDialog extends StatefulWidget {
  final Peer peer;
  final bool isZh;
  final KapiDeviceManageService service;
  final Future<void> Function(Uri uri)? launchConsoleOverride;

  const KapiShareDeviceDialog({
    super.key,
    required this.peer,
    required this.isZh,
    required this.service,
    this.launchConsoleOverride,
  });

  @override
  State<KapiShareDeviceDialog> createState() => _KapiShareDeviceDialogState();
}

class _KapiShareDeviceDialogState extends State<KapiShareDeviceDialog> {
  final TextEditingController _targetController = TextEditingController();
  Timer? _searchDebounce;
  int _searchSeq = 0;
  int _loadSeq = 0;
  List<KapiDirectoryUser> _suggestions = const [];
  List<KapiOutgoingShare> _shares = const [];
  int _expiryHours = 0;
  bool _loadingShares = true;
  bool _submitting = false;
  bool _unsupportedServer = false;
  String? _error;

  static const _expiryOptions = <(int, String, String)>[
    (0, '永久', 'Never'),
    (24, '24小时', '24h'),
    (168, '7天', '7d'),
    (720, '30天', '30d'),
  ];

  @override
  void initState() {
    super.initState();
    _loadShares();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _targetController.dispose();
    super.dispose();
  }

  Future<void> _loadShares() async {
    final seq = ++_loadSeq;
    setState(() {
      _loadingShares = true;
      _error = null;
    });
    try {
      final list = await widget.service.listOutgoingSharesForPeer(widget.peer.id);
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _shares = list;
        _unsupportedServer = false;
        _loadingShares = false;
      });
    } on KapiDeviceManageException catch (e) {
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _unsupportedServer = e.isUnsupportedServer;
        _error = e.isUnsupportedServer ? null : e.message;
        _loadingShares = false;
      });
    } catch (e) {
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _error = e.toString();
        _loadingShares = false;
      });
    }
  }

  void _onTargetChanged(String value) {
    _searchDebounce?.cancel();
    final seq = ++_searchSeq;
    final q = value.trim();
    if (q.isEmpty || _unsupportedServer) {
      setState(() => _suggestions = const []);
      return;
    }
    _searchDebounce = Timer(const Duration(milliseconds: 220), () async {
      try {
        final found = await widget.service.searchUsers(q);
        if (!mounted ||
            seq != _searchSeq ||
            _targetController.text.trim() != q) {
          return;
        }
        setState(() => _suggestions = found);
      } catch (_) {
        if (!mounted ||
            seq != _searchSeq ||
            _targetController.text.trim() != q) {
          return;
        }
        setState(() => _suggestions = const []);
      }
    });
  }

  Future<void> _submitShare() async {
    final target = _targetController.text.trim();
    if (target.isEmpty || _submitting || _loadingShares) return;
    _searchDebounce?.cancel();
    _searchSeq++;
    setState(() {
      _submitting = true;
      _suggestions = const [];
      _error = null;
    });
    try {
      await widget.service.createShare(
        peerId: widget.peer.id,
        target: target,
        expiryHours: _expiryHours,
      );
      if (!mounted) return;
      _targetController.clear();
      await _loadShares();
    } on KapiDeviceManageException catch (e) {
      if (!mounted) return;
      setState(() {
        _unsupportedServer = e.isUnsupportedServer;
        _error = e.isUnsupportedServer ? null : e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
      });
    } finally {
      if (mounted) {
        setState(() => _submitting = false);
      }
    }
  }

  Future<void> _revokeShare(KapiOutgoingShare share) async {
    if (_submitting || _loadingShares) return;
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await widget.service.revokeShare(share.id);
      if (!mounted) return;
      await _loadShares();
    } on KapiDeviceManageException catch (e) {
      if (!mounted) return;
      setState(() {
        _unsupportedServer = e.isUnsupportedServer;
        _error = e.isUnsupportedServer ? null : e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
      });
    } finally {
      if (mounted) {
        setState(() => _submitting = false);
      }
    }
  }

  Future<void> _openConsole() async {
    try {
      final uri = await widget.service.buildConsoleUri();
      if (widget.launchConsoleOverride != null) {
        await widget.launchConsoleOverride!(uri);
      } else {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = widget.isZh ? '无法打开控制台，请稍后重试' : 'Failed to open console';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final isZh = widget.isZh;
    final theme = Theme.of(context);
    final title = _deviceDisplayTitle(widget.peer);

    return AlertDialog(
      key: const Key('kapi_share_device_dialog'),
      title: Text(
        isZh ? '共享设备 · $title' : 'Share · $title',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
      ),
      content: SizedBox(
        width: 400,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_unsupportedServer) ...[
                Text(
                  isZh
                      ? '当前服务端版本暂未开启客户端内共享管理。'
                      : 'In-app sharing requires the updated backend API.',
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: 12),
                FilledButton.icon(
                  key: const Key('kapi_share_open_console_btn'),
                  onPressed: _openConsole,
                  icon: const Icon(Icons.open_in_new_rounded, size: 16),
                  label: Text(isZh ? '在控制台管理' : 'Open Console'),
                ),
                if (_error != null && _error!.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    _error!,
                    key: const Key('kapi_share_error_text'),
                    style: TextStyle(
                      fontSize: 12,
                      color: theme.colorScheme.error,
                    ),
                  ),
                ],
              ] else ...[
                TextField(
                  key: const Key('kapi_share_target_input'),
                  controller: _targetController,
                  enabled: !_submitting,
                  onChanged: _onTargetChanged,
                  onSubmitted: (_) => _submitShare(),
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: isZh
                        ? '输入同事用户名或邮箱'
                        : 'Colleague username or email',
                    prefixIcon: const Icon(Icons.person_search_rounded, size: 18),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                ),
                if (_suggestions.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Container(
                    constraints: const BoxConstraints(maxHeight: 150),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: theme.dividerColor.withOpacity(0.35),
                      ),
                    ),
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: _suggestions.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (ctx, i) {
                        final user = _suggestions[i];
                        return ListTile(
                          key: Key('kapi_share_user_option_${user.username}'),
                          dense: true,
                          visualDensity: VisualDensity.compact,
                          title: Text(
                            user.displayLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 13),
                          ),
                          subtitle: user.email.isNotEmpty
                              ? Text(
                                  user.email,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 11.5),
                                )
                              : null,
                          onTap: () {
                            _searchDebounce?.cancel();
                            _searchSeq++;
                            _targetController.value = TextEditingValue(
                              text: user.targetValue,
                              selection: TextSelection.collapsed(
                                offset: user.targetValue.length,
                              ),
                            );
                            setState(() => _suggestions = const []);
                          },
                        );
                      },
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final opt in _expiryOptions)
                      ChoiceChip(
                        key: Key('kapi_share_expiry_${opt.$1}'),
                        label: Text(
                          isZh ? opt.$2 : opt.$3,
                          style: const TextStyle(fontSize: 12),
                        ),
                        selected: _expiryHours == opt.$1,
                        onSelected: _submitting
                            ? null
                            : (_) => setState(() => _expiryHours = opt.$1),
                        visualDensity: VisualDensity.compact,
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton(
                    key: const Key('kapi_share_submit_btn'),
                    onPressed:
                        (_submitting || _loadingShares) ? null : _submitShare,
                    child: Text(isZh ? '共享免密访问' : 'Share Access'),
                  ),
                ),
                if (_error != null && _error!.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    _error!,
                    key: const Key('kapi_share_error_text'),
                    style: TextStyle(
                      fontSize: 12,
                      color: theme.colorScheme.error,
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                const Divider(height: 1),
                const SizedBox(height: 10),
                Text(
                  isZh ? '已共享给' : 'Shared with',
                  style: theme.textTheme.labelMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                if (_loadingShares)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 14),
                    child: Center(
                      child: SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    ),
                  )
                else if (_shares.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    child: Text(
                      isZh ? '暂未共享给任何人' : 'Not shared with anyone',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurface.withOpacity(0.55),
                      ),
                    ),
                  )
                else
                  ..._shares.map(
                    (s) => Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  s.recipientLabel,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                                Text(
                                  _formatShareExpiry(s.expiresAt, isZh: isZh),
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: theme.colorScheme.onSurface
                                        .withOpacity(0.55),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          TextButton(
                            key: Key('kapi_share_revoke_${s.id}'),
                            onPressed: (_submitting || _loadingShares)
                                ? null
                                : () => _revokeShare(s),
                            style: TextButton.styleFrom(
                              foregroundColor: theme.colorScheme.error,
                              visualDensity: VisualDensity.compact,
                            ),
                            child: Text(isZh ? '撤销' : 'Revoke'),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(isZh ? '关闭' : 'Close'),
        ),
      ],
    );
  }
}

Future<bool> showKapiUnbindDeviceDialog(
  BuildContext context, {
  required Peer peer,
  required bool isSelf,
  required bool isZh,
  KapiDeviceManageService? service,
  Future<void> Function()? onUnbound,
  Future<void> Function(Uri uri)? launchConsoleOverride,
}) async {
  final svc = service ?? const KapiDeviceManageService();
  final title = _deviceDisplayTitle(peer);
  var busy = false;
  var unsupported = false;
  String? error;

  final result = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) {
        final theme = Theme.of(ctx);
        return PopScope(
          canPop: !busy,
          child: AlertDialog(
            key: const Key('kapi_unbind_confirm_dialog'),
            title: Text(
              isZh ? '解绑设备 · $title' : 'Unbind · $title',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  unsupported
                      ? (isZh
                          ? '当前服务端版本暂未开启客户端内解绑。'
                          : 'In-app unbinding requires the updated backend API.')
                      : (isSelf
                          ? (isZh
                              ? '解绑本机后将停止同账号免密直连，并撤销本机的全部共享授权。'
                              : 'Unbinding this device disables same-account passwordless access and revokes all shares.')
                          : (isZh
                              ? '解绑后将停止该设备的同账号免密直连，并撤销其全部共享授权。'
                              : 'Unbinding disables passwordless access and revokes all shares for this device.')),
                  style: const TextStyle(fontSize: 13.5),
                ),
                if (error != null && error!.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    error!,
                    key: const Key('kapi_unbind_error_text'),
                    style: TextStyle(
                      fontSize: 12,
                      color: theme.colorScheme.error,
                    ),
                  ),
                ],
              ],
            ),
            actions: [
              TextButton(
                onPressed: busy ? null : () => Navigator.of(ctx).pop(false),
                child: Text(isZh ? '取消' : 'Cancel'),
              ),
              if (unsupported)
                FilledButton(
                  key: const Key('kapi_unbind_open_console_btn'),
                  onPressed: () async {
                    try {
                      final uri = await svc.buildConsoleUri();
                      if (launchConsoleOverride != null) {
                        await launchConsoleOverride(uri);
                      } else {
                        await launchUrl(uri,
                            mode: LaunchMode.externalApplication);
                      }
                    } catch (_) {
                      if (!ctx.mounted) return;
                      setState(() {
                        error = isZh
                            ? '无法打开控制台，请稍后重试'
                            : 'Failed to open console';
                      });
                    }
                  },
                  child: Text(isZh ? '在控制台管理' : 'Open Console'),
                )
              else
                FilledButton(
                  key: const Key('kapi_unbind_confirm_btn'),
                  style: FilledButton.styleFrom(
                    backgroundColor: theme.colorScheme.error,
                    foregroundColor: theme.colorScheme.onError,
                  ),
                  onPressed: busy
                      ? null
                      : () async {
                          setState(() {
                            busy = true;
                            error = null;
                          });
                          try {
                            await svc.unbindDevice(peer.id);
                          } on KapiDeviceManageException catch (e) {
                            if (!ctx.mounted) return;
                            setState(() {
                              unsupported = e.isUnsupportedServer;
                              error = e.isUnsupportedServer ? null : e.message;
                              busy = false;
                            });
                            return;
                          } catch (e) {
                            if (!ctx.mounted) return;
                            setState(() {
                              error = e.toString();
                              busy = false;
                            });
                            return;
                          }
                          // Server unbind has already succeeded; refresh local
                          // caches best-effort without misreporting failure.
                          if (onUnbound != null) {
                            try {
                              await onUnbound();
                            } catch (_) {}
                          }
                          if (ctx.mounted) {
                            Navigator.of(ctx).pop(true);
                          }
                        },
                  child: Text(
                    busy
                        ? (isZh ? '解绑中…' : 'Unbinding…')
                        : (isZh ? '确认解绑' : 'Unbind'),
                  ),
                ),
            ],
          ),
        );
      },
    ),
  );
  return result == true;
}
