import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/common/widgets/peers_view.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/kapi_account_trust.dart';
import 'package:flutter_hbb/models/kapi_active_session_service.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:get/get.dart';
import 'package:bot_toast/bot_toast.dart';

import '../utils/http_service.dart' as http;
import '../utils/multi_window_manager.dart';
import '../common.dart';
import 'user_model.dart' show isCurrentUserToken;

final syncAbOption = 'sync-ab-with-recent-sessions';
bool shouldSyncAb() {
  return bind.mainGetLocalOption(key: syncAbOption) == 'Y';
}

final sortAbTagsOption = 'sync-ab-tags';
bool shouldSortTags() {
  return bind.mainGetLocalOption(key: sortAbTagsOption) == 'Y';
}

final filterAbTagOption = 'filter-ab-by-intersection';
bool filterAbTagByIntersection() {
  return bind.mainGetLocalOption(key: filterAbTagOption) == 'Y';
}

const _personalAddressBookName = "My address book";
const _legacyAddressBookName = "Legacy address book";

const kUntagged = "Untagged";

enum ForcePullAb {
  listAndCurrent,
  current,
}

class AbModel {
  final addressbooks = Map<String, BaseAb>.fromEntries([]).obs;
  final RxString _currentName = ''.obs;
  RxString get currentName => _currentName;
  final _dummyAb = DummyAb();
  BaseAb get current => addressbooks[_currentName.value] ?? _dummyAb;

  RxList<Peer> get currentAbPeers => current.peers;
  RxList<String> get currentAbTags => current.tags;
  RxList<String> get selectedTags => current.selectedTags;

  RxBool get currentAbLoading => current.abLoading;
  bool get currentAbEmpty => current.peers.isEmpty && current.tags.isEmpty;
  final _listPullError = ''.obs;
  RxString get abPullError =>
      _listPullError.value.isNotEmpty ? _listPullError : current.pullError;
  RxString get currentAbPushError => current.pushError;
  String? _personalAbGuid;
  RxBool legacyMode = false.obs;

  // Only handles peers add/remove
  final Map<String, VoidCallback> _peerIdUpdateListeners = {};

  final sortTags = shouldSortTags().obs;
  final filterByIntersection = filterAbTagByIntersection().obs;

  var _syncAllFromRecent = true;
  var _syncFromRecentLock = false;
  var _timerCounter = 0;
  String? _cacheLoadToken;
  String? _loadedCacheToken;

  bool get hasLoadedCacheForCurrentSession {
    final token = _loadedCacheToken;
    return token != null &&
        isCurrentUserToken(token) &&
        addressbooks.isNotEmpty;
  }
  // Personal peers can be loaded before the shared profile list is complete.
  String _booksSessionKey = '';
  String _listSessionKey = '';
  String _migratedPreLoginSessionKey = '';
  Future<void>? _pendingPreLoginMigration;
  final RxList<Peer> pendingPreLoginSyncPeers = <Peer>[].obs;
  final RxBool syncingPreLoginPeers = false.obs;
  bool get listInitialized => _listSessionKey.isNotEmpty &&
      _listSessionKey == gFFI.userModel.sessionKey;
  var _maxPeerOneAb = 0;

  late final Peers peersModel;

  WeakReference<FFI> parent;

  AbModel(this.parent) {
    addressbooks.clear();
    peersModel = Peers(
        name: PeersModelName.addressBook,
        getInitPeers: () => currentAbPeers,
        loadEvent: LoadEvent.addressBook);
    if (desktopType == DesktopType.main) {
      Timer.periodic(Duration(milliseconds: 500), (timer) async {
        if (_timerCounter++ % 6 == 0) {
          if (!gFFI.userModel.isLogin) return;
          if (!listInitialized) return;
          if (!current.initialized || !current.canWrite()) return;
          _syncFromRecent();
        }
      });
    }
  }

  Future<void> reset() async {
    print("reset ab model");
    peersModel.peers.clear();
    addressbooks.clear();
    _currentName.value = '';
    _listPullError.value = '';
    _booksSessionKey = '';
    _listSessionKey = '';
    _loadedCacheToken = null;
    _migratedPreLoginSessionKey = '';
    pendingPreLoginSyncPeers.clear();
    syncingPreLoginPeers.value = false;
    await bind.mainClearAb();
  }

  void clearPullErrors() {
    _listPullError.value = '';
    current.pullError.value = '';
  }

  Future<Set<String>>? _pendingPull;
  ForcePullAb? _pendingForce;

  Future<void> pullAllBooksForCurrentSession(
      {required bool force, required bool quiet}) async {
    final startToken = bind.mainGetLocalOption(key: 'access_token');
    if (startToken.isEmpty || bind.isDisableAb()) return;
    final pulled = await pullAb(
        force: force ? ForcePullAb.listAndCurrent : null, quiet: quiet);
    if (!isCurrentUserToken(startToken) || !listInitialized) return;
    // If the forced list refresh hit a transient 503/network error, keep cached
    // personal/shared books intact instead of cascading pull errors across all books.
    if (force && _listPullError.value.isNotEmpty && pulled.isEmpty) return;
    var personalRefreshed = false;
    for (final book in addressbooks.values.toList()) {
      if (bind.isDisableAb()) return;
      if (!pulled.contains(book.name()) && (force || !book.initialized)) {
        final refreshed = await book.pullAb(quiet: quiet);
        if (!isCurrentUserToken(startToken) || bind.isDisableAb()) return;
        if (book.isPersonal() && refreshed) personalRefreshed = true;
      }
    }
    if (personalRefreshed) {
      await _migratePreLoginPeersIfNeeded(startToken, gFFI.userModel.sessionKey);
      await _saveCache();
    }
  }

// #region ab
  /// Pulls address book data and returns the names of books fetched by this call.
  ///
  /// If `force` is `ForcePullAb.listAndCurrent`, the function will pull the list of address books, current address book, and try initialize personal address book.
  /// If `force` is `ForcePullAb.current`, the function will only pull the current address book.
  /// If `quiet` is true, the function will not display any notifications or errors.
  Future<Set<String>> pullAb(
      {required ForcePullAb? force, required bool quiet}) async {
    final token = bind.mainGetLocalOption(key: 'access_token');
    if (token.isEmpty ||
        bind.isDisableAb() ||
        !gFFI.userModel.isLogin ||
        gFFI.userModel.networkError.isNotEmpty) return {};
    while (_pendingPull != null) {
      final pendingForce = _pendingForce;
      final pulled = await _pendingPull!;
      if (!isCurrentUserToken(token)) return {};
      if (listInitialized &&
          (force == null ||
              pendingForce == ForcePullAb.listAndCurrent ||
              force == pendingForce)) return pulled;
    }
    if (force == null && listInitialized && current.initialized) return {};
    if (!quiet) clearPullErrors();
    try {
      _pendingForce = force;
      _pendingPull = _pullAb(force: force, quiet: quiet);
      final pulled = await _pendingPull!;
      if (isCurrentUserToken(token)) _refreshTab();
      return pulled;
    } finally {
      _pendingPull = null;
    }
  }

  Future<Set<String>> _pullAb(
      {required ForcePullAb? force, required bool quiet}) async {
    final startToken = bind.mainGetLocalOption(key: 'access_token');
    final pulled = <String>{};
    final sessionKey = gFFI.userModel.sessionKeyForToken(startToken);
    if (sessionKey.isEmpty) return pulled;
    debugPrint("pullAb, force: $force, quiet: $quiet");
    if (!listInitialized || force == ForcePullAb.listAndCurrent) {
      try {
        final sessionChanged = _booksSessionKey.isNotEmpty
            ? _booksSessionKey != sessionKey
            : _cacheLoadToken != null && _cacheLoadToken != startToken;
        _booksSessionKey = sessionKey;
        if (sessionChanged) {
          peersModel.peers.clear();
          addressbooks.clear();
          _currentName.value = '';
          _listSessionKey = '';
          _loadedCacheToken = null;
          _migratedPreLoginSessionKey = '';
          pendingPreLoginSyncPeers.clear();
          _callbackPeerUpdate();
        }
        // Read personal guid every time to avoid upgrading the server without closing the main window
        _personalAbGuid = null;
        // `true`: continue init. `false`: stop, error already recorded.
        if (!await _getPersonalAbGuid(startToken, quiet: quiet) ||
            gFFI.userModel.sessionKey != sessionKey) {
          return pulled;
        }
        legacyMode.value = _personalAbGuid == null;
        if (!legacyMode.value && _maxPeerOneAb == 0) {
          await _getAbSettings(startToken, quiet: quiet);
          if (gFFI.userModel.sessionKey != sessionKey) return pulled;
        }
        var listComplete = true;
        if (_personalAbGuid != null) {
          debugPrint("pull ab list");
          List<AbProfile> abProfiles = List.empty(growable: true);
          abProfiles.add(AbProfile(_personalAbGuid!, _personalAddressBookName,
              gFFI.userModel.userName.value, null, ShareRule.read.value, null));
          // get all address book name
          final sharedProfilesOk =
              await _getSharedAbProfiles(abProfiles, startToken, quiet: quiet);
          if (gFFI.userModel.sessionKey != sessionKey) return pulled;
          listComplete = sharedProfilesOk;
          if (sharedProfilesOk) {
            addressbooks.removeWhere((key, value) =>
                abProfiles.firstWhereOrNull((e) => e.name == key) == null);
          }
          for (final p in sharedProfilesOk ? abProfiles : abProfiles.take(1)) {
            if (addressbooks.containsKey(p.name)) {
              addressbooks[p.name]?.setSharedProfile(p);
            } else {
              addressbooks[p.name] =
                  Ab(p, p.guid == _personalAbGuid, owner: this);
            }
          }
        } else {
          // only legacy address book
          addressbooks
              .removeWhere((key, value) => key != _legacyAddressBookName);
          if (!addressbooks.containsKey(_legacyAddressBookName)) {
            addressbooks[_legacyAddressBookName] = LegacyAb();
          }
        }
        // set current address book name
        if (!listInitialized) {
          if (listComplete) _listSessionKey = sessionKey;
          trySetCurrentToLast();
        }
        if (!addressbooks.containsKey(_currentName.value)) {
          setCurrentName(
              legacyMode.value
                  ? _legacyAddressBookName
                  : _personalAddressBookName,
              quiet: quiet);
        }
        // pull current address book
        pulled.add(current.name());
        await current.pullAb(quiet: quiet);
        if (gFFI.userModel.sessionKey != sessionKey) return pulled;
        // try initialize personal address book
        if (!current.isPersonal()) {
          final personalAb = addressbooks[_personalAddressBookName];
          if (personalAb != null && !personalAb.initialized) {
            pulled.add(personalAb.name());
            await personalAb.pullAb(quiet: quiet);
          }
        }
      } catch (e) {
        if (gFFI.userModel.sessionKey != sessionKey) return pulled;
        debugPrint("pull ab list error: $e");
        _setListPullError(e, quiet: quiet);
      }
    } else if (listInitialized &&
        (!current.initialized || force == ForcePullAb.current)) {
      try {
        pulled.add(current.name());
        await current.pullAb(quiet: quiet);
        if (gFFI.userModel.sessionKey != sessionKey) return pulled;
      } catch (e) {
        if (gFFI.userModel.sessionKey != sessionKey) return pulled;
        debugPrint("pull current Ab error: $e");
      }
    }
    if (gFFI.userModel.sessionKey != sessionKey) return pulled;
    final personalAb = addressbooks[_personalAddressBookName] ??
        addressbooks[_legacyAddressBookName];
    if (personalAb != null && personalAb.initialized) {
      await _migratePreLoginPeersIfNeeded(startToken, sessionKey);
      if (gFFI.userModel.sessionKey != sessionKey) return pulled;
    }
    _callbackPeerUpdate();
    if (listInitialized && current.initialized) {
      await _saveCache();
    }
    return pulled;
  }

  void _setListPullError(Object err, {required bool quiet, int? statusCode}) {
    if (!quiet) {
      _listPullError.value =
          '${translate('pull_ab_failed_tip')}: ${translate(err.toString())}';
    }
    if (statusCode == 401) {
      gFFI.userModel.reset(resetOther: true);
    }
  }

  Future<bool> _getAbSettings(String startToken, {required bool quiet}) async {
    int? statusCode;
    try {
      final api = "${await bind.mainGetApiServer()}/api/ab/settings";
      if (!isCurrentUserToken(startToken)) return false;
      var headers = getHttpHeaders();
      headers['Content-Type'] = "application/json";
      _setEmptyBody(headers);
      final resp = await http.post(Uri.parse(api), headers: headers);
      if (!isCurrentUserToken(startToken)) return false;
      statusCode = resp.statusCode;
      if (statusCode == 404) {
        debugPrint("HTTP 404, api server doesn't support shared address book");
        return false;
      }
      Map<String, dynamic> json =
          _jsonDecodeRespMap(decode_http_response(resp), resp.statusCode);
      if (json.containsKey('error')) {
        throw json['error'];
      }
      if (statusCode != 200) {
        throw 'HTTP $statusCode';
      }
      _maxPeerOneAb = json['max_peer_one_ab'] ?? 0;
      return true;
    } catch (err) {
      if (!isCurrentUserToken(startToken)) return false;
      debugPrint('get ab settings err: ${err.toString()}');
      _setListPullError(err, quiet: quiet, statusCode: statusCode);
    }
    return false;
  }

  /// Loads `/api/ab/personal`.
  /// Returns `true` to continue init, `false` to stop after a real error.
  Future<bool> _getPersonalAbGuid(String startToken, {required bool quiet}) async {
    int? statusCode;
    try {
      final api = "${await bind.mainGetApiServer()}/api/ab/personal";
      if (!isCurrentUserToken(startToken)) return false;
      var headers = getHttpHeaders();
      headers['Content-Type'] = "application/json";
      _setEmptyBody(headers);
      final resp = await http.post(Uri.parse(api), headers: headers);
      if (!isCurrentUserToken(startToken)) return false;
      statusCode = resp.statusCode;
      if (statusCode == 404) {
        debugPrint("HTTP 404, current api server is legacy mode");
        // Old server: keep `_personalAbGuid` null and continue in legacy mode.
        return true;
      }
      Map<String, dynamic> json =
          _jsonDecodeRespMap(decode_http_response(resp), resp.statusCode);
      if (json.containsKey('error')) {
        throw json['error'];
      }
      if (statusCode != 200) {
        throw 'HTTP $statusCode';
      }
      _personalAbGuid = json['guid'];
      // New server: guid is available, continue in non-legacy mode.
      return true;
    } catch (err) {
      if (!isCurrentUserToken(startToken)) return false;
      debugPrint('get personal ab err: ${err.toString()}');
      _setListPullError(err, quiet: quiet, statusCode: statusCode);
    }
    // Real error: stop the current pull.
    return false;
  }

  Future<bool> _getSharedAbProfiles(List<AbProfile> profiles, String startToken,
      {required bool quiet}) async {
    final api = "${await bind.mainGetApiServer()}/api/ab/shared/profiles";
    int? statusCode;
    try {
      var uri0 = Uri.parse(api);
      final pageSize = 100;
      var total = 0;
      int current = 0;
      do {
        current += 1;
        var uri = Uri(
            scheme: uri0.scheme,
            host: uri0.host,
            path: uri0.path,
            port: uri0.port,
            queryParameters: {
              'current': current.toString(),
              'pageSize': pageSize.toString(),
            });
        if (!isCurrentUserToken(startToken)) return false;
        var headers = getHttpHeaders();
        headers['Content-Type'] = "application/json";
        _setEmptyBody(headers);
        final resp = await http.post(uri, headers: headers);
        if (!isCurrentUserToken(startToken)) return false;
        statusCode = resp.statusCode;
        if (statusCode == 404) {
          debugPrint(
              "HTTP 404, api server doesn't support shared address book");
          return false;
        }
        Map<String, dynamic> json =
            _jsonDecodeRespMap(decode_http_response(resp), resp.statusCode);
        if (json.containsKey('error')) {
          throw json['error'];
        }
        if (statusCode != 200) {
          throw 'HTTP $statusCode';
        }
        if (json.containsKey('total')) {
          if (total == 0) total = json['total'];
          if (json.containsKey('data')) {
            final data = json['data'];
            if (data is List) {
              for (final profile in data) {
                final u = AbProfile.fromJson(profile);
                int index = profiles.indexWhere((e) => e.name == u.name);
                if (index < 0) {
                  profiles.add(u);
                } else {
                  profiles[index] = u;
                }
              }
            }
          }
        }
      } while (current * pageSize < total);
      return true;
    } catch (err) {
      if (!isCurrentUserToken(startToken)) return false;
      debugPrint('_getSharedAbProfiles err: ${err.toString()}');
      _setListPullError(err, quiet: quiet, statusCode: statusCode);
    }
    return false;
  }

// #endregion

// #region rule
  List<String> addressBooksCanWrite() {
    List<String> list = [];
    addressbooks.forEach((key, value) async {
      if (value.canWrite()) {
        list.add(key);
      }
    });
    return list;
  }

// #endregion

// #region peer
  Future<String?> addIdToCurrent(String id, String alias, String password,
      List<dynamic> tags, String note) async {
    if (currentAbPeers.where((element) => element.id == id).isNotEmpty) {
      return "$id already exists in address book $_currentName";
    }
    Map<String, dynamic> peer = {
      'id': id,
      'alias': alias,
      'tags': tags,
    };
    // avoid set existing password to empty
    if (password.isNotEmpty) {
      peer['password'] = password;
    }
    if (note.isNotEmpty) {
      peer['note'] = note;
    }
    final ret = await addPeersTo([peer], _currentName.value);
    _syncAllFromRecent = true;
    return ret;
  }

  // Use Map<String, dynamic> rather than Peer to distinguish between empty and null
  Future<String?> addPeersTo(
    List<Map<String, dynamic>> ps,
    String name,
  ) async {
    final ab = addressbooks[name];
    if (ab == null) {
      return 'no such addressbook: $name';
    }
    for (var p in ps) {
      ab.removeNonExistentTags(p);
    }
    String? errMsg = await ab.addPeers(ps);
    await pullNonLegacyAfterChange(name: name);
    if (name == _currentName.value) {
      _refreshTab();
    }
    _syncAllFromRecent = true;
    _saveCache();
    return errMsg;
  }

  Future<bool> changeTagForPeers(List<String> ids, List<dynamic> tags) async {
    bool ret = await current.changeTagForPeers(ids, tags);
    await pullNonLegacyAfterChange();
    currentAbPeers.refresh();
    _saveCache();
    return ret;
  }

  Future<bool> changeAlias({required String id, required String alias}) async {
    bool res = await current.changeAlias(id: id, alias: alias);
    await pullNonLegacyAfterChange();
    currentAbPeers.refresh();
    _saveCache();
    return res;
  }

  Future<bool> changeNote({required String id, required String note}) async {
    bool res = await current.changeNote(id: id, note: note);
    await pullNonLegacyAfterChange();
    currentAbPeers.refresh();
    // no need to save cache
    return res;
  }

  Future<bool> changePersonalHashPassword(String id, String hash) async {
    var ret = false;
    var personalAb = addressbooks[_personalAddressBookName];
    if (personalAb == null &&
        addressbooks[_legacyAddressBookName] == null &&
        gFFI.userModel.isLogin &&
        !bind.isDisableAb()) {
      await pullAb(force: null, quiet: true);
      personalAb = addressbooks[_personalAddressBookName];
    }
    if (personalAb != null) {
      final hadPeer = personalAb.peers.any((e) => e.id == id);
      ret = await personalAb.changePersonalHashPassword(id, hash);
      if (ret) {
        await _saveCache();
        await personalAb.pullAb(quiet: true);
        if (!hadPeer) {
          _callbackPeerUpdate();
          if (currentName.value == personalAb.name()) {
            _refreshTab();
          }
        }
      }
    } else {
      final legacyAb = addressbooks[_legacyAddressBookName];
      if (legacyAb != null) {
        ret = await legacyAb.changePersonalHashPassword(id, hash);
      }
    }
    await _saveCache();
    return ret;
  }

  Future<bool> changeSharedPassword(
      String abName, String id, String password) async {
    final ab = addressbooks[abName];
    if (ab == null) return false;
    final ret = await ab.changeSharedPassword(id, password);
    await ab.pullAb(quiet: true);
    return ret;
  }

  Future<bool> deletePeers(List<String> ids) async {
    final ret = await current.deletePeers(ids);
    await pullNonLegacyAfterChange();
    currentAbPeers.refresh();
    _refreshTab();
    _saveCache();
    if (legacyMode.value && current.isPersonal()) {
      // non-legacy mode not add peers automatically
      Future.delayed(Duration(seconds: 2), () async {
        if (!shouldSyncAb()) return;
        var hasSynced = false;
        for (var id in ids) {
          if (await bind.mainPeerExists(id: id)) {
            hasSynced = true;
            break;
          }
        }
        if (hasSynced) {
          BotToast.showText(
              contentColor: Colors.lightBlue,
              text: translate('synced_peer_readded_tip'));
          _syncAllFromRecent = true;
        }
      });
    }
    _callbackPeerUpdate();
    return ret;
  }

// #endregion

// #region tags
  Future<bool> addTags(List<String> tagList) async {
    tagList.removeWhere((e) => e == kUntagged);
    final ret = await current.addTags(tagList, {});
    await pullNonLegacyAfterChange();
    _saveCache();
    return ret;
  }

  Future<bool> renameTag(String oldTag, String newTag) async {
    final ret = await current.renameTag(oldTag, newTag);
    await pullNonLegacyAfterChange();
    selectedTags.value = selectedTags.map((e) {
      if (e == oldTag) {
        return newTag;
      } else {
        return e;
      }
    }).toList();
    _saveCache();
    return ret;
  }

  Future<bool> setTagColor(String tag, Color color) async {
    final ret = await current.setTagColor(tag, color);
    await pullNonLegacyAfterChange();
    _saveCache();
    return ret;
  }

  Future<bool> deleteTag(String tag) async {
    final ret = await current.deleteTag(tag);
    await pullNonLegacyAfterChange();
    _saveCache();
    return ret;
  }

// #endregion

  Future<String> _currentPersonalAbOwnerKey() async {
    final userName = gFFI.userModel.userName.value.trim().toLowerCase();
    if (userName.isEmpty) return '';
    var apiServer = '';
    try {
      apiServer = (await bind.mainGetApiServer()).trim().toLowerCase();
    } catch (_) {}
    while (apiServer.endsWith('/')) {
      apiServer = apiServer.substring(0, apiServer.length - 1);
    }
    return '$apiServer|$userName';
  }

  String _getLastPersonalAbOwner() {
    try {
      return bind.getLocalFlutterOption(k: kOptionLastPersonalAbOwner).trim();
    } catch (_) {
      return '';
    }
  }

  Future<void> _setLastPersonalAbOwner(String owner) async {
    if (owner.isEmpty) return;
    try {
      await bind.setLocalFlutterOption(
          k: kOptionLastPersonalAbOwner, v: owner);
    } catch (_) {
      // Ignore on web/test bindings that do not implement setLocalFlutterOption.
    }
  }

  String _getPreLoginSyncDismissedOwner() {
    try {
      return bind
          .getLocalFlutterOption(k: kLocalOptionPreLoginSyncDismissedOwner)
          .trim();
    } catch (_) {
      return '';
    }
  }

  Future<void> _setPreLoginSyncDismissedOwner(String owner) async {
    if (owner.isEmpty) return;
    try {
      await bind.setLocalFlutterOption(
          k: kLocalOptionPreLoginSyncDismissedOwner, v: owner);
    } catch (_) {
      // Ignore on web/test bindings that do not implement setLocalFlutterOption.
    }
  }

  Future<void> dismissPendingPreLoginPeers() async {
    pendingPreLoginSyncPeers.clear();
    final owner = await _currentPersonalAbOwnerKey();
    if (owner.isNotEmpty) {
      await _setPreLoginSyncDismissedOwner(owner);
    }
  }

  Future<int> syncPendingPreLoginPeersToAccount() async {
    final startToken = bind.mainGetLocalOption(key: 'access_token');
    final sessionKey = gFFI.userModel.sessionKeyForToken(startToken);
    if (startToken.isEmpty || sessionKey.isEmpty || syncingPreLoginPeers.value) {
      return 0;
    }
    final personalAb = addressbooks[_personalAddressBookName];
    if (personalAb is! Ab || !personalAb.personal || !personalAb.initialized) {
      return 0;
    }
    final toUpload = pendingPreLoginSyncPeers.toList(growable: false);
    if (toUpload.isEmpty) return 0;
    syncingPreLoginPeers.value = true;
    var syncedCount = 0;
    final remaining = <Peer>[];
    try {
      for (final candidate in toUpload) {
        if (!isCurrentUserToken(startToken) ||
            gFFI.userModel.sessionKey != sessionKey) {
          return syncedCount;
        }
        if (candidate.id.isEmpty ||
            personalAb.peers.any((e) => e.id == candidate.id)) {
          continue;
        }
        if (personalAb.isFull()) {
          remaining.add(candidate);
          continue;
        }
        final payload = _buildPersonalAbAddPayload(candidate);
        final errMsg = await personalAb.addPeers([payload]);
        if (!isCurrentUserToken(startToken) ||
            gFFI.userModel.sessionKey != sessionKey) {
          return syncedCount;
        }
        if (errMsg == null) {
          if (!personalAb.peers.any((e) => e.id == candidate.id)) {
            personalAb.peers.add(Peer.copy(candidate));
          }
          syncedCount++;
        } else {
          remaining.add(candidate);
          debugPrint('syncPreLoginPeer(${candidate.id}) failed: $errMsg');
        }
      }
      pendingPreLoginSyncPeers.assignAll(remaining);
      if (syncedCount > 0) {
        if (currentName.value == personalAb.name()) {
          personalAb.peers.refresh();
        }
        _callbackPeerUpdate();
        await _saveCache();
      }
      _showPreLoginSyncToast(
        syncedCount: syncedCount,
        failedCount: remaining.length,
      );
      return syncedCount;
    } finally {
      syncingPreLoginPeers.value = false;
    }
  }

  void _showPreLoginSyncToast({
    required int syncedCount,
    required int failedCount,
  }) {
    try {
      final isZh = translate('Login') == '登录';
      if (syncedCount > 0 && failedCount == 0) {
        showToast(isZh
            ? '已同步 $syncedCount 台设备到账号'
            : 'Synced $syncedCount device(s) to account');
      } else if (syncedCount > 0 && failedCount > 0) {
        showToast(isZh
            ? '已同步 $syncedCount 台，仍有 $failedCount 台未同步，请稍后重试'
            : 'Synced $syncedCount device(s); $failedCount failed');
      } else if (failedCount > 0) {
        showToast(isZh
            ? '同步失败，请稍后重试'
            : 'Sync failed, please try again later');
      }
    } catch (_) {
      // Ignore in headless unit tests without an active toast overlay.
    }
  }

  Future<void> _migratePreLoginPeersIfNeeded(
      String startToken, String sessionKey) async {
    while (_pendingPreLoginMigration != null) {
      await _pendingPreLoginMigration;
      if (!isCurrentUserToken(startToken) ||
          gFFI.userModel.sessionKey != sessionKey) {
        return;
      }
    }
    if (sessionKey.isEmpty || _migratedPreLoginSessionKey == sessionKey) {
      return;
    }
    if (!isCurrentUserToken(startToken) ||
        gFFI.userModel.sessionKey != sessionKey ||
        bind.isDisableAb()) {
      return;
    }
    if (!listInitialized && _listPullError.value.isNotEmpty) {
      return;
    }
    final personalAb = addressbooks[_personalAddressBookName];
    final legacyAb = addressbooks[_legacyAddressBookName];
    final hasInitializedPersonal =
        personalAb is Ab && personalAb.personal && personalAb.initialized;
    final hasInitializedLegacy = legacyAb != null && legacyAb.initialized;
    if (!hasInitializedPersonal && !hasInitializedLegacy) {
      return;
    }
    final done = Completer<void>();
    _pendingPreLoginMigration = done.future;
    try {
      final currentOwner = await _currentPersonalAbOwnerKey();
      if (currentOwner.isEmpty ||
          !isCurrentUserToken(startToken) ||
          gFFI.userModel.sessionKey != sessionKey) {
        return;
      }
      final lastOwner = _getLastPersonalAbOwner();
      if (!hasInitializedPersonal) {
        if (hasInitializedLegacy) {
          await _setLastPersonalAbOwner(currentOwner);
          pendingPreLoginSyncPeers.clear();
          _migratedPreLoginSessionKey = sessionKey;
        }
        return;
      }
      if (lastOwner.isNotEmpty && lastOwner != currentOwner) {
        // Switched accounts on the same device: never offer or upload the
        // previous account's leftover local peers/hashes to the new account.
        await _setLastPersonalAbOwner(currentOwner);
        pendingPreLoginSyncPeers.clear();
        _migratedPreLoginSessionKey = sessionKey;
        return;
      }
      await _setLastPersonalAbOwner(currentOwner);
      if (!isCurrentUserToken(startToken) ||
          gFFI.userModel.sessionKey != sessionKey) {
        return;
      }
      if (_getPreLoginSyncDismissedOwner() == currentOwner) {
        pendingPreLoginSyncPeers.clear();
        _migratedPreLoginSessionKey = sessionKey;
        return;
      }
      final candidates = await _collectPreLoginLocalPeers();
      if (!isCurrentUserToken(startToken) ||
          gFFI.userModel.sessionKey != sessionKey) {
        return;
      }
      final pending = <Peer>[];
      for (final candidate in candidates) {
        if (candidate.id.isEmpty) continue;
        // Already present in cloud Personal AB (including same-account auto-enrolled devices).
        if (personalAb.peers.any((e) => e.id == candidate.id)) {
          continue;
        }
        // Skip peers that belong only to a shared address book unless the user
        // has a local personal password hash saved for them.
        final inSharedBook = addressbooks.values.any((ab) =>
            !ab.isPersonal() && ab.peers.any((e) => e.id == candidate.id));
        if (inSharedBook && candidate.hash.isEmpty) {
          continue;
        }
        pending.add(Peer.copy(candidate));
      }
      pendingPreLoginSyncPeers.assignAll(pending);
      _migratedPreLoginSessionKey = sessionKey;
    } finally {
      _pendingPreLoginMigration = null;
      done.complete();
    }
  }

  Future<List<Peer>> _collectPreLoginLocalPeers() async {
    final byId = <String, Peer>{};
    final order = <String>[];

    void mergePeer(Peer incoming) {
      if (incoming.id.isEmpty) return;
      final existing = byId[incoming.id];
      if (existing == null) {
        order.add(incoming.id);
        byId[incoming.id] = Peer.copy(incoming);
      } else {
        if (existing.username.isEmpty && incoming.username.isNotEmpty) {
          existing.username = incoming.username;
        }
        if (existing.hostname.isEmpty && incoming.hostname.isNotEmpty) {
          existing.hostname = incoming.hostname;
        }
        if (existing.platform.isEmpty && incoming.platform.isNotEmpty) {
          existing.platform = incoming.platform;
        }
        if (existing.alias.isEmpty && incoming.alias.isNotEmpty) {
          existing.alias = incoming.alias;
        }
        if (existing.hash.isEmpty && incoming.hash.isNotEmpty) {
          existing.hash = incoming.hash;
        }
      }
    }

    try {
      final loadStr =
          await bind.mainLoadRecentPeersForAb(filter: jsonEncode(const []));
      if (loadStr.isNotEmpty) {
        final decoded = jsonDecode(loadStr);
        if (decoded is List) {
          for (final item in decoded) {
            if (item is Map<String, dynamic>) {
              mergePeer(Peer.fromJson(item));
            } else if (item is Map) {
              mergePeer(Peer.fromJson(
                  item.map((k, v) => MapEntry(k.toString(), v))));
            }
          }
        }
      }
    } catch (_) {
      // Ignore on web/test bindings that do not implement mainLoadRecentPeersForAb.
    }

    if (Get.isRegistered<FFI>()) {
      for (final p in gFFI.recentPeersModel.peers) {
        mergePeer(p);
      }
      for (final p in gFFI.favoritePeersModel.peers) {
        mergePeer(p);
      }
    }

    try {
      final favIds = await bind.mainGetFav();
      for (final rawId in favIds) {
        final id = rawId.trim();
        if (id.isEmpty) continue;
        if (!byId.containsKey(id)) {
          final localPeer = await _loadLocalPeerMetadata(id);
          mergePeer(localPeer);
        } else if (byId[id]!.alias.isEmpty) {
          try {
            final alias = await bind.mainGetPeerOption(id: id, key: 'alias');
            if (alias.isNotEmpty) {
              byId[id]!.alias = alias;
            }
          } catch (_) {}
        }
      }
    } catch (_) {}

    for (final id in order) {
      final peer = byId[id]!;
      if (peer.alias.isEmpty) {
        try {
          final alias = await bind.mainGetPeerOption(id: id, key: 'alias');
          if (alias.isNotEmpty) {
            peer.alias = alias;
          }
        } catch (_) {}
      }
    }

    return [for (final id in order) byId[id]!];
  }

// #region sync from recent
  Future<void> _syncFromRecent({bool push = true}) async {
    if (!_syncFromRecentLock) {
      _syncFromRecentLock = true;
      await _syncFromRecentWithoutLock(push: push);
      _syncFromRecentLock = false;
    }
  }

  Future<void> _syncFromRecentWithoutLock({bool push = true}) async {
    Future<List<Peer>> getRecentPeers() async {
      try {
        List<String> filteredPeerIDs;
        if (_syncAllFromRecent) {
          _syncAllFromRecent = false;
          filteredPeerIDs = [];
        } else {
          final new_stored_str = await bind.mainGetNewStoredPeers();
          if (new_stored_str.isEmpty) return [];
          filteredPeerIDs = (jsonDecode(new_stored_str) as List<dynamic>)
              .map((e) => e.toString())
              .toList();
          if (filteredPeerIDs.isEmpty) return [];
        }
        final loadStr = await bind.mainLoadRecentPeersForAb(
            filter: jsonEncode(filteredPeerIDs));
        if (loadStr.isEmpty) {
          return [];
        }
        List<dynamic> mapPeers = jsonDecode(loadStr);
        List<Peer> recents = List.empty(growable: true);
        for (var m in mapPeers) {
          if (m is Map<String, dynamic>) {
            recents.add(Peer.fromJson(m));
          }
        }
        return recents;
      } catch (e) {
        debugPrint('getRecentPeers: $e');
      }
      return [];
    }

    try {
      if (!shouldSyncAb()) return;
      final recents = await getRecentPeers();
      if (recents.isEmpty) return;
      debugPrint("sync from recent, len: ${recents.length}");
      if (current.canWrite() && current.initialized) {
        await current.syncFromRecent(recents);
      }
    } catch (e) {
      debugPrint('_syncFromRecentWithoutLock: $e');
    }
  }

  void setShouldAsync(bool v) async {
    await bind.mainSetLocalOption(
        key: syncAbOption, value: v ? 'Y' : defaultOptionNo);
    _syncAllFromRecent = true;
    _timerCounter = 0;
  }

// #endregion

// #region cache
  Future<void> _saveCache() async {
    final token = bind.mainGetLocalOption(key: 'access_token');
    if (_listSessionKey.isEmpty ||
        gFFI.userModel.sessionKeyForToken(token) != _listSessionKey) return;
    try {
      var ab_entries = _serializeCache();
      Map<String, dynamic> m = <String, dynamic>{
        "access_token": token,
        "ab_entries": ab_entries,
      };
      await bind.mainSaveAb(json: jsonEncode(m));
    } catch (e) {
      debugPrint('ab save:$e');
    }
  }

  List<dynamic> _serializeCache() {
    var res = [];
    addressbooks.forEach((key, value) {
      if (!value.isPersonal() && key != current.name()) return;
      res.add({
        "guid": value.sharedProfile()?.guid ?? '',
        "name": key,
        "tags": value.tags,
        "peers": value.peers
            .map((e) => e.toCustomJson(includingHash: value.isPersonal()))
            .toList(),
        "tag_colors": jsonEncode(value.tagColors)
      });
    });
    return res;
  }

  trySetCurrentToLast() {
    final name = bind.getLocalFlutterOption(k: kOptionCurrentAbName);
    if (addressbooks.containsKey(name)) {
      _currentName.value = name;
    }
  }

  Future<void> loadCache() async {
    try {
      if (_cacheLoadToken != null || currentAbLoading.value) return;
      final access_token = bind.mainGetLocalOption(key: 'access_token');
      _cacheLoadToken = access_token;
      if (access_token.isEmpty) return;
      final cache = await bind.mainLoadAb();
      if (!isCurrentUserToken(access_token) ||
          currentAbLoading.value ||
          listInitialized) return;
      final data = jsonDecode(cache);
      if (data == null || data['access_token'] != access_token) return;
      _deserializeCache(data);
      if (addressbooks.isNotEmpty) {
        _loadedCacheToken = access_token;
      }
      legacyMode.value = addressbooks.containsKey(_legacyAddressBookName);
      trySetCurrentToLast();
    } catch (e) {
      debugPrint("load ab cache: $e");
    }
  }

  _deserializeCache(dynamic data) {
    if (data == null) return;
    peersModel.peers.clear();
    addressbooks.clear();
    _currentName.value = '';
    _listPullError.value = '';
    _booksSessionKey = '';
    _listSessionKey = '';
    _loadedCacheToken = null;
    _migratedPreLoginSessionKey = '';
    final abEntries = data['ab_entries'];
    if (abEntries is List) {
      for (var i = 0; i < abEntries.length; i++) {
        var abEntry = abEntries[i];
        if (abEntry is Map<String, dynamic>) {
          var guid = abEntry['guid'];
          var name = abEntry['name'];
          final BaseAb ab;
          if (name == _legacyAddressBookName) {
            ab = LegacyAb();
          } else {
            if (name == null || guid == null) {
              continue;
            }
            ab = Ab(AbProfile(guid, name, '', '', ShareRule.read.value, null),
                name == _personalAddressBookName,
                owner: this);
          }
          addressbooks[name] = ab;
          if (abEntry['tags'] is List) {
            ab.tags.value =
                (abEntry['tags'] as List).map((e) => e.toString()).toList();
          }
          if (abEntry['peers'] is List) {
            for (var peer in abEntry['peers']) {
              ab.peers.add(Peer.fromJson(peer));
            }
          }
          if (abEntry['tag_colors'] is String) {
            Map<String, dynamic> map = jsonDecode(abEntry['tag_colors']);
            ab.tagColors.value = Map<String, int>.from(map);
          }
        }
      }
      if (abEntries.isNotEmpty) {
        _callbackPeerUpdate();
      }
    }
  }

// #endregion

// #region tools
  Peer? find(String id) {
    return currentAbPeers.firstWhereOrNull((e) => e.id == id);
  }

  bool idContainByCurrent(String id) {
    return currentAbPeers.where((element) => element.id == id).isNotEmpty;
  }

  void unsetSelectedTags() {
    selectedTags.clear();
  }

  List<dynamic> getPeerTags(String id) {
    final it = currentAbPeers.where((p0) => p0.id == id);
    if (it.isEmpty) {
      return [];
    } else {
      return it.first.tags;
    }
  }

  String getPeerNote(String id) {
    final it = currentAbPeers.where((p0) => p0.id == id);
    if (it.isEmpty) {
      return '';
    } else {
      return it.first.note;
    }
  }

  Color getCurrentAbTagColor(String tag) {
    if (tag == kUntagged) {
      return MyTheme.accent;
    }
    int? colorValue = current.tagColors[tag];
    if (colorValue != null) {
      return Color(colorValue);
    }
    return str2color2(tag, existing: current.tagColors.values.toList());
  }

  List<String> addressBookNames() {
    return addressbooks.keys.toList();
  }

  String personalAddressBookName() {
    return _personalAddressBookName;
  }

  Future<void> setCurrentName(String name, {bool quiet = false}) async {
    final startToken = bind.mainGetLocalOption(key: 'access_token');
    final oldName = _currentName.value;
    if (addressbooks.containsKey(name)) {
      _currentName.value = name;
    } else {
      if (addressbooks.containsKey(_personalAddressBookName)) {
        _currentName.value = _personalAddressBookName;
      } else if (addressbooks.containsKey(_legacyAddressBookName)) {
        _currentName.value = _legacyAddressBookName;
      } else {
        _currentName.value = '';
      }
    }
    if (!current.initialized) {
      await current.pullAb(quiet: quiet);
    }
    if (!isCurrentUserToken(startToken)) return;
    if (current.isPersonal() && current.initialized) {
      await _migratePreLoginPeersIfNeeded(
          startToken, gFFI.userModel.sessionKey);
      if (!isCurrentUserToken(startToken)) return;
    }
    _refreshTab();
    if (oldName != _currentName.value ||
        (current.isPersonal() && current.initialized)) {
      _syncAllFromRecent = true;
      await _saveCache();
    }
  }

  bool isCurrentAbFull(bool warn) {
    final res = current.isFull();
    if (res && warn) {
      BotToast.showText(
          contentColor: Colors.red, text: translate('exceed_max_devices'));
    }
    return res;
  }

  void _refreshTab() {
    platformFFI.tryHandle({'name': LoadEvent.addressBook});
  }

  // should not call this function in a loop call stack
  Future<void> pullNonLegacyAfterChange({String? name}) async {
    if (name == null) {
      if (current.name() != _legacyAddressBookName) {
        await current.pullAb(quiet: true);
        return;
      }
    } else if (name != _legacyAddressBookName) {
      final ab = addressbooks[name];
      if (ab != null) {
        await ab.pullAb(quiet: true);
        return;
      }
    }
  }

  List<String> idExistIn(String id) {
    List<String> v = [];
    addressbooks.forEach((key, value) {
      if (value.peers.any((e) => e.id == id)) {
        v.add(key);
      }
    });
    return v;
  }

  List<Peer> allPeers() {
    List<Peer> v = [];
    addressbooks.forEach((key, value) {
      v.addAll(value.peers.map((e) => Peer.copy(e)).toList());
    });
    return v;
  }

  String translatedName(String name) {
    if (name == _personalAddressBookName || name == _legacyAddressBookName) {
      return translate(name);
    } else {
      return name;
    }
  }

  void _callbackPeerUpdate() {
    for (var listener in _peerIdUpdateListeners.values) {
      listener();
    }
  }

  void addPeerUpdateListener(String key, VoidCallback listener) {
    _peerIdUpdateListeners[key] = listener;
  }

  void removePeerUpdateListener(String key) {
    _peerIdUpdateListeners.remove(key);
  }

  String? getdefaultSharedPassword() {
    if (current.isPersonal()) {
      return null;
    }
    final profile = current.sharedProfile();
    if (profile == null) {
      return null;
    }
    try {
      if (profile.info is Map) {
        final password = (profile.info as Map)['password'];
        if (password is String && password.isNotEmpty) {
          return password;
        }
      }
      return null;
    } catch (e) {
      debugPrint("getdefaultSharedPassword: $e");
      return null;
    }
  }

// #endregion
}

abstract class BaseAb {
  final peers = List<Peer>.empty(growable: true).obs;
  final RxList<String> tags = <String>[].obs;
  final RxMap<String, int> tagColors = Map<String, int>.fromEntries([]).obs;
  final selectedTags = List<String>.empty(growable: true).obs;

  final pullError = "".obs;
  final pushError = "".obs;
  final abLoading = false
      .obs; // Indicates whether the UI should show a loading state for the address book.
  // Native HTTP results are keyed by URL, even across different book instances.
  static ({BaseAb book, String token, Future<void> done})? _activePull;
  bool initialized = false;

  String name();

  bool isPersonal() {
    return name() == _personalAddressBookName ||
        name() == _legacyAddressBookName;
  }

  bool isLegacy() {
    return name() == _legacyAddressBookName;
  }

  Future<bool> pullAb({quiet = false}) async {
    final startToken = bind.mainGetLocalOption(key: 'access_token');
    if (startToken.isEmpty || bind.isDisableAb()) return false;
    while (_activePull != null) {
      final active = _activePull!;
      if (identical(active.book, this) && active.token == startToken) {
        await active.done;
        return initialized;
      }
      await active.done;
      if (!isCurrentUserToken(startToken) || bind.isDisableAb()) return false;
    }
    final done = Completer<void>();
    _activePull = (book: this, token: startToken, done: done.future);
    try {
      return await _pullForSession(startToken, quiet: quiet);
    } finally {
      _activePull = null;
      done.complete();
    }
  }

  Future<bool> _pullForSession(String startToken, {required bool quiet}) async {
    if (!quiet) {
      abLoading.value = true;
      pullError.value = "";
    }
    debugPrint("pull ab \"${name()}\"");
    try {
      final success = await pullAbImpl(startToken, quiet: quiet);
      if (isCurrentUserToken(startToken) && success) {
        initialized = true;
      }
      return success;
    } catch (e) {
      debugPrint("Error occurred while pulling address book: $e");
      return false;
    } finally {
      abLoading.value = false;
    }
  }

  Future<bool> pullAbImpl(String startToken, {quiet = false});

  Future<String?> addPeers(List<Map<String, dynamic>> ps);
  removeHash(Map<String, dynamic> p) {
    p.remove('hash');
  }

  removePassword(Map<String, dynamic> p) {
    p.remove('password');
  }

  removeNonExistentTags(Map<String, dynamic> p) {
    try {
      final oldTags = p.remove('tags');
      if (oldTags is List) {
        final newTags = oldTags.where((e) => tagContainBy(e)).toList();
        p['tags'] = newTags;
      }
    } catch (e) {
      print("removeNonExistentTags: $e");
    }
  }

  Future<bool> changeTagForPeers(List<String> ids, List<dynamic> tags);

  Future<bool> changeAlias({required String id, required String alias});

  Future<bool> changeNote({required String id, required String note});

  Future<bool> changePersonalHashPassword(String id, String hash);

  Future<bool> changeSharedPassword(String id, String password);

  Future<bool> deletePeers(List<String> ids);

  Future<bool> addTags(List<String> tagList, Map<String, int> tagColorMap);

  bool tagContainBy(String tag) {
    return tags.where((element) => element == tag).isNotEmpty;
  }

  Future<bool> renameTag(String oldTag, String newTag);

  Future<bool> setTagColor(String tag, Color color);

  Future<bool> deleteTag(String tag);

  bool isFull();

  void setSharedProfile(AbProfile profile);

  AbProfile? sharedProfile();

  bool canWrite();

  bool fullControl();

  Future<void> syncFromRecent(List<Peer> recents);
}

class LegacyAb extends BaseAb {
  bool get emtpy => peers.isEmpty && tags.isEmpty;
  // licensedDevices is obtained from personal ab, shared ab restrict it in server
  var licensedDevices = 0;

  LegacyAb();

  @override
  AbProfile? sharedProfile() {
    return null;
  }

  @override
  void setSharedProfile(AbProfile? profile) {}

  @override
  bool canWrite() {
    return true;
  }

  @override
  bool fullControl() {
    return true;
  }

  @override
  bool isFull() {
    return licensedDevices > 0 && peers.length >= licensedDevices;
  }

  @override
  String name() {
    return _legacyAddressBookName;
  }

  @override
  Future<bool> pullAbImpl(String startToken, {quiet = false}) async {
    bool ret = false;
    final api = "${await bind.mainGetApiServer()}/api/ab";
    int? statusCode;
    try {
      if (!isCurrentUserToken(startToken)) return false;
      var authHeaders = getHttpHeaders();
      authHeaders['Content-Type'] = "application/json";
      authHeaders['Accept-Encoding'] = "gzip";
      final resp = await http.get(Uri.parse(api), headers: authHeaders);
      if (!isCurrentUserToken(startToken)) return false;
      statusCode = resp.statusCode;
      if (resp.body.toLowerCase() == "null") {
        // normal reply, empty ab return null
        tags.clear();
        tagColors.clear();
        peers.clear();
        ret = statusCode == 200;
      } else if (resp.body.isNotEmpty) {
        Map<String, dynamic> json =
            _jsonDecodeRespMap(decode_http_response(resp), resp.statusCode);
        if (json.containsKey('error')) {
          throw json['error'];
        } else if (json.containsKey('data')) {
          try {
            licensedDevices = json['licensed_devices'];
            // ignore: empty_catches
          } catch (e) {}
          final prevNonEmptyHashes = <String, String>{
            for (final existing in peers)
              if (existing.id.isNotEmpty && existing.hash.isNotEmpty)
                existing.id: existing.hash,
          };
          final data = jsonDecode(json['data']);
          if (data != null) {
            _deserialize(data);
          }
          await _syncPulledPersonalAbPeersToLocal(
            peers,
            startToken,
            prevNonEmptyHashes: prevNonEmptyHashes,
          );
          ret = true;
        }
      }
    } catch (err) {
      if (isCurrentUserToken(startToken) && !quiet) {
        pullError.value =
            '${translate('pull_ab_failed_tip')}: ${translate(err.toString())}';
      }
    } finally {
      if (isCurrentUserToken(startToken) && pullError.isNotEmpty) {
        if (statusCode == 401) {
          gFFI.userModel.reset(resetOther: true);
        }
      }
    }
    return ret;
  }

  Future<bool> pushAb(
      {bool toastIfFail = true, bool toastIfSucc = true}) async {
    debugPrint("pushAb: toastIfFail:$toastIfFail, toastIfSucc:$toastIfSucc");
    if (!gFFI.userModel.isLogin) return false;
    pushError.value = '';
    bool ret = false;
    try {
      //https: //stackoverflow.com/questions/68249333/flutter-getx-updating-item-in-children-list-is-not-reactive
      peers.refresh();
      final api = "${await bind.mainGetApiServer()}/api/ab";
      var authHeaders = getHttpHeaders();
      authHeaders['Content-Type'] = "application/json";
      final body = jsonEncode({"data": jsonEncode(_serialize())});
      http.Response resp =
          await http.post(Uri.parse(api), headers: authHeaders, body: body);
      if (resp.statusCode == 200 &&
          (resp.body.isEmpty || resp.body.toLowerCase() == 'null')) {
        ret = true;
      } else {
        Map<String, dynamic> json =
            _jsonDecodeRespMap(decode_http_response(resp), resp.statusCode);
        if (json.containsKey('error')) {
          throw json['error'];
        } else if (resp.statusCode == 200) {
          ret = true;
        } else {
          throw 'HTTP ${resp.statusCode}';
        }
      }
    } catch (e) {
      pushError.value =
          '${translate('push_ab_failed_tip')}: ${translate(e.toString())}';
    }

    if (!ret && toastIfFail) {
      BotToast.showText(contentColor: Colors.red, text: pushError.value);
    }
    if (ret && toastIfSucc) {
      showToast(translate('Successful'));
    }
    return ret;
  }

// #region Peer
  @override
  Future<String?> addPeers(List<Map<String, dynamic>> ps) async {
    bool full = false;
    for (var p in ps) {
      if (!isFull()) {
        p.remove('password'); // legacy ab ignore password
        final index = peers.indexWhere((e) => e.id == p['id']);
        if (index >= 0) {
          _merge(Peer.fromJson(p), peers[index]);
          _mergePeerFromGroup(peers[index]);
        } else {
          peers.add(Peer.fromJson(p));
        }
      } else {
        full = true;
        break;
      }
    }
    if (!await pushAb()) {
      return "Failed to push to server";
    } else if (full) {
      return translate("exceed_max_devices");
    } else {
      return null;
    }
  }

  _mergePeerFromGroup(Peer p) {
    final g = gFFI.groupModel.peers.firstWhereOrNull((e) => p.id == e.id);
    if (g == null) return;
    if (p.username.isEmpty) {
      p.username = g.username;
    }
    if (p.hostname.isEmpty) {
      p.hostname = g.hostname;
    }
    if (p.platform.isEmpty) {
      p.platform = g.platform;
    }
  }

  @override
  Future<bool> changeTagForPeers(List<String> ids, List<dynamic> tags) async {
    peers.map((e) {
      if (ids.contains(e.id)) {
        e.tags = tags;
      }
    }).toList();
    return await pushAb();
  }

  @override
  Future<bool> changeAlias({required String id, required String alias}) async {
    final it = peers.where((element) => element.id == id);
    if (it.isEmpty) {
      return false;
    }
    it.first.alias = alias;
    return await pushAb();
  }

  @override
  Future<bool> changeNote({required String id, required String note}) async {
    // no need to implement
    return false;
  }

  @override
  Future<bool> changeSharedPassword(String id, String password) async {
    // no need to implement
    return false;
  }

  @override
  Future<void> syncFromRecent(List<Peer> recents) async {
    bool peerSyncEqual(Peer a, Peer b) {
      return a.hash == b.hash &&
          a.username == b.username &&
          a.platform == b.platform &&
          a.hostname == b.hostname &&
          a.alias == b.alias;
    }

    bool needSync = false;
    for (var i = 0; i < recents.length; i++) {
      var r = recents[i];
      var index = peers.indexWhere((e) => e.id == r.id);
      if (index < 0) {
        if (!isFull()) {
          peers.add(r);
          needSync = true;
        }
      } else {
        Peer old = Peer.copy(peers[index]);
        _merge(r, peers[index]);
        if (!peerSyncEqual(peers[index], old)) {
          needSync = true;
        }
      }
    }
    if (needSync) {
      await pushAb(toastIfSucc: false, toastIfFail: false);
      gFFI.abModel._refreshTab();
    }
    // Pull cannot be used for sync to avoid cyclic sync.
  }

  void _merge(Peer r, Peer p) {
    p.hash = p.hash.isEmpty ? r.hash : p.hash;
    p.username = r.username.isEmpty ? p.username : r.username;
    p.hostname = r.hostname.isEmpty ? p.hostname : r.hostname;
    p.platform = r.platform.isEmpty ? p.platform : r.platform;
    p.alias = p.alias.isEmpty ? r.alias : p.alias;
  }

  @override
  Future<bool> changePersonalHashPassword(String id, String hash) async {
    bool changed = false;
    final it = peers.where((element) => element.id == id);
    if (it.isNotEmpty) {
      if (it.first.hash != hash) {
        it.first.hash = hash;
        changed = true;
      }
    } else if (hash.isNotEmpty && !isFull()) {
      final localPeer = await _loadLocalPeerMetadata(id, hash: hash);
      localPeer.hash = hash;
      peers.add(localPeer);
      changed = true;
    }
    if (changed) {
      return await pushAb(toastIfSucc: false, toastIfFail: false);
    }
    return true;
  }

  @override
  Future<bool> deletePeers(List<String> ids) async {
    peers.removeWhere((e) => ids.contains(e.id));
    return await pushAb();
  }
// #endregion

// #region Tag
  @override
  Future<bool> addTags(
      List<String> tagList, Map<String, int> tagColorMap) async {
    for (var e in tagList) {
      if (!tagContainBy(e)) {
        tags.add(e);
      }
      if (tagColors[e] == null) {
        tagColors[e] = str2color2(e, existing: tagColors.values.toList()).value;
      }
    }
    return await pushAb();
  }

  @override
  Future<bool> renameTag(String oldTag, String newTag) async {
    if (tags.contains(newTag)) {
      BotToast.showText(
          contentColor: Colors.red, text: 'Tag $newTag already exists');
      return false;
    }
    tags.value = tags.map((e) {
      if (e == oldTag) {
        return newTag;
      } else {
        return e;
      }
    }).toList();
    for (var peer in peers) {
      peer.tags = peer.tags.map((e) {
        if (e == oldTag) {
          return newTag;
        } else {
          return e;
        }
      }).toList();
    }
    int? oldColor = tagColors[oldTag];
    if (oldColor != null) {
      tagColors.remove(oldTag);
      tagColors.addAll({newTag: oldColor});
    }
    return await pushAb();
  }

  @override
  Future<bool> setTagColor(String tag, Color color) async {
    if (tags.contains(tag)) {
      tagColors[tag] = color.value;
    }
    return await pushAb();
  }

  @override
  Future<bool> deleteTag(String tag) async {
    gFFI.abModel.selectedTags.remove(tag);
    tags.removeWhere((element) => element == tag);
    tagColors.remove(tag);
    for (var peer in peers) {
      if (peer.tags.isEmpty) {
        continue;
      }
      if (peer.tags.contains(tag)) {
        peer.tags.remove(tag);
      }
    }
    return await pushAb();
  }

// #endregion

  Map<String, dynamic> _serialize() {
    final peersJsonData =
        peers.map((e) => e.toCustomJson(includingHash: true)).toList();
    for (var e in tags) {
      if (tagColors[e] == null) {
        tagColors[e] = str2color2(e, existing: tagColors.values.toList()).value;
      }
    }
    final tagColorJsonData = jsonEncode(tagColors);
    return {
      "tags": tags,
      "peers": peersJsonData,
      "tag_colors": tagColorJsonData
    };
  }

  _deserialize(dynamic data) {
    if (data == null) return;
    final oldOnlineIDs = peers.where((e) => e.online).map((e) => e.id).toList();
    tags.clear();
    tagColors.clear();
    peers.clear();
    if (data['tags'] is List) {
      tags.value = (data['tags'] as List).map((e) => e.toString()).toList();
    }
    if (data['peers'] is List) {
      for (final peer in data['peers']) {
        peers.add(Peer.fromJson(peer));
      }
    }
    if (isFull()) {
      peers.removeRange(licensedDevices, peers.length);
    }
    // restore online
    peers
        .where((e) => oldOnlineIDs.contains(e.id))
        .map((e) => e.online = true)
        .toList();
    if (data['tag_colors'] is String) {
      Map<String, dynamic> map = jsonDecode(data['tag_colors']);
      tagColors.value = Map<String, int>.from(map);
    }
    // add color to tag
    final tagsWithoutColor =
        tags.toList().where((e) => !tagColors.containsKey(e)).toList();
    for (var t in tagsWithoutColor) {
      tagColors[t] = str2color2(t, existing: tagColors.values.toList()).value;
    }
  }
}

class Ab extends BaseAb {
  AbProfile profile;
  late final bool personal;
  final AbModel? _owner;
  bool get emtpy => peers.isEmpty && tags.isEmpty;

  Ab(this.profile, this.personal, {AbModel? owner}) : _owner = owner;

  @override
  String name() {
    if (personal) {
      return _personalAddressBookName;
    } else {
      return profile.name;
    }
  }

  @override
  AbProfile? sharedProfile() {
    return profile;
  }

  @override
  void setSharedProfile(AbProfile profile) {
    this.profile = profile;
  }

  @override
  bool isFull() {
    if (!Get.isRegistered<FFI>()) return false;
    return gFFI.abModel._maxPeerOneAb > 0 &&
        peers.length >= gFFI.abModel._maxPeerOneAb;
  }

  @override
  bool canWrite() {
    if (personal) {
      return true;
    } else {
      return profile.rule == ShareRule.readWrite.value ||
          profile.rule == ShareRule.fullControl.value;
    }
  }

  @override
  bool fullControl() {
    if (personal) {
      return true;
    } else {
      return profile.rule == ShareRule.fullControl.value;
    }
  }

  @override
  Future<bool> pullAbImpl(String startToken, {quiet = false}) async {
    List<Peer> tmpPeers = [];
    final peersFetched = await _fetchPeers(tmpPeers, startToken, quiet: quiet);
    if (!isCurrentUserToken(startToken)) return false;
    List<AbTag> tmpTags = [];
    final tagsFetched = await _fetchTags(tmpTags, startToken, quiet: quiet);
    if (!isCurrentUserToken(startToken)) return false;
    if (peersFetched) {
      final prevNonEmptyHashes = <String, String>{
        for (final existing in peers)
          if (existing.id.isNotEmpty && existing.hash.isNotEmpty)
            existing.id: existing.hash,
      };
      peers.value = tmpPeers;
      if (personal) {
        await _syncPulledPersonalAbPeersToLocal(
          tmpPeers,
          startToken,
          prevNonEmptyHashes: prevNonEmptyHashes,
        );
      }
    }
    if (tagsFetched) {
      tags.value = tmpTags.map((e) => e.name).toList();
      tagColors.value = {for (final tag in tmpTags) tag.name: tag.color};
    }
    if (personal && peersFetched && isCurrentUserToken(startToken)) {
      if (_owner != null) {
        await _owner!._saveCache();
      } else {
        await _persistStandalonePersonalAbCache(startToken);
      }
    }
    return peersFetched && tagsFetched;
  }

  Future<void> _persistStandalonePersonalAbCache(String token) async {
    if (!personal || token.isEmpty) return;
    final m = <String, dynamic>{
      "access_token": token,
      "ab_entries": [
        {
          "guid": profile.guid,
          "name": name(),
          "tags": tags.toList(),
          "peers":
              peers.map((e) => e.toCustomJson(includingHash: true)).toList(),
          "tag_colors": jsonEncode(tagColors),
        }
      ],
    };
    await bind.mainSaveAb(json: jsonEncode(m));
  }

  Future<void> _persistPersonalAbAfterMutation() async {
    if (!personal) return;
    final token = bind.mainGetLocalOption(key: 'access_token');
    if (token.isEmpty) return;
    if (_owner != null && _owner!.listInitialized) {
      await _owner!._saveCache();
      return;
    }
    if (Get.isRegistered<FFI>() &&
        identical(gFFI.abModel.addressbooks[_personalAddressBookName], this) &&
        gFFI.abModel.listInitialized) {
      await gFFI.abModel._saveCache();
      return;
    }
    await _persistStandalonePersonalAbCache(token);
  }

  Future<bool> _fetchPeers(List<Peer> tmpPeers, String startToken,
      {quiet = false}) async {
    final api = "${await bind.mainGetApiServer()}/api/ab/peers";
    int? statusCode;
    try {
      var uri0 = Uri.parse(api);
      final pageSize = 100;
      var total = 0;
      int current = 0;
      do {
        current += 1;
        var uri = Uri(
            scheme: uri0.scheme,
            host: uri0.host,
            path: uri0.path,
            port: uri0.port,
            queryParameters: {
              'current': current.toString(),
              'pageSize': pageSize.toString(),
              'ab': profile.guid,
            });
        if (!isCurrentUserToken(startToken)) return false;
        var headers = getHttpHeaders();
        headers['Content-Type'] = "application/json";
        _setEmptyBody(headers);
        final resp = await http.post(uri, headers: headers);
        if (!isCurrentUserToken(startToken)) return false;
        statusCode = resp.statusCode;
        Map<String, dynamic> json =
            _jsonDecodeRespMap(decode_http_response(resp), resp.statusCode);
        if (json.containsKey('error')) {
          throw json['error'];
        }
        if (resp.statusCode != 200) {
          throw 'HTTP ${resp.statusCode}';
        }
        if (json.containsKey('total')) {
          if (total == 0) total = json['total'];
          if (json.containsKey('data')) {
            final data = json['data'];
            if (data is List) {
              final activeBatch = <MapEntry<String, Map<String, dynamic>>>[];
              for (final profile in data) {
                final u = Peer.fromJson(profile);
                if (profile is Map<String, dynamic>) {
                  activeBatch.add(MapEntry(u.id, profile));
                }
                int index = tmpPeers.indexWhere((e) => e.id == u.id);
                if (index < 0) {
                  tmpPeers.add(u);
                } else {
                  tmpPeers[index] = u;
                }
              }
              if (activeBatch.isNotEmpty) {
                KapiActiveSessionStore.instance
                    .mergeFromPeerJsonBatch(activeBatch);
              }
            }
          }
        }
      } while (current * pageSize < total);
      return true;
    } catch (err) {
      if (isCurrentUserToken(startToken) && !quiet) {
        pullError.value =
            '${translate('pull_ab_failed_tip')}: ${translate(err.toString())}';
      }
    } finally {
      if (isCurrentUserToken(startToken) && pullError.isNotEmpty) {
        if (statusCode == 401) {
          gFFI.userModel.reset(resetOther: true);
        }
      }
    }
    return false;
  }

  Future<bool> _fetchTags(List<AbTag> tmpTags, String startToken,
      {quiet = false}) async {
    final api = "${await bind.mainGetApiServer()}/api/ab/tags/${profile.guid}";
    int? statusCode;
    try {
      var uri0 = Uri.parse(api);
      var uri = Uri(
        scheme: uri0.scheme,
        host: uri0.host,
        path: uri0.path,
        port: uri0.port,
      );
      if (!isCurrentUserToken(startToken)) return false;
      var headers = getHttpHeaders();
      headers['Content-Type'] = "application/json";
      _setEmptyBody(headers);
      final resp = await http.post(uri, headers: headers);
      if (!isCurrentUserToken(startToken)) return false;
      statusCode = resp.statusCode;
      List<dynamic> json =
          _jsonDecodeRespList(decode_http_response(resp), resp.statusCode);
      if (resp.statusCode != 200) {
        throw 'HTTP ${resp.statusCode}';
      }

      for (final d in json) {
        final t = AbTag.fromJson(d);
        int index = tmpTags.indexWhere((e) => e.name == t.name);
        if (index < 0) {
          tmpTags.add(t);
        } else {
          tmpTags[index] = t;
        }
      }
      return true;
    } catch (err) {
      if (isCurrentUserToken(startToken) && !quiet) {
        pullError.value =
            '${translate('pull_ab_failed_tip')}: ${translate(err.toString())}';
      }
    } finally {
      if (isCurrentUserToken(startToken) && pullError.isNotEmpty) {
        if (statusCode == 401) {
          gFFI.userModel.reset(resetOther: true);
        }
      }
    }
    return false;
  }

// #region Peers
  @override
  Future<String?> addPeers(List<Map<String, dynamic>> ps) async {
    try {
      final api =
          "${await bind.mainGetApiServer()}/api/ab/peer/add/${profile.guid}";
      var headers = getHttpHeaders();
      headers['Content-Type'] = "application/json";
      for (var p in ps) {
        if (peers.firstWhereOrNull((e) => e.id == p['id']) != null) {
          continue;
        }
        if (isFull()) {
          return translate("exceed_max_devices");
        }
        if (personal) {
          removePassword(p);
        } else {
          removeHash(p);
        }
        String body = jsonEncode(p);
        final resp =
            await http.post(Uri.parse(api), headers: headers, body: body);
        final errMsg = _jsonDecodeActionResp(resp);
        if (errMsg.isNotEmpty) {
          return errMsg;
        }
      }
    } catch (err) {
      return err.toString();
    }
    return null;
  }

  @override
  Future<bool> changeTagForPeers(List<String> ids, List<dynamic> tags) async {
    try {
      final api =
          "${await bind.mainGetApiServer()}/api/ab/peer/update/${profile.guid}";
      var headers = getHttpHeaders();
      headers['Content-Type'] = "application/json";
      var ret = true;
      for (var id in ids) {
        final body = jsonEncode({"id": id, "tags": tags});
        final resp =
            await http.put(Uri.parse(api), headers: headers, body: body);
        final errMsg = _jsonDecodeActionResp(resp);
        if (errMsg.isNotEmpty) {
          BotToast.showText(contentColor: Colors.red, text: errMsg);
          ret = false;
          break;
        }
      }
      return ret;
    } catch (err) {
      debugPrint('changeTagForPeers err: ${err.toString()}');
      return false;
    }
  }

  @override
  Future<bool> changeAlias({required String id, required String alias}) async {
    try {
      final api =
          "${await bind.mainGetApiServer()}/api/ab/peer/update/${profile.guid}";
      var headers = getHttpHeaders();
      headers['Content-Type'] = "application/json";
      final body = jsonEncode({"id": id, "alias": alias});
      final resp = await http.put(Uri.parse(api), headers: headers, body: body);
      final errMsg = _jsonDecodeActionResp(resp);
      if (errMsg.isNotEmpty) {
        BotToast.showText(contentColor: Colors.red, text: errMsg);
        return false;
      }
      return true;
    } catch (err) {
      debugPrint('changeAlias err: ${err.toString()}');
      return false;
    }
  }

  @override
  Future<bool> changeNote({required String id, required String note}) async {
    try {
      final api =
          "${await bind.mainGetApiServer()}/api/ab/peer/update/${profile.guid}";
      var headers = getHttpHeaders();
      headers['Content-Type'] = "application/json";
      final body = jsonEncode({"id": id, "note": note});
      final resp = await http.put(Uri.parse(api), headers: headers, body: body);
      final errMsg = _jsonDecodeActionResp(resp);
      if (errMsg.isNotEmpty) {
        BotToast.showText(contentColor: Colors.red, text: errMsg);
        return false;
      }
      return true;
    } catch (err) {
      debugPrint('changeNote err: ${err.toString()}');
      return false;
    }
  }

  Future<bool> _setPassword(Object bodyContent) async {
    try {
      final api =
          "${await bind.mainGetApiServer()}/api/ab/peer/update/${profile.guid}";
      var headers = getHttpHeaders();
      headers['Content-Type'] = "application/json";
      final body = jsonEncode(bodyContent);
      final resp = await http.put(Uri.parse(api), headers: headers, body: body);
      final errMsg = _jsonDecodeActionResp(resp);
      if (errMsg.isNotEmpty) {
        BotToast.showText(contentColor: Colors.red, text: errMsg);
        return false;
      }
      return true;
    } catch (err) {
      debugPrint('changeSharedPassword err: ${err.toString()}');
      return false;
    }
  }

  @override
  Future<bool> changePersonalHashPassword(String id, String hash) async {
    if (!personal) return false;
    final existing = peers.firstWhereOrNull((e) => e.id == id);
    if (existing == null) {
      if (hash.isEmpty) {
        return true;
      }
      final localPeer = await _loadLocalPeerMetadata(id, hash: hash);
      localPeer.hash = hash;
      final payload = _buildPersonalAbAddPayload(localPeer, hashOverride: hash);
      final errMsg = await addPeers([payload]);
      if (errMsg != null) {
        if (!isFull() && errMsg.toLowerCase().contains('exist')) {
          final updated = await _setPassword({"id": id, "hash": hash});
          if (!updated) return false;
        } else {
          debugPrint('changePersonalHashPassword addPeers err: $errMsg');
          return false;
        }
      }
      final idx = peers.indexWhere((e) => e.id == id);
      if (idx < 0) {
        peers.add(localPeer);
      } else {
        peers[idx].hash = hash;
      }
      await _persistPersonalAbAfterMutation();
      return true;
    }
    final ok = await _setPassword({"id": id, "hash": hash});
    if (ok) {
      existing.hash = hash;
      await _persistPersonalAbAfterMutation();
    }
    return ok;
  }

  @override
  Future<bool> changeSharedPassword(String id, String password) async {
    if (personal) return false;
    return await _setPassword({"id": id, "password": password});
  }

  @override
  Future<void> syncFromRecent(List<Peer> recents) async {
    bool uiUpdate = false;
    bool saveCache = false;
    final api =
        "${await bind.mainGetApiServer()}/api/ab/peer/update/${profile.guid}";
    var headers = getHttpHeaders();
    headers['Content-Type'] = "application/json";

    Future<bool> trySyncOnePeer(Peer p, Peer r) async {
      var map = Map<String, String>.fromEntries([]);
      final syncUsername = p.sameServer != true &&
          r.username.isNotEmpty &&
          p.username != r.username;
      if (syncUsername) {
        map['username'] = r.username;
      }
      final syncHostname = p.sameServer != true &&
          r.hostname.isNotEmpty &&
          p.hostname != r.hostname;
      if (syncHostname) {
        map['hostname'] = r.hostname;
      }
      final syncPlatform = p.sameServer != true &&
          r.platform.isNotEmpty &&
          p.platform != r.platform;
      if (syncPlatform) {
        map['platform'] = r.platform;
      }
      // Cloud password is authoritative: only migrate local hash when cloud hash is empty.
      final syncHash = personal && p.hash.isEmpty && r.hash.isNotEmpty;
      if (syncHash) {
        map['hash'] = r.hash;
      }
      if (map.isEmpty) {
        // no need to sync
        return false;
      }
      map['id'] = p.id;
      final body = jsonEncode(map);
      final resp = await http.put(Uri.parse(api), headers: headers, body: body);
      final errMsg = _jsonDecodeActionResp(resp);
      if (errMsg.isNotEmpty) {
        debugPrint('syncOnePeer errMsg: $errMsg');
        return false;
      }
      if (syncUsername) p.username = r.username;
      if (syncHostname) p.hostname = r.hostname;
      if (syncPlatform) p.platform = r.platform;
      if (syncHash) {
        p.hash = r.hash;
        saveCache = true;
      }
      uiUpdate = true;
      return true;
    }

    try {
      // Not add new peers because IDs that are not on the server can't be synced, then sync will happen every startup.
      for (var p in peers) {
        Peer? r = recents.firstWhereOrNull((e) => e.id == p.id);
        if (r != null) {
          await trySyncOnePeer(p, r);
        }
      }
      // Pull cannot be used for sync to avoid cyclic sync.
      if (Get.isRegistered<FFI>() &&
          uiUpdate &&
          gFFI.abModel.currentName.value == profile.name) {
        peers.refresh();
      }
      if (saveCache) {
        await _persistPersonalAbAfterMutation();
      }
    } catch (err) {
      debugPrint('syncFromRecent err: ${err.toString()}');
    }
  }

  @override
  Future<bool> deletePeers(List<String> ids) async {
    try {
      final api =
          "${await bind.mainGetApiServer()}/api/ab/peer/${profile.guid}";
      var headers = getHttpHeaders();
      headers['Content-Type'] = "application/json";
      final body = jsonEncode(ids);
      final resp =
          await http.delete(Uri.parse(api), headers: headers, body: body);
      final errMsg = _jsonDecodeActionResp(resp);
      if (errMsg.isNotEmpty) {
        BotToast.showText(contentColor: Colors.red, text: errMsg);
        return false;
      }
      return true;
    } catch (err) {
      debugPrint('deletePeers err: ${err.toString()}');
      return false;
    }
  }
// #endregion

// #region Tags
  @override
  Future<bool> addTags(
      List<String> tagList, Map<String, int> tagColorMap) async {
    try {
      final api =
          "${await bind.mainGetApiServer()}/api/ab/tag/add/${profile.guid}";
      var headers = getHttpHeaders();
      headers['Content-Type'] = "application/json";
      for (var t in tagList) {
        final body = jsonEncode({
          "name": t,
          "color": tagColorMap[t] ??
              str2color2(t, existing: tagColors.values.toList()).value,
        });
        final resp =
            await http.post(Uri.parse(api), headers: headers, body: body);
        final errMsg = _jsonDecodeActionResp(resp);
        if (errMsg.isNotEmpty) {
          BotToast.showText(contentColor: Colors.red, text: errMsg);
          return false;
        }
      }
      return true;
    } catch (err) {
      debugPrint('addTags err: ${err.toString()}');
      return false;
    }
  }

  @override
  Future<bool> renameTag(String oldTag, String newTag) async {
    if (tags.contains(newTag)) {
      BotToast.showText(
          contentColor: Colors.red, text: 'Tag $newTag already exists');
      return false;
    }
    try {
      final api =
          "${await bind.mainGetApiServer()}/api/ab/tag/rename/${profile.guid}";
      var headers = getHttpHeaders();
      headers['Content-Type'] = "application/json";
      final body = jsonEncode({
        "old": oldTag,
        "new": newTag,
      });
      final resp = await http.put(Uri.parse(api), headers: headers, body: body);
      final errMsg = _jsonDecodeActionResp(resp);
      if (errMsg.isNotEmpty) {
        BotToast.showText(contentColor: Colors.red, text: errMsg);
        return false;
      }
      return true;
    } catch (err) {
      debugPrint('renameTag err: ${err.toString()}');
      return false;
    }
  }

  @override
  Future<bool> setTagColor(String tag, Color color) async {
    try {
      final api =
          "${await bind.mainGetApiServer()}/api/ab/tag/update/${profile.guid}";
      var headers = getHttpHeaders();
      headers['Content-Type'] = "application/json";
      final body = jsonEncode({
        "name": tag,
        "color": color.value,
      });
      final resp = await http.put(Uri.parse(api), headers: headers, body: body);
      final errMsg = _jsonDecodeActionResp(resp);
      if (errMsg.isNotEmpty) {
        BotToast.showText(contentColor: Colors.red, text: errMsg);
        return false;
      }
      return true;
    } catch (err) {
      debugPrint('setTagColor err: ${err.toString()}');
      return false;
    }
  }

  @override
  Future<bool> deleteTag(String tag) async {
    try {
      final api = "${await bind.mainGetApiServer()}/api/ab/tag/${profile.guid}";
      var headers = getHttpHeaders();
      headers['Content-Type'] = "application/json";
      final body = jsonEncode([tag]);
      final resp =
          await http.delete(Uri.parse(api), headers: headers, body: body);
      final errMsg = _jsonDecodeActionResp(resp);
      if (errMsg.isNotEmpty) {
        BotToast.showText(contentColor: Colors.red, text: errMsg);
        return false;
      }
      return true;
    } catch (err) {
      debugPrint('deleteTag err: ${err.toString()}');
      return false;
    }
  }

// #endregion
}

// DummyAb is for current ab is null
class DummyAb extends BaseAb {
  @override
  bool isFull() {
    return false;
  }

  @override
  Future<String?> addPeers(List<Map<String, dynamic>> ps) async {
    return "dummpy";
  }

  @override
  Future<bool> addTags(
      List<String> tagList, Map<String, int> tagColorMap) async {
    return false;
  }

  @override
  bool canWrite() {
    return false;
  }

  @override
  bool fullControl() {
    return false;
  }

  @override
  Future<bool> changeAlias({required String id, required String alias}) async {
    return false;
  }

  @override
  Future<bool> changeNote({required String id, required String note}) async {
    return false;
  }

  @override
  Future<bool> changePersonalHashPassword(String id, String hash) async {
    return false;
  }

  @override
  Future<bool> changeSharedPassword(String id, String password) async {
    return false;
  }

  @override
  Future<bool> changeTagForPeers(List<String> ids, List tags) async {
    return false;
  }

  @override
  Future<bool> deletePeers(List<String> ids) async {
    return false;
  }

  @override
  Future<bool> deleteTag(String tag) async {
    return false;
  }

  @override
  String name() {
    return "dummpy";
  }

  @override
  Future<bool> pullAbImpl(String startToken, {quiet = false}) async {
    return false;
  }

  @override
  Future<bool> renameTag(String oldTag, String newTag) async {
    return false;
  }

  @override
  Future<bool> setTagColor(String tag, Color color) async {
    return false;
  }

  @override
  AbProfile? sharedProfile() {
    return null;
  }

  @override
  void setSharedProfile(AbProfile profile) {}

  @override
  Future<void> syncFromRecent(List<Peer> recents) async {}
}

Map<String, dynamic> _jsonDecodeRespMap(String body, int statusCode) {
  try {
    Map<String, dynamic> json = jsonDecode(body);
    return json;
  } catch (e) {
    final err = body.isNotEmpty && body.length < 128 ? body : e.toString();
    if (statusCode != 200) {
      throw 'HTTP $statusCode, $err';
    }
    throw err;
  }
}

List<dynamic> _jsonDecodeRespList(String body, int statusCode) {
  try {
    List<dynamic> json = jsonDecode(body);
    return json;
  } catch (e) {
    final err = body.isNotEmpty && body.length < 128 ? body : e.toString();
    if (statusCode != 200) {
      throw 'HTTP $statusCode, $err';
    }
    throw err;
  }
}

String _jsonDecodeActionResp(http.Response resp) {
  var errMsg = '';
  if (resp.statusCode == 200 && resp.body.isEmpty) {
    // ok
  } else {
    try {
      errMsg = jsonDecode(resp.body)['error'].toString();
    } catch (_) {}
    if (errMsg.isEmpty) {
      if (resp.statusCode != 200) {
        errMsg = 'HTTP ${resp.statusCode}';
      }
      if (resp.body.isNotEmpty) {
        if (errMsg.isNotEmpty) {
          errMsg += ', ';
        }
        errMsg += resp.body;
      }
      if (errMsg.isEmpty) {
        errMsg = "unknown error";
      }
    }
  }
  return errMsg;
}

// https://github.com/seanmonstar/reqwest/issues/838
void _setEmptyBody(Map<String, String> headers) {
  headers['Content-Length'] = '0';
}

Future<Peer> _loadLocalPeerMetadata(String id, {String hash = ''}) async {
  var username = '';
  var hostname = '';
  var platform = '';
  var alias = '';
  var resolvedHash = hash;

  void absorb(Peer p) {
    if (username.isEmpty && p.username.isNotEmpty) username = p.username;
    if (hostname.isEmpty && p.hostname.isNotEmpty) hostname = p.hostname;
    if (platform.isEmpty && p.platform.isNotEmpty) platform = p.platform;
    if (alias.isEmpty && p.alias.isNotEmpty) alias = p.alias;
    if (resolvedHash.isEmpty && p.hash.isNotEmpty) resolvedHash = p.hash;
  }

  if (Get.isRegistered<FFI>()) {
    final recent =
        gFFI.recentPeersModel.peers.firstWhereOrNull((e) => e.id == id);
    if (recent != null) absorb(recent);
    final fav = gFFI.favoritePeersModel.peers.firstWhereOrNull((e) => e.id == id);
    if (fav != null) absorb(fav);
  }

  try {
    final loadStr =
        await bind.mainLoadRecentPeersForAb(filter: jsonEncode([id]));
    if (loadStr.isNotEmpty) {
      final decoded = jsonDecode(loadStr);
      if (decoded is List) {
        for (final item in decoded) {
          if (item is Map) {
            final p = Peer.fromJson(
                item.map((k, v) => MapEntry(k.toString(), v)));
            if (p.id == id) {
              absorb(p);
              break;
            }
          }
        }
      }
    }
  } catch (_) {}

  if (username.isEmpty ||
      hostname.isEmpty ||
      platform.isEmpty ||
      alias.isEmpty) {
    try {
      final raw = bind.mainGetPeerSync(id: id);
      if (raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          final info = decoded['info'];
          if (info is Map) {
            if (username.isEmpty && info['username'] is String) {
              username = info['username'] as String;
            }
            if (hostname.isEmpty && info['hostname'] is String) {
              hostname = info['hostname'] as String;
            }
            if (platform.isEmpty && info['platform'] is String) {
              platform = info['platform'] as String;
            }
          }
          final options = decoded['options'];
          if (alias.isEmpty && options is Map && options['alias'] is String) {
            alias = options['alias'] as String;
          }
        }
      }
    } catch (_) {}
  }

  if (alias.isEmpty) {
    try {
      final optAlias = await bind.mainGetPeerOption(id: id, key: 'alias');
      if (optAlias.isNotEmpty) alias = optAlias;
    } catch (_) {}
  }

  return Peer.fromJson({
    'id': id,
    'hash': resolvedHash,
    'username': username,
    'hostname': hostname,
    'platform': platform,
    'alias': alias,
  });
}

Map<String, dynamic> _buildPersonalAbAddPayload(Peer peer,
    {String? hashOverride}) {
  final effectiveHash = hashOverride ?? peer.hash;
  return <String, dynamic>{
    'id': peer.id,
    if (peer.username.isNotEmpty) 'username': peer.username,
    if (peer.hostname.isNotEmpty) 'hostname': peer.hostname,
    if (peer.platform.isNotEmpty) 'platform': peer.platform,
    if (peer.alias.isNotEmpty) 'alias': peer.alias,
    if (effectiveHash.isNotEmpty) 'hash': effectiveHash,
    'tags': const <dynamic>[],
  };
}

Future<void> _syncPulledPersonalAbPeersToLocal(
  List<Peer> pulledPeers,
  String startToken, {
  Map<String, String> prevNonEmptyHashes = const {},
}) async {
  for (final p in pulledPeers) {
    if (!isCurrentUserToken(startToken)) return;
    if (p.id.isEmpty) continue;
    if (p.hash.isNotEmpty) {
      try {
        await bind.mainSetCommon(
          key: kCommonSyncPeerHashPassword,
          value: jsonEncode({'id': p.id, 'hash': p.hash}),
        );
      } catch (_) {
        // Ignore on web/test bindings that do not implement mainSetCommon.
      }
      if (Get.isRegistered<FFI>()) {
        for (final localPeer in gFFI.recentPeersModel.peers) {
          if (localPeer.id == p.id) {
            localPeer.hash = p.hash;
          }
        }
        for (final favPeer in gFFI.favoritePeersModel.peers) {
          if (favPeer.id == p.id) {
            favPeer.hash = p.hash;
          }
        }
      }
    } else if (prevNonEmptyHashes.containsKey(p.id)) {
      try {
        await bind.mainForgetPassword(id: p.id);
      } catch (_) {
        // Ignore on web/test bindings that do not implement mainForgetPassword.
      }
      if (Get.isRegistered<FFI>()) {
        for (final localPeer in gFFI.recentPeersModel.peers) {
          if (localPeer.id == p.id) {
            localPeer.hash = '';
          }
        }
        for (final favPeer in gFFI.favoritePeersModel.peers) {
          if (favPeer.id == p.id) {
            favPeer.hash = '';
          }
        }
      }
    }
  }
}

Future<void> forwardSyncPeerHashPasswordToMain(String id, String hash) async {
  try {
    await rustDeskWinManager.call(
      WindowType.Main,
      kWindowEventSyncPeerHashPassword,
      {'id': id, 'hash': hash},
    );
  } catch (e) {
    debugPrint('forwardSyncPeerHashPasswordToMain failed: $e');
  }
}

Future<bool> handleSyncPeerHashPasswordWindowCall(dynamic arguments) async {
  dynamic payload = arguments;
  if (payload is String && payload.isNotEmpty) {
    try {
      payload = jsonDecode(payload);
    } catch (_) {
      return false;
    }
  }
  if (payload is Map) {
    final rawId = payload['id'];
    final rawHash = payload['hash'];
    if (rawId != null && rawHash != null) {
      final id = rawId.toString();
      if (id.isNotEmpty) {
        return await gFFI.abModel
            .changePersonalHashPassword(id, rawHash.toString());
      }
    }
  }
  return false;
}
