import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_gpu_texture_renderer/flutter_gpu_texture_renderer.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:get/get.dart';

import '../../common.dart';
import './platform_model.dart';

import 'package:texture_rgba_renderer/texture_rgba_renderer.dart'
    if (dart.library.html) 'package:flutter_hbb/web/texture_rgba_renderer.dart';

class _PixelbufferTexture {
  int _textureKey = -1;
  int _display = 0;
  SessionID? _sessionId;
  bool _destroying = false;
  int? _id;

  final textureRenderer = TextureRgbaRenderer();

  int get display => _display;

  create(int d, SessionID sessionId, FFI ffi) {
    _display = d;
    _textureKey = bind.getNextTextureKey();
    _sessionId = sessionId;

    textureRenderer.createTexture(_textureKey).then((id) async {
      _id = id;
      if (id != -1) {
        ffi.textureModel.setRgbaTextureId(display: d, id: id);
        final ptr = await textureRenderer.getTexturePtr(_textureKey);
        platformFFI.registerPixelbufferTexture(sessionId, display, ptr);
        debugPrint(
            "create pixelbuffer texture: peerId: ${ffi.id} display:$_display, textureId:$id, texturePtr:$ptr");
      }
    });
  }

  destroy(bool unregisterTexture, FFI ffi) async {
    if (!_destroying && _textureKey != -1 && _sessionId != null) {
      _destroying = true;
      if (unregisterTexture) {
        platformFFI.registerPixelbufferTexture(_sessionId!, display, 0);
        // sleep for a while to avoid the texture is used after it's unregistered.
        await Future.delayed(Duration(milliseconds: 100));
      }
      await textureRenderer.closeTexture(_textureKey);
      _textureKey = -1;
      _destroying = false;
      debugPrint(
          "destroy pixelbuffer texture: peerId: ${ffi.id} display:$_display, textureId:$_id");
    }
  }
}

class _GpuTexture {
  int _textureId = -1;
  SessionID? _sessionId;
  final support = bind.mainHasGpuTextureRender();
  bool _destroying = false;
  int _display = 0;
  int? _id;
  int? _output;

  int get display => _display;

  final gpuTextureRenderer = FlutterGpuTextureRenderer();

  _GpuTexture();

  create(int d, SessionID sessionId, FFI ffi) {
    if (support) {
      _sessionId = sessionId;
      _display = d;

      gpuTextureRenderer.registerTexture().then((id) async {
        _id = id;
        if (id != null) {
          _textureId = id;
          ffi.textureModel.setGpuTextureId(display: d, id: id);
          final output = await gpuTextureRenderer.output(id);
          _output = output;
          if (output != null) {
            platformFFI.registerGpuTexture(sessionId, d, output);
          }
          debugPrint(
              "create gpu texture: peerId: ${ffi.id} display:$_display, textureId:$id, output:$output");
        }
      }, onError: (err) {
        debugPrint("Failed to register gpu texture:$err");
      });
    }
  }

  destroy(bool unregisterTexture, FFI ffi) async {
    // must stop texture render, render unregistered texture cause crash
    if (!_destroying && support && _sessionId != null && _textureId != -1) {
      _destroying = true;
      if (unregisterTexture) {
        platformFFI.registerGpuTexture(_sessionId!, _display, 0);
        // sleep for a while to avoid the texture is used after it's unregistered.
        await Future.delayed(Duration(milliseconds: 100));
      }
      await gpuTextureRenderer.unregisterTexture(_textureId);
      _textureId = -1;
      _destroying = false;
      debugPrint(
          "destroy gpu texture: peerId: ${ffi.id} display:$_display, textureId:$_id, output:$_output");
    }
  }
}

class _Control {
  RxInt textureID = (-1).obs;

  int _rgbaTextureId = -1;
  int get rgbaTextureId => _rgbaTextureId;
  int _gpuTextureId = -1;
  int get gpuTextureId => _gpuTextureId;
  bool _isGpuTexture = false;
  bool get isGpuTexture => _isGpuTexture;

  setTextureType({bool gpuTexture = false}) {
    _isGpuTexture = gpuTexture;
    textureID.value = _isGpuTexture ? gpuTextureId : rgbaTextureId;
  }

  setRgbaTextureId(int id) {
    _rgbaTextureId = id;
    textureID.value = _isGpuTexture ? gpuTextureId : rgbaTextureId;
  }

  setGpuTextureId(int id) {
    _gpuTextureId = id;
    textureID.value = _isGpuTexture ? gpuTextureId : rgbaTextureId;
  }
}

class _MobileGpuTexture {
  static const MethodChannel _channel =
      MethodChannel('com.orbilume.lumedesk/video_texture');

  int _handle = 0;
  int _textureId = -1;
  int _display = 0;
  late SessionID _sessionId;
  Future<void>? _decoderDrain;

  Future<void> create(
      int d, SessionID sessionId, FFI ffi, int generation,
      {bool deferPublish = false}) async {
    _display = d;
    _sessionId = sessionId;
    try {
      final res =
          await _channel.invokeMapMethod<String, dynamic>('createTexture');
      final tid = (res?['textureId'] as num?)?.toInt() ?? -1;
      final handle = (res?['handle'] as num?)?.toInt() ?? 0;
      if (generation != ffi.textureModel._mobileRecreateGen ||
          ffi.closed ||
          tid < 0 ||
          handle == 0) {
        if (handle != 0) {
          await _channel.invokeMethod('disposeTexture', {'handle': handle});
        }
        return;
      }
      _handle = handle;
      _textureId = tid;
      if (!deferPublish) ffi.textureModel.setMobileTextureId(tid);
      ffi.textureModel.setGpuTextureId(display: d, id: tid);
      if (isIOS) {
        ffi.textureModel.setRgbaTextureId(display: d, id: tid);
      }
      platformFFI.registerGpuTexture(sessionId, d, handle);
      debugPrint(
          'create mobile gpu texture: peerId: ${ffi.id} display:$_display, textureId:$tid, handle:$handle');
    } catch (e) {
      debugPrint('Failed to create mobile gpu texture: $e');
    }
  }

  void unregister() {
    if (_handle == 0 || _decoderDrain != null) return;
    platformFFI.registerGpuTexture(_sessionId, _display, 0);
    _decoderDrain = Future<void>.delayed(const Duration(milliseconds: 50));
  }

  Future<void> destroy(bool unregisterTexture) async {
    if (unregisterTexture) unregister();
    final handle = _handle;
    _handle = 0;
    if (handle != 0) {
      await _decoderDrain;
      try {
        await _channel.invokeMethod('disposeTexture', {'handle': handle});
      } catch (e) {
        debugPrint('Failed to dispose mobile gpu texture: $e');
      }
    }
  }
}

class TextureModel {
  final WeakReference<FFI> parent;
  final Map<int, _Control> _control = {};
  final Map<int, _PixelbufferTexture> _pixelbufferRenderTextures = {};
  final Map<int, _GpuTexture> _gpuRenderTextures = {};
  _MobileGpuTexture? _mobileRenderTexture;
  _MobileGpuTexture? _retiringMobileTexture;
  int _mobileRecreateGen = 0;
  final RxInt mobileTextureId = (-1).obs;

  TextureModel(this.parent);

  Future<void> requestFreshMobileGpuFrame(int display) async {
    final ffi = parent.target;
    if (ffi == null || ffi.closed) return;
    final old = _mobileRenderTexture;
    if (defaultTargetPlatform == TargetPlatform.android && old != null) {
      final generation = ++_mobileRecreateGen;
      final replacement = _MobileGpuTexture();
      _mobileRenderTexture = replacement;
      // Keep the last painted surface alive after detaching it from the decoder.
      if (old._handle != 0 && mobileTextureId.value == old._textureId) {
        old.unregister();
        _retiringMobileTexture = old;
      } else {
        old.destroy(true); // An unpublished allocation was superseded.
      }
      await replacement.create(display, ffi.sessionId, ffi, generation,
          deferPublish: true);
      if (generation != _mobileRecreateGen || ffi.closed) return;
    } else if (defaultTargetPlatform == TargetPlatform.iOS) {
      final target =
          ffi.ffiModel.pi.tryGetDisplayIfNotAllDisplay(display: display);
      if (target != null && target.width > 0 && target.height > 0) {
        // Even unchanged dimensions rearm the native render-type notification.
        await bind.sessionSetSize(
          sessionId: ffi.sessionId,
          display: display,
          width: target.width,
          height: target.height,
        );
        if (ffi.closed) return;
      }
    }
    await bind.sessionRefresh(sessionId: ffi.sessionId, display: display);
  }

  Future<void> _disposeMobileTexture(bool unregister) async {
    ++_mobileRecreateGen;
    final texture = _mobileRenderTexture;
    _mobileRenderTexture = null;
    setMobileTextureId(-1);
    final retiring = releaseRetiredMobileTexture();
    await texture?.destroy(unregister);
    await retiring;
  }

  void commitPendingMobileGpuTexture(int display) {
    final texture = _mobileRenderTexture;
    if (texture == null ||
        texture._handle == 0 ||
        texture._textureId == mobileTextureId.value) return;
    setMobileTextureId(texture._textureId);
    releaseRetiredMobileTexture();
  }

  Future<void>? releaseRetiredMobileTexture() {
    final retired = _retiringMobileTexture;
    if (retired == null) return null;
    _retiringMobileTexture = null;
    if (mobileTextureId.value == retired._textureId) setMobileTextureId(-1);
    return retired.destroy(false);
  }

  void setMobileTextureId(int id) {
    mobileTextureId.value = id;
  }

  setTextureType({required int display, required bool gpuTexture}) {
    debugPrint("setTextureType: display=$display, isGpuTexture=$gpuTexture");
    ensureControl(display);
    _control[display]?.setTextureType(gpuTexture: gpuTexture);
    // For versions that do not support multiple displays, the display parameter is always 0, need set type of current display
    final ffi = parent.target;
    if (ffi == null) return;
    if (!ffi.ffiModel.pi.isSupportMultiDisplay) {
      final currentDisplay = CurrentDisplayState.find(ffi.id).value;
      if (currentDisplay != display) {
        debugPrint(
            "setTextureType: currentDisplay=$currentDisplay, isGpuTexture=$gpuTexture");
        ensureControl(currentDisplay);
        _control[currentDisplay]?.setTextureType(gpuTexture: gpuTexture);
      }
    }
  }

  setRgbaTextureId({required int display, required int id}) {
    ensureControl(display);
    _control[display]?.setRgbaTextureId(id);
  }

  setGpuTextureId({required int display, required int id}) {
    ensureControl(display);
    _control[display]?.setGpuTextureId(id);
  }

  RxInt getTextureId(int display) {
    ensureControl(display);
    return _control[display]!.textureID;
  }

  updateCurrentDisplay(int curDisplay) {
    if (isWeb) return;
    final ffi = parent.target;
    if (ffi == null) return;
    if (isMobile) {
      if (_mobileRenderTexture == null) {
        final mobileTex = _MobileGpuTexture();
        _mobileRenderTexture = mobileTex;
        mobileTex.create(0, ffi.sessionId, ffi, _mobileRecreateGen);
      }
      return;
    }
    tryCreateTexture(int idx) {
      if (!_pixelbufferRenderTextures.containsKey(idx)) {
        final renderTexture = _PixelbufferTexture();
        _pixelbufferRenderTextures[idx] = renderTexture;
        renderTexture.create(idx, ffi.sessionId, ffi);
      }
      if (!_gpuRenderTextures.containsKey(idx)) {
        final renderTexture = _GpuTexture();
        _gpuRenderTextures[idx] = renderTexture;
        renderTexture.create(idx, ffi.sessionId, ffi);
      }
    }

    tryRemoveTexture(int idx) {
      _control.remove(idx);
      if (_pixelbufferRenderTextures.containsKey(idx)) {
        _pixelbufferRenderTextures[idx]!.destroy(true, ffi);
        _pixelbufferRenderTextures.remove(idx);
      }
      if (_gpuRenderTextures.containsKey(idx)) {
        _gpuRenderTextures[idx]!.destroy(true, ffi);
        _gpuRenderTextures.remove(idx);
      }
    }

    final existingKeys = <int>{
      ..._control.keys,
      ..._pixelbufferRenderTextures.keys,
      ..._gpuRenderTextures.keys,
    };

    if (curDisplay == kAllDisplayValue) {
      final displays = ffi.ffiModel.pi.getCurDisplays();
      for (var i = 0; i < displays.length; i++) {
        tryCreateTexture(i);
      }
      // Clean up textures for monitors that were hot-unplugged while tiled.
      for (final idx in existingKeys) {
        if (idx < 0 || idx >= displays.length) {
          tryRemoveTexture(idx);
        }
      }
    } else {
      tryCreateTexture(curDisplay);
      for (final idx in existingKeys) {
        if (idx != curDisplay) {
          tryRemoveTexture(idx);
        }
      }
    }
  }

  onRemotePageDispose(bool closeSession) async {
    final ffi = parent.target;
    if (ffi == null) return;
    if (_mobileRenderTexture != null) {
      await _disposeMobileTexture(closeSession);
    }
    for (final texture in _pixelbufferRenderTextures.values) {
      await texture.destroy(closeSession, ffi);
    }
    _pixelbufferRenderTextures.clear();
    for (final texture in _gpuRenderTextures.values) {
      await texture.destroy(closeSession, ffi);
    }
    _gpuRenderTextures.clear();
    _control.clear();
  }

  onViewCameraPageDispose(bool closeSession) async {
    final ffi = parent.target;
    if (ffi == null) return;
    if (_mobileRenderTexture != null) {
      await _disposeMobileTexture(closeSession);
    }
    for (final texture in _pixelbufferRenderTextures.values) {
      await texture.destroy(closeSession, ffi);
    }
    _pixelbufferRenderTextures.clear();
    for (final texture in _gpuRenderTextures.values) {
      await texture.destroy(closeSession, ffi);
    }
    _gpuRenderTextures.clear();
    _control.clear();
  }

  ensureControl(int display) {
    var ctl = _control[display];
    if (ctl == null) {
      ctl = _Control();
      _control[display] = ctl;
    }
  }
}
