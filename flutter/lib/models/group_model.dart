import 'package:flutter/widgets.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/hbbs/hbbs.dart';
import 'package:flutter_hbb/common/widgets/peers_view.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:get/get.dart';
import 'dart:convert';
import '../utils/http_service.dart' as http;
import 'user_model.dart' show isCurrentUserToken;

class GroupModel {
  final RxBool groupLoading = false.obs;
  final RxString groupLoadError = "".obs;
  final RxList<DeviceGroupPayload> deviceGroups = RxList.empty(growable: true);
  final RxList<UserPayload> users = RxList.empty(growable: true);
  final RxList<Peer> peers = RxList.empty(growable: true);
  final RxBool isSelectedDeviceGroup = false.obs;
  final RxString selectedAccessibleItemName = ''.obs;
  final RxString searchAccessibleItemNameText = ''.obs;
  WeakReference<FFI> parent;
  String _initializedSessionKey = '';
  bool get initialized => _initializedSessionKey.isNotEmpty &&
      _initializedSessionKey == gFFI.userModel.sessionKey;
  Future<void>? _pendingPull;
  var _cacheLoadOnceFlag = false;
  int? _statusCode;

  final Map<String, VoidCallback> _peerIdUpdateListeners = {};

  bool get emtpy => deviceGroups.isEmpty && users.isEmpty && peers.isEmpty;

  late final Peers peersModel;

  GroupModel(this.parent) {
    peersModel = Peers(
        name: PeersModelName.group,
        getInitPeers: () => peers,
        loadEvent: LoadEvent.group);
  }

  Future<void> pull({force = true, quiet = false}) async {
    final startToken = bind.mainGetLocalOption(key: 'access_token');
    if (startToken.isEmpty || bind.isDisableGroupPanel()) return;
    if (!gFFI.userModel.isLogin || gFFI.userModel.networkError.isNotEmpty) return;
    while (_pendingPull != null) {
      await _pendingPull;
      if (!isCurrentUserToken(startToken) || initialized) return;
    }
    if (!force && initialized) return;
    try {
      _pendingPull = _pullForSession(startToken, quiet: quiet);
      await _pendingPull;
    } finally {
      _pendingPull = null;
    }
  }

  Future<void> _pullForSession(String startToken, {required bool quiet}) async {
    final sessionKey = gFFI.userModel.sessionKeyForToken(startToken);
    if (sessionKey.isEmpty) return;
    if (!quiet) {
      groupLoading.value = true;
      groupLoadError.value = "";
    }
    try {
      final success = await _pull(startToken, sessionKey);
      if (gFFI.userModel.sessionKey != sessionKey) return;
      if (_statusCode == 401) {
        await gFFI.userModel.reset(resetOther: true);
        return;
      }
      if (success) {
        _initializedSessionKey = sessionKey;
        await _saveCache(startToken);
        _callbackPeerUpdate();
      }
      platformFFI.tryHandle({'name': LoadEvent.group});
    } catch (e) {
      print("pull accessibles error: $e");
    } finally {
      groupLoading.value = false;
    }
  }

  Future<bool> _pull(String startToken, String sessionKey) async {
    List<DeviceGroupPayload> tmpDeviceGroups = List.empty(growable: true);
    if (!await _getDeviceGroups(tmpDeviceGroups, startToken) ||
        !isCurrentUserToken(startToken)) return false;
    tmpDeviceGroups.sort((a, b) => a.name.compareTo(b.name));
    List<UserPayload> tmpUsers = List.empty(growable: true);
    if (!await _getUsers(tmpUsers, startToken) ||
        !isCurrentUserToken(startToken)) {
      return false;
    }
    List<Peer> tmpPeers = List.empty(growable: true);
    if (!await _getPeers(tmpPeers, startToken) ||
        gFFI.userModel.sessionKey != sessionKey) {
      return false;
    }
    deviceGroups.value = tmpDeviceGroups;
    // me first
    var index = tmpUsers
        .indexWhere((user) => user.name == gFFI.userModel.userName.value);
    if (index != -1) {
      var user = tmpUsers.removeAt(index);
      tmpUsers.insert(0, user);
    }
    users.value = tmpUsers;
    if (!users.any((u) => u.name == selectedAccessibleItemName.value) &&
        !deviceGroups.any((d) => d.name == selectedAccessibleItemName.value)) {
      selectedAccessibleItemName.value = '';
    }
    // recover online
    final oldOnlineIDs = peers.where((e) => e.online).map((e) => e.id).toList();
    peers.value = tmpPeers;
    peers
        .where((e) => oldOnlineIDs.contains(e.id))
        .map((e) => e.online = true)
        .toList();
    groupLoadError.value = '';
    return true;
  }

  Future<bool> _getDeviceGroups(
      List<DeviceGroupPayload> tmpDeviceGroups, String startToken) async {
    final api = "${await bind.mainGetApiServer()}/api/device-group/accessible";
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
        _statusCode = null;
        final resp = await http.get(uri, headers: getHttpHeaders());
        if (!isCurrentUserToken(startToken)) return false;
        _statusCode = resp.statusCode;
        Map<String, dynamic> json =
            _jsonDecodeResp(decode_http_response(resp), resp.statusCode);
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
              for (final user in data) {
                final u = DeviceGroupPayload.fromJson(user);
                int index = tmpDeviceGroups.indexWhere((e) => e.name == u.name);
                if (index < 0) {
                  tmpDeviceGroups.add(u);
                } else {
                  tmpDeviceGroups[index] = u;
                }
              }
            }
          }
        }
      } while (current * pageSize < total);
      return true;
    } catch (err) {
      if (!isCurrentUserToken(startToken)) return false;
      debugPrint('get accessible device groups: $err');
      if (_isAccessibleDevicesDisabledError(err)) {
        await _handleAccessiblePullError(err, startToken);
        return false;
      }
      // Older servers do not provide device groups. Continue to users and peers.
      final status = _statusCode;
      return status != null && status != 401 && status < 500;
    }
  }

  Future<bool> _getUsers(List<UserPayload> tmpUsers, String startToken) async {
    final api = "${await bind.mainGetApiServer()}/api/users";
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
              'accessible': '',
              'status': '1',
            });
        if (!isCurrentUserToken(startToken)) return false;
        _statusCode = null;
        final resp = await http.get(uri, headers: getHttpHeaders());
        if (!isCurrentUserToken(startToken)) return false;
        _statusCode = resp.statusCode;
        Map<String, dynamic> json =
            _jsonDecodeResp(decode_http_response(resp), resp.statusCode);
        if (json.containsKey('error')) {
          if (json['error'] == 'Admin required!' ||
              json['error']
                  .toString()
                  .contains('ambiguous column name: status')) {
            throw translate('upgrade_rustdesk_server_pro_to_{1.1.10}_tip');
          } else {
            throw json['error'];
          }
        }
        if (resp.statusCode != 200) {
          throw 'HTTP ${resp.statusCode}';
        }
        if (json.containsKey('total')) {
          if (total == 0) total = json['total'];
          if (json.containsKey('data')) {
            final data = json['data'];
            if (data is List) {
              for (final user in data) {
                final u = UserPayload.fromJson(user);
                int index = tmpUsers.indexWhere((e) => e.name == u.name);
                if (index < 0) {
                  tmpUsers.add(u);
                } else {
                  tmpUsers[index] = u;
                }
              }
            }
          }
        }
      } while (current * pageSize < total);
      return true;
    } catch (err) {
      if (!isCurrentUserToken(startToken)) return false;
      debugPrint('get accessible users: $err');
      await _handleAccessiblePullError(err, startToken);
    }
    return false;
  }

  Future<bool> _getPeers(List<Peer> tmpPeers, String startToken) async {
    try {
      final api = "${await bind.mainGetApiServer()}/api/peers";
      var uri0 = Uri.parse(api);
      final pageSize = 100;
      var total = 0;
      int current = 0;
      do {
        current += 1;
        var queryParameters = {
          'current': current.toString(),
          'pageSize': pageSize.toString(),
          'accessible': '',
          'status': '1',
        };
        var uri = Uri(
            scheme: uri0.scheme,
            host: uri0.host,
            path: uri0.path,
            port: uri0.port,
            queryParameters: queryParameters);
        if (!isCurrentUserToken(startToken)) return false;
        _statusCode = null;
        final resp = await http.get(uri, headers: getHttpHeaders());
        if (!isCurrentUserToken(startToken)) return false;
        _statusCode = resp.statusCode;

        Map<String, dynamic> json =
            _jsonDecodeResp(decode_http_response(resp), resp.statusCode);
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
              for (final p in data) {
                final peerPayload = PeerPayload.fromJson(p);
                final peer = PeerPayload.toPeer(peerPayload);
                int index = tmpPeers.indexWhere((e) => e.id == peer.id);
                if (index < 0) {
                  tmpPeers.add(peer);
                } else {
                  tmpPeers[index] = peer;
                }
              }
            }
          }
        }
      } while (current * pageSize < total);
      return true;
    } catch (err) {
      if (!isCurrentUserToken(startToken)) return false;
      debugPrint('get accessible peers: $err');
      await _handleAccessiblePullError(err, startToken);
    }
    return false;
  }

  Map<String, dynamic> _jsonDecodeResp(String body, int statusCode) {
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

  Future<void> _saveCache(String startToken) async {
    try {
      final map = (<String, dynamic>{
        "access_token": startToken,
        "device_groups": deviceGroups.map((e) => e.toGroupCacheJson()).toList(),
        "users": users.map((e) => e.toGroupCacheJson()).toList(),
        'peers': peers.map((e) => e.toGroupCacheJson()).toList()
      });
      await bind.mainSaveGroup(json: jsonEncode(map));
    } catch (e) {
      debugPrint('group save:$e');
    }
  }

  Future<void> loadCache() async {
    try {
      if (_cacheLoadOnceFlag || groupLoading.value || initialized) return;
      _cacheLoadOnceFlag = true;
      final access_token = bind.mainGetLocalOption(key: 'access_token');
      if (access_token.isEmpty) return;
      final cache = await bind.mainLoadGroup();
      if (!isCurrentUserToken(access_token) || groupLoading.value || initialized) {
        return;
      }
      final data = jsonDecode(cache);
      if (data == null || data['access_token'] != access_token) return;
      deviceGroups.clear();
      users.clear();
      peers.clear();
      if (data['device_groups'] is List) {
        for (var u in data['device_groups']) {
          deviceGroups.add(DeviceGroupPayload.fromJson(u));
        }
      }
      if (data['users'] is List) {
        for (var u in data['users']) {
          users.add(UserPayload.fromJson(u));
        }
      }
      if (data['peers'] is List) {
        for (final peer in data['peers']) {
          peers.add(Peer.fromJson(peer));
        }
        _callbackPeerUpdate();
      }
    } catch (e) {
      debugPrint("load group cache: $e");
    }
  }

  Future<void> reset() async {
    _initializedSessionKey = '';
    groupLoadError.value = '';
    deviceGroups.clear();
    users.clear();
    peers.clear();
    selectedAccessibleItemName.value = '';
    await bind.mainClearGroup();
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

  bool _isAccessibleDevicesDisabledError(Object error) {
    final status = _statusCode;
    return status != null &&
        status >= 400 &&
        status < 500 &&
        status != 401 &&
        error is String &&
        error.toLowerCase().contains('retrieving accessible devices is disabled');
  }

  Future<void> _handleAccessiblePullError(Object error, String startToken) async {
    groupLoadError.value =
        '${translate('pull_group_failed_tip')}: ${translate(error.toString())}';
    if (_isAccessibleDevicesDisabledError(error) &&
        isCurrentUserToken(startToken)) {
      users.clear();
      peers.clear();
      deviceGroups.clear();
      await _saveCache(startToken);
      _callbackPeerUpdate();
    }
  }
}
