import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

/// Share string prefix for LumeDesk peer list export/import.
const String kLumePeersSharePrefix = 'LDPEERS:';

/// Normalized peer record used for clipboard export/import and local fallback
/// storage before a newly imported peer has been connected for the first time.
///
/// Intentionally excludes any saved passwords for security.
class TransferPeer {
  final String id;
  final String alias;
  final String username;
  final String hostname;
  final String platform;
  final bool fav;

  const TransferPeer({
    required this.id,
    this.alias = '',
    this.username = '',
    this.hostname = '',
    this.platform = '',
    this.fav = false,
  });

  TransferPeer copyWith({
    String? id,
    String? alias,
    String? username,
    String? hostname,
    String? platform,
    bool? fav,
  }) {
    return TransferPeer(
      id: id ?? this.id,
      alias: alias ?? this.alias,
      username: username ?? this.username,
      hostname: hostname ?? this.hostname,
      platform: platform ?? this.platform,
      fav: fav ?? this.fav,
    );
  }

  Map<String, dynamic> toCompactJson() {
    return <String, dynamic>{
      'id': id,
      if (alias.isNotEmpty) 'a': alias,
      if (username.isNotEmpty) 'u': username,
      if (hostname.isNotEmpty) 'h': hostname,
      if (platform.isNotEmpty) 'p': platform,
      if (fav) 'f': 1,
    };
  }

  static TransferPeer? fromCompactJson(Map<String, dynamic> json) {
    final rawId = normalizePeerId((json['id'] ?? '').toString());
    if (rawId.isEmpty) return null;
    final favRaw = json['f'];
    final fav = favRaw == true || favRaw == 1 || favRaw == '1';
    return TransferPeer(
      id: rawId,
      alias: (json['a'] ?? json['alias'] ?? '').toString().trim(),
      username: (json['u'] ?? json['username'] ?? '').toString().trim(),
      hostname: (json['h'] ?? json['hostname'] ?? '').toString().trim(),
      platform: (json['p'] ?? json['platform'] ?? '').toString().trim(),
      fav: fav,
    );
  }

  Peer toPeer({bool online = false}) {
    final peer = Peer(
      id: id,
      hash: '',
      password: '',
      username: username,
      hostname: hostname,
      platform: platform,
      alias: alias,
      tags: [],
      forceAlwaysRelay: false,
      rdpPort: '',
      rdpUsername: '',
      loginName: '',
      device_group_name: '',
      note: '',
    );
    peer.online = online;
    return peer;
  }
}

/// Normalizes a peer ID by stripping whitespace and filtering placeholders.
String normalizePeerId(String raw) {
  final cleaned = raw.replaceAll(RegExp(r'\s+'), '').trim();
  if (cleaned.isEmpty || cleaned == '...' || cleaned == '-') {
    return '';
  }
  return cleaned;
}

/// Encodes a list of [TransferPeer] into a single-line clipboard share string
/// (`LDPEERS:<base64>`). Passwords are never included.
String encodePeerTransferList(List<TransferPeer> peers) {
  final payload = <String, dynamic>{
    'v': 1,
    'peers': [
      for (final p in peers)
        if (normalizePeerId(p.id).isNotEmpty)
          p.copyWith(id: normalizePeerId(p.id)).toCompactJson(),
    ],
  };
  final encoded = base64Encode(utf8.encode(jsonEncode(payload)));
  return '$kLumePeersSharePrefix$encoded';
}

/// Decodes a `LDPEERS:<base64>` clipboard share string.
/// Returns `null` if the string is not a valid LumeDesk peer export string.
List<TransferPeer>? decodePeerTransferList(String raw) {
  final trimmed = raw.trim();
  if (!trimmed.startsWith(kLumePeersSharePrefix)) {
    return null;
  }
  final body = trimmed
      .substring(kLumePeersSharePrefix.length)
      .replaceAll(RegExp(r'\s+'), '');
  if (body.isEmpty) {
    return null;
  }
  try {
    final normalized = base64.normalize(
      body.replaceAll('-', '+').replaceAll('_', '/'),
    );
    final decoded = utf8.decode(base64Decode(normalized));
    final parsed = jsonDecode(decoded);
    if (parsed is! Map<String, dynamic>) {
      return null;
    }
    final rawPeers = parsed['peers'];
    if (rawPeers is! List) {
      return null;
    }
    final result = <TransferPeer>[];
    for (final item in rawPeers) {
      if (item is Map) {
        final map = item.map((k, v) => MapEntry(k.toString(), v));
        final peer = TransferPeer.fromCompactJson(map);
        if (peer != null) {
          result.add(peer);
        }
      }
    }
    return result;
  } catch (_) {
    return null;
  }
}

/// Builds the full deduplicated export list from favorites, recent peers,
/// locally imported peers, and optionally appends the current device's own ID.
List<TransferPeer> buildExportPeerList({
  required List<Peer> favPeers,
  required List<Peer> recentPeers,
  List<TransferPeer> importedPeers = const [],
  TransferPeer? selfDevice,
  Iterable<Peer> accountPeers = const [],
  Set<String> favoriteIds = const {},
}) {
  final importedById = <String, TransferPeer>{
    for (final p in importedPeers)
      if (normalizePeerId(p.id).isNotEmpty) normalizePeerId(p.id): p,
  };
  final recentById = <String, Peer>{
    for (final p in recentPeers)
      if (normalizePeerId(p.id).isNotEmpty) normalizePeerId(p.id): p,
  };

  final seen = <String>{};
  final result = <TransferPeer>[];

  TransferPeer fromLivePeer(Peer p, {required bool fav}) {
    final id = normalizePeerId(p.id);
    final fallback = importedById[id];
    return TransferPeer(
      id: id,
      alias: p.alias.trim().isNotEmpty
          ? p.alias.trim()
          : (fallback?.alias ?? ''),
      username: p.username.trim().isNotEmpty
          ? p.username.trim()
          : (fallback?.username ?? ''),
      hostname: p.hostname.trim().isNotEmpty
          ? p.hostname.trim()
          : (fallback?.hostname ?? ''),
      platform: p.platform.trim().isNotEmpty
          ? p.platform.trim()
          : (fallback?.platform ?? ''),
      fav: fav,
    );
  }

  for (final p in favPeers) {
    final id = normalizePeerId(p.id);
    if (id.isEmpty || !seen.add(id)) continue;
    result.add(fromLivePeer(p, fav: true));
  }

  for (final p in importedPeers) {
    final id = normalizePeerId(p.id);
    if (!p.fav || id.isEmpty || !seen.add(id)) continue;
    final liveRecent = recentById[id];
    if (liveRecent != null) {
      result.add(fromLivePeer(liveRecent, fav: true));
    } else {
      result.add(p.copyWith(id: id, fav: true));
    }
  }

  for (final p in accountPeers) {
    final id = normalizePeerId(p.id);
    if (!favoriteIds.contains(id) || id.isEmpty || !seen.add(id)) continue;
    final recent = recentById[id];
    final imported = importedById[id];
    if (recent == null && imported != null) {
      result.add(imported.copyWith(id: id, fav: true));
    } else {
      result.add(fromLivePeer(recent ?? p, fav: true));
    }
  }

  for (final p in recentPeers) {
    final id = normalizePeerId(p.id);
    if (id.isEmpty || !seen.add(id)) continue;
    result.add(fromLivePeer(p, fav: false));
  }

  for (final p in importedPeers) {
    final id = normalizePeerId(p.id);
    if (id.isEmpty || !seen.add(id)) continue;
    result.add(p.copyWith(id: id, fav: false));
  }

  if (selfDevice != null) {
    final selfId = normalizePeerId(selfDevice.id);
    if (selfId.isNotEmpty && seen.add(selfId)) {
      result.add(selfDevice.copyWith(id: selfId, fav: false));
    }
  }

  return result;
}

class PeerExportSummary {
  final int totalCount;
  final int favCount;
  final String? includedSelfId;

  const PeerExportSummary({
    required this.totalCount,
    required this.favCount,
    this.includedSelfId,
  });
}

class PeerImportItemPlan {
  final TransferPeer peer;
  final bool isNew;
  final bool willFillAlias;
  final bool willAddFav;
  final String existingAlias;

  const PeerImportItemPlan({
    required this.peer,
    required this.isNew,
    required this.willFillAlias,
    required this.willAddFav,
    required this.existingAlias,
  });

  String get displayTitle {
    if (!isNew && existingAlias.isNotEmpty) {
      return existingAlias;
    }
    if (peer.alias.isNotEmpty) {
      return peer.alias;
    }
    return peer.id;
  }
}

class PeerImportPlan {
  final List<PeerImportItemPlan> items;
  final int skippedSelfCount;

  const PeerImportPlan({
    required this.items,
    required this.skippedSelfCount,
  });

  int get newCount => items.where((e) => e.isNew).length;
  int get existingCount => items.where((e) => !e.isNew).length;
  int get favMergedCount => items.where((e) => e.willAddFav).length;
  bool get isEmpty => items.isEmpty;
}

/// Computes an incremental merge import plan:
/// - Automatically drops any entry matching [selfId].
/// - Deduplicates repeated IDs within [incoming].
/// - New devices are added directly.
/// - Existing devices NEVER have an existing non-empty alias overwritten
///   (only fills alias when the existing alias is empty).
/// - If an incoming entry is marked favorite, marks it to be favorited too.
PeerImportPlan buildPeerImportPlan({
  required List<TransferPeer> incoming,
  required List<Peer> existingPeers,
  required Set<String> existingFavIds,
  required String selfId,
}) {
  final normSelf = normalizePeerId(selfId);
  final existingById = <String, Peer>{
    for (final p in existingPeers)
      if (normalizePeerId(p.id).isNotEmpty) normalizePeerId(p.id): p,
  };
  final normFavIds = <String>{
    for (final id in existingFavIds)
      if (normalizePeerId(id).isNotEmpty) normalizePeerId(id),
  };

  var skippedSelfCount = 0;
  final mergedIncoming = <String, TransferPeer>{};
  final order = <String>[];

  for (final raw in incoming) {
    final id = normalizePeerId(raw.id);
    if (id.isEmpty) continue;
    if (normSelf.isNotEmpty && id == normSelf) {
      skippedSelfCount++;
      continue;
    }
    final cleaned = raw.copyWith(id: id);
    final prev = mergedIncoming[id];
    if (prev == null) {
      mergedIncoming[id] = cleaned;
      order.add(id);
    } else {
      mergedIncoming[id] = prev.copyWith(
        alias: prev.alias.isNotEmpty ? prev.alias : cleaned.alias,
        username: prev.username.isNotEmpty ? prev.username : cleaned.username,
        hostname: prev.hostname.isNotEmpty ? prev.hostname : cleaned.hostname,
        platform: prev.platform.isNotEmpty ? prev.platform : cleaned.platform,
        fav: prev.fav || cleaned.fav,
      );
    }
  }

  final items = <PeerImportItemPlan>[];
  for (final id in order) {
    final entry = mergedIncoming[id]!;
    final existing = existingById[id];
    if (existing == null) {
      items.add(PeerImportItemPlan(
        peer: entry,
        isNew: true,
        willFillAlias: entry.alias.isNotEmpty,
        willAddFav: entry.fav && !normFavIds.contains(id),
        existingAlias: '',
      ));
    } else {
      final existingAlias = existing.alias.trim();
      final willFillAlias = existingAlias.isEmpty && entry.alias.isNotEmpty;
      final willAddFav = entry.fav && !normFavIds.contains(id);
      items.add(PeerImportItemPlan(
        peer: entry,
        isNew: false,
        willFillAlias: willFillAlias,
        willAddFav: willAddFav,
        existingAlias: existingAlias,
      ));
    }
  }

  return PeerImportPlan(
    items: items,
    skippedSelfCount: skippedSelfCount,
  );
}

/// Global revision notifier fired whenever [MobileImportedPeersStore] updates,
/// so the mobile Home list refreshes immediately.
final ValueNotifier<int> mobileImportedPeersRevision = ValueNotifier<int>(0);

/// Persistent Dart-side store for imported peers (saved in local Flutter
/// options) so imported devices appear immediately before first connection
/// without being pruned by Rust's `PeerConfig::batch_peers` empty-platform check.
class MobileImportedPeersStore {
  static List<TransferPeer> load() {
    try {
      final raw = bind.getLocalFlutterOption(k: kOptionMobileImportedPeers);
      if (raw.trim().isEmpty) return const [];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final list = <TransferPeer>[];
      for (final item in decoded) {
        if (item is Map) {
          final peer = TransferPeer.fromCompactJson(
            item.map((k, v) => MapEntry(k.toString(), v)),
          );
          if (peer != null) list.add(peer);
        }
      }
      return list;
    } catch (_) {
      return const [];
    }
  }

  static Future<void> save(List<TransferPeer> peers) async {
    final encoded = jsonEncode([for (final p in peers) p.toCompactJson()]);
    await bind.setLocalFlutterOption(
      k: kOptionMobileImportedPeers,
      v: encoded,
    );
    mobileImportedPeersRevision.value++;
  }

  static Future<void> applyImportPlan(PeerImportPlan plan) async {
    if (plan.isEmpty) return;
    final current = load();
    final byId = <String, TransferPeer>{
      for (final p in current) p.id: p,
    };
    final order = <String>[for (final p in current) p.id];

    final favs = (await bind.mainGetFav()).toList();
    var favsChanged = false;

    for (final item in plan.items) {
      final p = item.peer;
      if (item.isNew) {
        if (!byId.containsKey(p.id)) {
          order.add(p.id);
        }
        byId[p.id] = p;
      } else {
        final existingImported = byId[p.id];
        if (existingImported != null) {
          byId[p.id] = existingImported.copyWith(
            alias: item.willFillAlias ? p.alias : existingImported.alias,
            username: existingImported.username.isNotEmpty
                ? existingImported.username
                : p.username,
            hostname: existingImported.hostname.isNotEmpty
                ? existingImported.hostname
                : p.hostname,
            platform: existingImported.platform.isNotEmpty
                ? existingImported.platform
                : p.platform,
            fav: existingImported.fav || p.fav,
          );
        }
        if (item.willFillAlias && await bind.mainPeerExists(id: p.id)) {
          await bind.mainSetPeerAlias(id: p.id, alias: p.alias);
        }
      }

      if (item.willAddFav && !favs.contains(p.id)) {
        favs.add(p.id);
        favsChanged = true;
      }
    }

    if (favsChanged) {
      await bind.mainStoreFav(favs: favs);
    }

    await save([
      for (final id in order)
        if (byId.containsKey(id)) byId[id]!,
    ]);

    bind.mainLoadFavPeers();
    bind.mainLoadRecentPeers();
  }

  static Future<void> setFav(String peerId, bool fav) async {
    final id = normalizePeerId(peerId);
    if (id.isEmpty) return;
    final current = load();
    var changed = false;
    final updated = [
      for (final p in current)
        if (p.id == id)
          () {
            if (p.fav != fav) changed = true;
            return p.copyWith(fav: fav);
          }()
        else
          p,
    ];
    if (changed) {
      await save(updated);
    }
  }

  static Future<void> updateAlias(String peerId, String alias) async {
    final id = normalizePeerId(peerId);
    if (id.isEmpty) return;
    final current = load();
    var changed = false;
    final updated = [
      for (final p in current)
        if (p.id == id)
          () {
            changed = true;
            return p.copyWith(alias: alias.trim());
          }()
        else
          p,
    ];
    if (changed) {
      await save(updated);
    }
  }

  static Future<void> remove(String peerId) async {
    final id = normalizePeerId(peerId);
    if (id.isEmpty) return;
    final current = load();
    final updated = current.where((p) => p.id != id).toList();
    if (updated.length != current.length) {
      await save(updated);
    }
  }
}
