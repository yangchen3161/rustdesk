import 'dart:async';
import 'dart:io';

import 'package:auto_size_text_field/auto_size_text_field.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/widgets/connection_page_title.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:flutter_hbb/models/peer_model.dart';

import '../../common.dart';
import '../../common/widgets/peer_tab_page.dart';
import '../../common/widgets/autocomplete.dart';
import '../../consts.dart';
import '../../models/model.dart';
import '../../models/platform_model.dart';
import '../peer_transfer.dart';
import '../widgets/mobile_home_peers.dart';
import 'home_page.dart';

/// Connection page for connecting to a remote peer.
class ConnectionPage extends StatefulWidget implements PageShape {
  ConnectionPage({Key? key, required this.appBarActions}) : super(key: key);

  @override
  final icon = const Icon(Icons.connected_tv);

  @override
  final title = translate("Connection");

  @override
  final List<Widget> appBarActions;

  @override
  State<ConnectionPage> createState() => ConnectionPageState();
}

/// State for the connection page.
class ConnectionPageState extends State<ConnectionPage> {
  /// Controller for the id input bar (Web / non-mobile layout).
  final _idController = IDTextEditingController();
  final RxBool _idEmpty = true.obs;

  final FocusNode _idFocusNode = FocusNode();
  final TextEditingController _idEditingController = TextEditingController();

  final AllPeersLoader _allPeersLoader = AllPeersLoader();

  StreamSubscription? _uniLinksSubscription;

  // https://github.com/flutter/flutter/issues/157244
  Iterable<Peer> _autocompleteOpts = [];

  ConnectionPageState() {
    if (!isWeb) _uniLinksSubscription = listenUniLinks();
    if (!isMobile) {
      _idController.addListener(() {
        _idEmpty.value = _idController.text.isEmpty;
      });
      Get.put<IDTextEditingController>(_idController);
    }
  }

  @override
  void initState() {
    super.initState();
    if (!isMobile) {
      _allPeersLoader.init(setState);
      _idFocusNode.addListener(onFocusChanged);
      if (_idController.text.isEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) async {
          final lastRemoteId = await bind.mainGetLastRemoteId();
          if (lastRemoteId != _idController.id) {
            setState(() {
              _idController.id = lastRemoteId;
            });
          }
        });
      }
      Get.put<TextEditingController>(_idEditingController);
    }
  }

  /// Builds a [TransferPeer] describing this device itself so exported lists
  /// include the current device's ID for controlling it from other devices.
  Future<TransferPeer?> _buildSelfTransferPeer() async {
    final myId = normalizePeerId(await bind.mainGetMyId());
    if (myId.isEmpty) return null;
    var host = '';
    try {
      host = Platform.localHostname.replaceAll(RegExp(r'\.local$'), '').trim();
    } catch (_) {}
    if (host.isEmpty || host.toLowerCase() == 'localhost') {
      host = isIOS ? 'iPhone' : 'Android';
    }
    return TransferPeer(
      id: myId,
      alias: host,
      hostname: host,
      platform: isIOS ? kPeerPlatformMacOS : kPeerPlatformAndroid,
      fav: false,
    );
  }

  Future<PeerExportSummary?> _exportPeersToClipboard(
      BuildContext sheetContext) async {
    final isZh = Localizations.maybeLocaleOf(sheetContext)
            ?.languageCode
            .toLowerCase()
            .startsWith('zh') ??
        (translate('Connect') == '连接');
    final selfPeer = await _buildSelfTransferPeer();
    final favs = (await bind.mainGetFav()).toSet();
    final ab = gFFI.abModel;
    final group = gFFI.groupModel;
    final exportList = buildExportPeerList(
      favoriteIds: favs,
      accountPeers: [
        if (gFFI.userModel.isLogin && !bind.isDisableAb() && ab.listInitialized)
          for (final book in ab.addressbooks.values)
            if (book.initialized) ...book.peers,
        if (gFFI.userModel.isLogin &&
            !bind.isDisableGroupPanel() &&
            group.initialized)
          for (final peer in group.peers)
            if (peer.loginName.trim().isNotEmpty ||
                peer.device_group_name.trim().isNotEmpty)
              peer,
      ],
      favPeers: gFFI.favoritePeersModel.peers,
      recentPeers: gFFI.recentPeersModel.peers,
      importedPeers: MobileImportedPeersStore.load(),
      selfDevice: selfPeer,
    );
    if (exportList.isEmpty) {
      showToast(isZh ? '暂无可导出的设备' : 'No devices to export');
      return null;
    }
    final encoded = encodePeerTransferList(exportList);
    await Clipboard.setData(ClipboardData(text: encoded));
    final includedSelfId = (selfPeer != null &&
            exportList.any((p) => p.id == selfPeer.id))
        ? selfPeer.id
        : null;
    return PeerExportSummary(
      totalCount: exportList.length,
      favCount: exportList.where((p) => p.fav).length,
      includedSelfId: includedSelfId,
    );
  }

  Future<PeerImportPlan?> _loadImportFromClipboard(
      BuildContext sheetContext) async {
    final isZh = Localizations.maybeLocaleOf(sheetContext)
            ?.languageCode
            .toLowerCase()
            .startsWith('zh') ??
        (translate('Connect') == '连接');
    final clipData = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = clipData?.text ?? '';
    if (raw.trim().isEmpty) {
      showToast(isZh ? '剪贴板为空，请先复制导出字符串' : 'Clipboard is empty');
      return null;
    }
    final parsed = decodePeerTransferList(raw);
    if (parsed == null || parsed.isEmpty) {
      showToast(isZh
          ? '剪贴板中未识别到有效的 KapiDesk 设备列表'
          : 'No valid KapiDesk device list in clipboard');
      return null;
    }
    final selfId = normalizePeerId(await bind.mainGetMyId());
    final existingFavIds = (await bind.mainGetFav()).toSet();
    final imported = MobileImportedPeersStore.load();
    for (final p in imported) {
      if (p.fav) existingFavIds.add(p.id);
    }
    final existingPeers = <Peer>[
      ...gFFI.favoritePeersModel.peers,
      ...gFFI.recentPeersModel.peers,
      for (final p in imported) p.toPeer(),
    ];
    final plan = buildPeerImportPlan(
      incoming: parsed,
      existingPeers: existingPeers,
      existingFavIds: existingFavIds,
      selfId: selfId,
    );
    if (plan.isEmpty) {
      showToast(
        plan.skippedSelfCount > 0
            ? (isZh ? '列表中仅有本机 ID，已自动跳过' : 'Only this device ID found; skipped')
            : (isZh ? '没有可导入的设备' : 'No devices to import'),
      );
      return null;
    }
    return plan;
  }

  Future<void> _confirmImportPlan(PeerImportPlan plan) async {
    await MobileImportedPeersStore.applyImportPlan(plan);
  }

  /// Opens the mobile "New Remote Connection" bottom sheet with the last
  /// manually-entered remote ID preserved until explicitly cleared.
  Future<void> showNewConnectionSheet(BuildContext sheetContext) async {
    final savedDraft =
        bind.getLocalFlutterOption(k: kOptionMobileManualRemoteIdDraft);
    final result = await showModalBottomSheet<MobileConnectionSheetResult>(
      context: sheetContext,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) {
        return MobileNewConnectionSheet(
          initialDraftId: savedDraft,
          onDraftChanged: (rawId) {
            bind.setLocalFlutterOption(
              k: kOptionMobileManualRemoteIdDraft,
              v: rawId,
            );
          },
          onConnect: (rawId) {
            bind.setLocalFlutterOption(
              k: kOptionMobileManualRemoteIdDraft,
              v: rawId,
            );
            if (mounted) {
              connect(context, rawId);
            }
          },
          onExportPeers: () => _exportPeersToClipboard(sheetContext),
          onLoadImportFromClipboard: () =>
              _loadImportFromClipboard(sheetContext),
          onConfirmImport: _confirmImportPlan,
        );
      },
    );
    if (!mounted || result == null) return;
    if (result.exportSummary != null) {
      await showDialog<void>(
        context: context,
        builder: (_) =>
            MobilePeerExportResultDialog(summary: result.exportSummary!),
      );
    } else if (result.importCompletedPlan != null) {
      await showDialog<void>(
        context: context,
        builder: (_) =>
            MobilePeerImportResultDialog(plan: result.importCompletedPlan!),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    Provider.of<FfiModel>(context);
    if (isMobile) {
      return Column(
        children: [
          if (!bind.isCustomClient() && !isIOS)
            Obx(() => _buildUpdateUI(stateGlobal.updateUrl.value)),
          Expanded(
            child: MobileHomePeersBody(
              onTapNewConnection: () => showNewConnectionSheet(context),
            ),
          ),
        ],
      );
    }
    return CustomScrollView(
      slivers: [
        SliverList(
            delegate: SliverChildListDelegate([
          if (!bind.isCustomClient() && !isIOS)
            Obx(() => _buildUpdateUI(stateGlobal.updateUrl.value)),
          _buildRemoteIDTextField(),
        ])),
        SliverFillRemaining(
          hasScrollBody: true,
          child: PeerTabPage(),
        )
      ],
    ).marginOnly(top: 2, left: 10, right: 10);
  }

  /// Callback for the connect button.
  /// Connects to the selected peer.
  void onConnect() {
    var id = _idController.id;
    connect(context, id);
  }

  void onFocusChanged() {
    _idEmpty.value = _idEditingController.text.isEmpty;
    if (_idFocusNode.hasFocus) {
      if (_allPeersLoader.needLoad) {
        _allPeersLoader.getAllPeers();
      }

      final textLength = _idEditingController.value.text.length;
      // Select all to facilitate removing text, just following the behavior of address input of chrome.
      _idEditingController.selection =
          TextSelection(baseOffset: 0, extentOffset: textLength);
    }
  }

  /// UI for software update.
  /// If _updateUrl] is not empty, shows a button to update the software.
  Widget _buildUpdateUI(String updateUrl) {
    return updateUrl.isEmpty
        ? const SizedBox(height: 0)
        : InkWell(
            onTap: () async {
              final url = 'https://rustdesk.com/download';
              // https://pub.dev/packages/url_launcher#configuration
              // https://developer.android.com/training/package-visibility/use-cases#open-urls-custom-tabs
              //
              // `await launchUrl(Uri.parse(url))` can also run if skip
              // 1. The following check
              // 2. `<action android:name="android.support.customtabs.action.CustomTabsService" />` in AndroidManifest.xml
              //
              // But it is better to add the check.
              await launchUrl(Uri.parse(url));
            },
            child: Container(
                alignment: AlignmentDirectional.center,
                width: double.infinity,
                color: Colors.pinkAccent,
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(translate('Download new version'),
                    style: const TextStyle(
                        color: Colors.white, fontWeight: FontWeight.bold))));
  }

  /// UI for the remote ID TextField.
  /// Search for a peer and connect to it if the id exists.
  Widget _buildRemoteIDTextField() {
    final w = SizedBox(
      height: 84,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
        child: Ink(
          decoration: BoxDecoration(
            color: Theme.of(context).cardColor,
            borderRadius: BorderRadius.all(Radius.circular(13)),
          ),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Container(
                  padding: const EdgeInsets.only(left: 16, right: 16),
                  child: RawAutocomplete<Peer>(
                    optionsBuilder: (TextEditingValue textEditingValue) {
                      if (textEditingValue.text == '') {
                        _autocompleteOpts = const Iterable<Peer>.empty();
                      } else if (_allPeersLoader.peers.isEmpty &&
                          !_allPeersLoader.isPeersLoaded) {
                        Peer emptyPeer = Peer(
                          id: '',
                          username: '',
                          hostname: '',
                          alias: '',
                          platform: '',
                          tags: [],
                          hash: '',
                          password: '',
                          forceAlwaysRelay: false,
                          rdpPort: '',
                          rdpUsername: '',
                          loginName: '',
                          device_group_name: '',
                          note: '',
                        );
                        _autocompleteOpts = [emptyPeer];
                      } else {
                        String textWithoutSpaces =
                            textEditingValue.text.replaceAll(" ", "");
                        if (int.tryParse(textWithoutSpaces) != null) {
                          textEditingValue = TextEditingValue(
                            text: textWithoutSpaces,
                            selection: textEditingValue.selection,
                          );
                        }
                        String textToFind = textEditingValue.text.toLowerCase();

                        _autocompleteOpts = _allPeersLoader.peers
                            .where((peer) =>
                                peer.id.toLowerCase().contains(textToFind) ||
                                peer.username
                                    .toLowerCase()
                                    .contains(textToFind) ||
                                peer.hostname
                                    .toLowerCase()
                                    .contains(textToFind) ||
                                peer.alias.toLowerCase().contains(textToFind))
                            .toList();
                        _allPeersLoader.queryOnlines(_autocompleteOpts);
                      }
                      return _autocompleteOpts;
                    },
                    focusNode: _idFocusNode,
                    textEditingController: _idEditingController,
                    fieldViewBuilder: (BuildContext context,
                        TextEditingController fieldTextEditingController,
                        FocusNode fieldFocusNode,
                        VoidCallback onFieldSubmitted) {
                      updateTextAndPreserveSelection(
                          fieldTextEditingController, _idController.text);
                      return AutoSizeTextField(
                        controller: fieldTextEditingController,
                        focusNode: fieldFocusNode,
                        minFontSize: 18,
                        autocorrect: false,
                        enableSuggestions: false,
                        keyboardType: TextInputType.visiblePassword,
                        // keyboardType: TextInputType.number,
                        onChanged: (String text) {
                          _idController.id = text;
                        },
                        style: const TextStyle(
                          fontFamily: 'WorkSans',
                          fontWeight: FontWeight.bold,
                          fontSize: 30,
                          color: MyTheme.idColor,
                        ),
                        decoration: InputDecoration(
                          labelText: translate('Remote ID'),
                          // hintText: 'Enter your remote ID',
                          border: InputBorder.none,
                          helperStyle: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 16,
                            color: MyTheme.darkGray,
                          ),
                          labelStyle: const TextStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 16,
                            letterSpacing: 0.2,
                            color: MyTheme.darkGray,
                          ),
                        ),
                        inputFormatters: [IDTextInputFormatter()],
                        onSubmitted: (_) {
                          onConnect();
                        },
                      );
                    },
                    onSelected: (option) {
                      setState(() {
                        _idController.id = option.id;
                        FocusScope.of(context).unfocus();
                      });
                    },
                    optionsViewBuilder: (BuildContext context,
                        AutocompleteOnSelected<Peer> onSelected,
                        Iterable<Peer> options) {
                      options = _autocompleteOpts;
                      double maxHeight = options.length * 50;
                      if (options.length == 1) {
                        maxHeight = 52;
                      } else if (options.length == 3) {
                        maxHeight = 146;
                      } else if (options.length == 4) {
                        maxHeight = 193;
                      }
                      maxHeight = maxHeight.clamp(0, 200);
                      return Align(
                          alignment: Alignment.topLeft,
                          child: Container(
                              decoration: BoxDecoration(
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black.withOpacity(0.3),
                                    blurRadius: 5,
                                    spreadRadius: 1,
                                  ),
                                ],
                              ),
                              child: ClipRRect(
                                  borderRadius: BorderRadius.circular(5),
                                  child: Material(
                                      elevation: 4,
                                      child: ConstrainedBox(
                                          constraints: BoxConstraints(
                                            maxHeight: maxHeight,
                                            maxWidth: 320,
                                          ),
                                          child: _allPeersLoader
                                                      .peers.isEmpty &&
                                                  !_allPeersLoader.isPeersLoaded
                                              ? Container(
                                                  height: 80,
                                                  child: Center(
                                                      child:
                                                          CircularProgressIndicator(
                                                    strokeWidth: 2,
                                                  )))
                                              : ListView(
                                                  padding:
                                                      EdgeInsets.only(top: 5),
                                                  children: options
                                                      .map((peer) =>
                                                          AutocompletePeerTile(
                                                              onSelect: () =>
                                                                  onSelected(
                                                                      peer),
                                                              peer: peer))
                                                      .toList(),
                                                ))))));
                    },
                  ),
                ),
              ),
              Obx(() => Offstage(
                    offstage: _idEmpty.value,
                    child: IconButton(
                        onPressed: () {
                          setState(() {
                            _idController.clear();
                          });
                        },
                        icon: Icon(Icons.clear, color: MyTheme.darkGray)),
                  )),
              SizedBox(
                width: 60,
                height: 60,
                child: IconButton(
                  icon: const Icon(Icons.arrow_forward,
                      color: MyTheme.darkGray, size: 45),
                  onPressed: onConnect,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    final child = Column(children: [
      if (isWebDesktop)
        getConnectionPageTitle(context, true)
            .marginOnly(bottom: 10, top: 15, left: 12),
      w
    ]);
    return Align(
        alignment: Alignment.topCenter,
        child: Container(constraints: kMobilePageConstraints, child: child));
  }

  @override
  void dispose() {
    _uniLinksSubscription?.cancel();
    _idController.dispose();
    if (!isMobile) {
      _idFocusNode.removeListener(onFocusChanged);
      _allPeersLoader.clear();
      if (Get.isRegistered<IDTextEditingController>()) {
        Get.delete<IDTextEditingController>();
      }
      if (Get.isRegistered<TextEditingController>()) {
        Get.delete<TextEditingController>();
      }
    }
    _idFocusNode.dispose();
    _idEditingController.dispose();
    super.dispose();
  }
}
