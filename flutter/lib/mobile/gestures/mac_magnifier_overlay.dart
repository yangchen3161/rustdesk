import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_hbb/mobile/gestures/mac_gesture_config.dart';
import 'package:flutter_hbb/mobile/gestures/mac_touch_feedback.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:get/get.dart';

enum MacMagnifierPointerSide {
  bottom,
  top,
  left,
  right,
}

class MacMagnifierPlacement {
  final Rect rect;
  final MacMagnifierPointerSide pointerSide;

  /// Offset of the pointer tip along the edge: X when [pointerSide] is
  /// [MacMagnifierPointerSide.top] or [MacMagnifierPointerSide.bottom],
  /// Y when [MacMagnifierPointerSide.left] or [MacMagnifierPointerSide.right].
  final double pointerOffset;

  const MacMagnifierPlacement({
    required this.rect,
    required this.pointerSide,
    required this.pointerOffset,
  });
}

/// Computes an effective magnification factor relative to the current on-screen
/// remote frame scale: full [baseZoom] (default 2.4x) on unzoomed phone screens,
/// smoothly capped when the user has already pinched far into the canvas while
/// still providing at least 1.4x magnification.
double computeMagnifierZoom({
  required double canvasScale,
  double baseZoom = 2.4,
}) {
  if (!canvasScale.isFinite || canvasScale <= 0) {
    return baseZoom;
  }
  final maxZoomByScale = 3.2 / canvasScale;
  return baseZoom.clamp(1.4, math.max(1.4, maxZoomByScale)).toDouble();
}

/// Pure placement solver for the mobile HD magnifier pill:
/// 1. Prefers floating above [anchorPos] to stay completely clear of the thumb.
/// 2. Automatically flips below when approaching the top safe edge.
/// 3. On short landscape screens where neither above nor below clears the thumb,
///    shifts sideways (left, falling back to right) with a side pointer.
/// 4. Avoids overlapping floating controls in [avoidRects] (e.g. virtual mouse).
MacMagnifierPlacement computeMagnifierPlacement({
  required Offset anchorPos,
  required Size viewportSize,
  required EdgeInsets safePadding,
  required bool isDirectTouch,
  required bool isLandscape,
  List<Rect> avoidRects = const [],
}) {
  final loupeW = isLandscape ? 154.0 : 168.0;
  final loupeH = isLandscape ? 84.0 : 98.0;
  final fingerGap = isDirectTouch ? (isLandscape ? 34.0 : 46.0) : 24.0;
  const edgePad = 10.0;

  final minLeft = safePadding.left + edgePad;
  final maxLeft = math.max(
    minLeft,
    viewportSize.width - safePadding.right - loupeW - edgePad,
  );
  final minTop = safePadding.top + edgePad;
  final maxTop = math.max(
    minTop,
    viewportSize.height - safePadding.bottom - loupeH - edgePad,
  );

  var left = (anchorPos.dx - loupeW / 2.0).clamp(minLeft, maxLeft).toDouble();
  var top = anchorPos.dy - loupeH - fingerGap;
  var side = MacMagnifierPointerSide.bottom;

  if (top < minTop) {
    final belowTop = anchorPos.dy + fingerGap;
    if (belowTop <= maxTop) {
      top = belowTop;
      side = MacMagnifierPointerSide.top;
    } else {
      top = (anchorPos.dy - loupeH / 2.0).clamp(minTop, maxTop).toDouble();
      final sideGap = isDirectTouch ? 38.0 : 24.0;
      final leftSide = anchorPos.dx - loupeW - sideGap;
      final rightSide = anchorPos.dx + sideGap;
      if (leftSide >= minLeft) {
        left = leftSide.clamp(minLeft, maxLeft).toDouble();
        side = MacMagnifierPointerSide.right;
      } else {
        left = rightSide.clamp(minLeft, maxLeft).toDouble();
        side = MacMagnifierPointerSide.left;
      }
    }
  } else if (top > maxTop) {
    top = maxTop;
  }

  var rect = Rect.fromLTWH(left, top, loupeW, loupeH);
  var shiftedForObstacle = false;
  for (final obstacle in avoidRects) {
    final padded = obstacle.inflate(8.0);
    if (!rect.overlaps(padded)) continue;
    final aboveObstacleTop = padded.top - loupeH;
    final leftOfObstacle = padded.left - loupeW;
    final rightOfObstacle = padded.right;
    if (aboveObstacleTop >= minTop &&
        (aboveObstacleTop + loupeH <= anchorPos.dy - 14.0 ||
            !isDirectTouch)) {
      top = aboveObstacleTop;
      rect = Rect.fromLTWH(left, top, loupeW, loupeH);
      shiftedForObstacle = true;
    } else if (leftOfObstacle >= minLeft) {
      left = leftOfObstacle;
      rect = Rect.fromLTWH(left, top, loupeW, loupeH);
      shiftedForObstacle = true;
    } else if (rightOfObstacle <= maxLeft) {
      left = rightOfObstacle;
      rect = Rect.fromLTWH(left, top, loupeW, loupeH);
      shiftedForObstacle = true;
    }
  }

  if (shiftedForObstacle) {
    if (rect.bottom <= anchorPos.dy) {
      side = MacMagnifierPointerSide.bottom;
    } else if (rect.top >= anchorPos.dy) {
      side = MacMagnifierPointerSide.top;
    } else if (rect.right <= anchorPos.dx) {
      side = MacMagnifierPointerSide.right;
    } else if (rect.left >= anchorPos.dx) {
      side = MacMagnifierPointerSide.left;
    }
  }

  final pointerOffset = (side == MacMagnifierPointerSide.top ||
          side == MacMagnifierPointerSide.bottom)
      ? (anchorPos.dx - rect.left).clamp(24.0, loupeW - 24.0).toDouble()
      : (anchorPos.dy - rect.top).clamp(20.0, loupeH - 20.0).toDouble();

  return MacMagnifierPlacement(
    rect: rect,
    pointerSide: side,
    pointerOffset: pointerOffset,
  );
}

/// Non-interactive HD native-texture magnifier loupe mounted inside
/// [MacTouchGestureSurface].
///
/// Samples directly from the remote desktop's hardware GPU [Texture] (or
/// software [ui.Image] fallback) so tiny text remains Retina-sharp without
/// magnifying floating app UI overlays or causing backdrop readback stalls.
class MacMagnifierOverlay extends StatefulWidget {
  final FFI ffi;
  final MacTouchFeedbackBus? bus;
  final MacGestureConfigStore? configStore;

  const MacMagnifierOverlay({
    super.key,
    required this.ffi,
    this.bus,
    this.configStore,
  });

  @override
  State<MacMagnifierOverlay> createState() => _MacMagnifierOverlayState();
}

class _MacMagnifierOverlayState extends State<MacMagnifierOverlay> {
  static const Duration _kVirtualLeftRevealDelay = Duration(milliseconds: 150);

  Timer? _virtualLeftRevealTimer;
  bool _virtualLeftRevealed = false;
  bool _renderedGpuTexture = false;
  ImageModel? _imageModel;

  MacTouchFeedbackBus get _bus => widget.bus ?? MacTouchFeedbackBus.instance;
  MacGestureConfigStore get _store =>
      widget.configStore ?? MacGestureConfigStore.instance;
  bool get _isTrackpadPreset =>
      _store.config.preset == MacGesturePreset.enhancedTrackpad;

  static ImageModel? _tryGetImageModel(FFI ffi) {
    try {
      return ffi.imageModel;
    } catch (_) {
      return null;
    }
  }

  @override
  void initState() {
    super.initState();
    _bus.addListener(_onBusChanged);
    _store.addListener(_onConfigChanged);
    widget.ffi.ffiModel.addListener(_onRemoteStateChanged);
    widget.ffi.cursorModel.addListener(_onRemoteStateChanged);
    widget.ffi.canvasModel.addListener(_onRemoteStateChanged);
    _imageModel = _tryGetImageModel(widget.ffi);
    _imageModel?.addListener(_onImageChanged);
    _syncVirtualLeftReveal();
  }

  @override
  void didUpdateWidget(covariant MacMagnifierOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.bus, widget.bus)) {
      (oldWidget.bus ?? MacTouchFeedbackBus.instance)
          .removeListener(_onBusChanged);
      _bus.addListener(_onBusChanged);
      _syncVirtualLeftReveal();
    }
    final oldStore = oldWidget.configStore ?? MacGestureConfigStore.instance;
    if (!identical(oldStore, _store)) {
      oldStore.removeListener(_onConfigChanged);
      _store.addListener(_onConfigChanged);
      _syncVirtualLeftReveal();
    }
    if (!identical(oldWidget.ffi, widget.ffi)) {
      oldWidget.ffi.ffiModel.removeListener(_onRemoteStateChanged);
      oldWidget.ffi.cursorModel.removeListener(_onRemoteStateChanged);
      oldWidget.ffi.canvasModel.removeListener(_onRemoteStateChanged);
      _imageModel?.removeListener(_onImageChanged);
      widget.ffi.ffiModel.addListener(_onRemoteStateChanged);
      widget.ffi.cursorModel.addListener(_onRemoteStateChanged);
      widget.ffi.canvasModel.addListener(_onRemoteStateChanged);
      _imageModel = _tryGetImageModel(widget.ffi);
      _imageModel?.addListener(_onImageChanged);
    }
  }

  void _syncVirtualLeftReveal() {
    if (_isTrackpadPreset) {
      _virtualLeftRevealTimer?.cancel();
      _virtualLeftRevealTimer = null;
      _virtualLeftRevealed = false;
      return;
    }
    if (_bus.virtualLeftButtonHeld) {
      if (_bus.magnifier != null) {
        _virtualLeftRevealTimer?.cancel();
        _virtualLeftRevealTimer = null;
        _virtualLeftRevealed = true;
      } else if (!_virtualLeftRevealed && _virtualLeftRevealTimer == null) {
        _virtualLeftRevealTimer = Timer(_kVirtualLeftRevealDelay, () {
          _virtualLeftRevealTimer = null;
          if (!mounted) return;
          if (_bus.virtualLeftButtonHeld && !_isTrackpadPreset) {
            setState(() => _virtualLeftRevealed = true);
          }
        });
      }
    } else {
      _virtualLeftRevealTimer?.cancel();
      _virtualLeftRevealTimer = null;
      _virtualLeftRevealed = false;
    }
  }

  MacMagnifierState? _effectiveMagnifierState() {
    if (_isTrackpadPreset) {
      return null;
    }
    final direct = _bus.magnifier;
    if (direct != null) {
      if (direct.isSelecting && !_bus.leftButtonHeld) {
        return null;
      }
      if (_bus.virtualLeftButtonHeld && !direct.isSelecting) {
        return MacMagnifierState(
          mode: MacMagnifierMode.selecting,
          anchorLocalPos: direct.anchorLocalPos,
          isDirectTouch: direct.isDirectTouch,
        );
      }
      return direct;
    }
    if (_bus.virtualLeftButtonHeld && _virtualLeftRevealed) {
      return const MacMagnifierState(
        mode: MacMagnifierMode.selecting,
        anchorLocalPos: null,
        isDirectTouch: false,
      );
    }
    return null;
  }

  void _onConfigChanged() {
    _syncVirtualLeftReveal();
    if (mounted) setState(() {});
  }

  void _onBusChanged() {
    _syncVirtualLeftReveal();
    if (mounted) setState(() {});
  }

  void _onRemoteStateChanged() {
    if (!mounted) return;
    if (_effectiveMagnifierState() == null) return;
    setState(() {});
  }

  void _onImageChanged() {
    if (!mounted) return;
    if (_effectiveMagnifierState() == null) return;
    final imgModel = _imageModel;
    if (imgModel == null) return;
    // Only skip rebuild when the previous frame actually rendered an active
    // GPU texture (tid >= 0); software fallbacks and first-frame transitions
    // MUST rebuild so disposed ui.Image instances are never repainted.
    if (_renderedGpuTexture &&
        imgModel.useTextureRender &&
        imgModel.hasTextureFrame &&
        widget.ffi.textureModel.mobileTextureId.value >= 0) {
      return;
    }
    setState(() {});
  }

  @override
  void dispose() {
    _virtualLeftRevealTimer?.cancel();
    _bus.removeListener(_onBusChanged);
    _store.removeListener(_onConfigChanged);
    widget.ffi.ffiModel.removeListener(_onRemoteStateChanged);
    widget.ffi.cursorModel.removeListener(_onRemoteStateChanged);
    widget.ffi.canvasModel.removeListener(_onRemoteStateChanged);
    _imageModel?.removeListener(_onImageChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mag = _effectiveMagnifierState();
    final imageModel = _imageModel;
    if (mag == null || imageModel == null || !imageModel.hasFrame) {
      _renderedGpuTexture = false;
      return const SizedBox.shrink();
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final viewport = constraints.biggest;
        if (viewport.isEmpty) {
          _renderedGpuTexture = false;
          return const SizedBox.shrink();
        }

        final c = widget.ffi.canvasModel;
        final cursor = widget.ffi.cursorModel;
        final ffiModel = widget.ffi.ffiModel;

        var s = c.scale;
        final displays = ffiModel.pi.getCurDisplays();
        if (ffiModel.isPeerLinux && displays.isNotEmpty) {
          s = s / displays[0].scale;
        }
        final adjust = c.getAdjustY();
        if (!s.isFinite || s <= 0 || c.x.isNaN || c.y.isNaN) {
          _renderedGpuTexture = false;
          return const SizedBox.shrink();
        }

        final remoteRect = ffiModel.rect;
        final texFrameW = displays.length == 1 && displays[0].width > 0
            ? displays[0].width.toDouble()
            : (remoteRect?.width ?? 0.0);
        final texFrameH = displays.length == 1 && displays[0].height > 0
            ? displays[0].height.toDouble()
            : (remoteRect?.height ?? 0.0);
        final softImg = imageModel.image;
        final softFrameW = softImg?.width.toDouble() ?? texFrameW;
        final softFrameH = softImg?.height.toDouble() ?? texFrameH;
        final canUseGpu = imageModel.useTextureRender &&
            imageModel.hasTextureFrame &&
            texFrameW > 0 &&
            texFrameH > 0;
        final effectiveFrameW = canUseGpu ? texFrameW : softFrameW;
        final effectiveFrameH = canUseGpu ? texFrameH : softFrameH;
        if (effectiveFrameW <= 0 || effectiveFrameH <= 0) {
          _renderedGpuTexture = false;
          return const SizedBox.shrink();
        }

        final renderedW = effectiveFrameW * s;
        final renderedH = effectiveFrameH * s;
        if (renderedW <= 0 || renderedH <= 0) {
          _renderedGpuTexture = false;
          return const SizedBox.shrink();
        }

        final cursorScreen = computeRemoteCursorScreenPos(
          cursorX: cursor.x,
          cursorY: cursor.y,
          canvasX: c.x,
          canvasY: c.y,
          canvasScale: c.scale,
          adjustY: adjust,
        );
        final anchorPos = mag.anchorLocalPos ?? cursorScreen;
        final u = ((anchorPos.dx - c.x) / renderedW).clamp(0.0, 1.0);
        final v = ((anchorPos.dy - (c.y + adjust)) / renderedH).clamp(0.0, 1.0);

        final isLandscape = viewport.width > viewport.height;
        final safePad = MediaQuery.paddingOf(context);
        final avoidRects = <Rect>[
          if (_bus.virtualMouseAvoidRect != null) _bus.virtualMouseAvoidRect!,
        ];
        final placement = computeMagnifierPlacement(
          anchorPos: anchorPos,
          viewportSize: viewport,
          safePadding: safePad,
          isDirectTouch: mag.isDirectTouch,
          isLandscape: isLandscape,
          avoidRects: avoidRects,
        );

        final effectiveZoom = computeMagnifierZoom(canvasScale: c.scale);
        final isSelecting = mag.isSelecting;
        final borderColor = isSelecting
            ? const Color(0xFA5CC8FF)
            : const Color(0xEBF1F5F9);
        final tagText = isSelecting
            ? '选字中 · ${effectiveZoom.toStringAsFixed(1)}x'
            : (mag.rightClickReady
                ? '松手右键 · 滑动定位'
                : '定位光标 · ${effectiveZoom.toStringAsFixed(1)}x');

        return IgnorePointer(
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned(
                key: const ValueKey('mac-magnifier-loupe'),
                left: placement.rect.left,
                top: placement.rect.top,
                width: placement.rect.width,
                height: placement.rect.height,
                child: _LoupeShell(
                  placement: placement,
                  borderColor: borderColor,
                  isSelecting: isSelecting,
                  tagText: tagText,
                  contentBuilder: (innerSize) => _buildSampledContent(
                    innerSize: innerSize,
                    imageModel: imageModel,
                    canvasX: c.x,
                    canvasY: c.y + adjust,
                    anchorPos: anchorPos,
                    texRenderedW: texFrameW * s,
                    texRenderedH: texFrameH * s,
                    softRenderedW: softFrameW * s,
                    softRenderedH: softFrameH * s,
                    u: u,
                    v: v,
                    effectiveZoom: effectiveZoom,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildSampledContent({
    required Size innerSize,
    required ImageModel imageModel,
    required double canvasX,
    required double canvasY,
    required Offset anchorPos,
    required double texRenderedW,
    required double texRenderedH,
    required double softRenderedW,
    required double softRenderedH,
    required double u,
    required double v,
    required double effectiveZoom,
  }) {
    if (imageModel.useTextureRender &&
        imageModel.hasTextureFrame &&
        texRenderedW > 0 &&
        texRenderedH > 0) {
      return Obx(() {
        final tid = widget.ffi.textureModel.mobileTextureId.value;
        if (tid >= 0) {
          _renderedGpuTexture = true;
          final texW = texRenderedW * effectiveZoom;
          final texH = texRenderedH * effectiveZoom;
          final texLeft = innerSize.width / 2.0 - u * texW;
          final texTop = innerSize.height / 2.0 - v * texH;
          return Stack(
            clipBehavior: Clip.hardEdge,
            children: [
              const ColoredBox(
                color: Color(0xFF0C1018),
                child: SizedBox.expand(),
              ),
              Positioned(
                left: texLeft,
                top: texTop,
                width: texW,
                height: texH,
                child: Texture(
                  key: ValueKey('mac-magnifier-texture-$tid'),
                  textureId: tid,
                  filterQuality: FilterQuality.medium,
                ),
              ),
            ],
          );
        }
        _renderedGpuTexture = false;
        final su = softRenderedW > 0
            ? ((anchorPos.dx - canvasX) / softRenderedW).clamp(0.0, 1.0)
            : u;
        final sv = softRenderedH > 0
            ? ((anchorPos.dy - canvasY) / softRenderedH).clamp(0.0, 1.0)
            : v;
        return _buildSoftwareFallback(
          image: imageModel.image,
          renderedW: softRenderedW,
          renderedH: softRenderedH,
          u: su,
          v: sv,
          effectiveZoom: effectiveZoom,
        );
      });
    }
    _renderedGpuTexture = false;
    return _buildSoftwareFallback(
      image: imageModel.image,
      renderedW: softRenderedW,
      renderedH: softRenderedH,
      u: u,
      v: v,
      effectiveZoom: effectiveZoom,
    );
  }

  Widget _buildSoftwareFallback({
    required ui.Image? image,
    required double renderedW,
    required double renderedH,
    required double u,
    required double v,
    required double effectiveZoom,
  }) {
    return CustomPaint(
      key: const ValueKey('mac-magnifier-software-canvas'),
      painter: _SoftwareMagnifierImagePainter(
        image: image,
        renderedW: renderedW,
        renderedH: renderedH,
        u: u,
        v: v,
        effectiveZoom: effectiveZoom,
      ),
      child: const SizedBox.expand(),
    );
  }
}

class _LoupeShell extends StatelessWidget {
  final MacMagnifierPlacement placement;
  final Color borderColor;
  final bool isSelecting;
  final String tagText;
  final Widget Function(Size innerSize) contentBuilder;

  const _LoupeShell({
    required this.placement,
    required this.borderColor,
    required this.isSelecting,
    required this.tagText,
    required this.contentBuilder,
  });

  @override
  Widget build(BuildContext context) {
    final size = placement.rect.size;
    final innerSize = Size(
      math.max(1.0, size.width - 4.4),
      math.max(1.0, size.height - 4.4),
    );
    return Stack(
      clipBehavior: Clip.none,
      children: [
        _buildPointerTip(size),
        Container(
          width: size.width,
          height: size.height,
          decoration: BoxDecoration(
            color: const Color(0xFF10141D),
            borderRadius: BorderRadius.circular(24),
            border: Border.all(color: borderColor, width: 2.2),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(0.50),
                blurRadius: 20,
                offset: const Offset(0, 10),
              ),
              BoxShadow(
                color: isSelecting
                    ? const Color(0xFF4C8DFF).withOpacity(0.32)
                    : Colors.white.withOpacity(0.14),
                spreadRadius: isSelecting ? 3.0 : 1.5,
                blurRadius: isSelecting ? 8.0 : 4.0,
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(21.8),
            child: Stack(
              fit: StackFit.expand,
              children: [
                contentBuilder(innerSize),
                // Subtle glass sheen + precision crosshair (zero progress bar).
                CustomPaint(
                  painter: _LoupeReticlePainter(isSelecting: isSelecting),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 5,
                  child: Center(
                    child: Container(
                      key: const ValueKey('mac-magnifier-tag'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: isSelecting
                            ? const Color(0xEB1D4ED8)
                            : const Color(0xD10C1018),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: isSelecting
                              ? const Color(0x8C93C5FD)
                              : Colors.white.withOpacity(0.22),
                          width: 0.7,
                        ),
                      ),
                      child: Text(
                        tagText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 9.5,
                          fontWeight: FontWeight.w600,
                          height: 1.15,
                          decoration: TextDecoration.none,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildPointerTip(Size size) {
    const tipSize = 10.0;
    final double left;
    final double top;
    switch (placement.pointerSide) {
      case MacMagnifierPointerSide.bottom:
        left = placement.pointerOffset - tipSize / 2.0;
        top = size.height - tipSize / 2.0 - 1.0;
        break;
      case MacMagnifierPointerSide.top:
        left = placement.pointerOffset - tipSize / 2.0;
        top = -tipSize / 2.0 + 1.0;
        break;
      case MacMagnifierPointerSide.left:
        left = -tipSize / 2.0 + 1.0;
        top = placement.pointerOffset - tipSize / 2.0;
        break;
      case MacMagnifierPointerSide.right:
        left = size.width - tipSize / 2.0 - 1.0;
        top = placement.pointerOffset - tipSize / 2.0;
        break;
    }
    return Positioned(
      left: left,
      top: top,
      child: Transform.rotate(
        angle: math.pi / 4.0,
        child: Container(
          width: tipSize,
          height: tipSize,
          color: borderColor,
        ),
      ),
    );
  }
}

class _SoftwareMagnifierImagePainter extends CustomPainter {
  final ui.Image? image;
  final double renderedW;
  final double renderedH;
  final double u;
  final double v;
  final double effectiveZoom;

  const _SoftwareMagnifierImagePainter({
    required this.image,
    required this.renderedW,
    required this.renderedH,
    required this.u,
    required this.v,
    required this.effectiveZoom,
  });

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(
      Offset.zero & size,
      Paint()..color = const Color(0xFF0C1018),
    );
    final img = image;
    if (img == null || renderedW <= 0 || renderedH <= 0) return;

    final texW = renderedW * effectiveZoom;
    final texH = renderedH * effectiveZoom;
    final dstRect = Rect.fromLTWH(
      size.width / 2.0 - u * texW,
      size.height / 2.0 - v * texH,
      texW,
      texH,
    );
    final srcRect = Rect.fromLTWH(
      0,
      0,
      img.width.toDouble(),
      img.height.toDouble(),
    );
    canvas.drawImageRect(
      img,
      srcRect,
      dstRect,
      Paint()..filterQuality = FilterQuality.medium,
    );
  }

  @override
  bool shouldRepaint(covariant _SoftwareMagnifierImagePainter oldDelegate) =>
      !identical(oldDelegate.image, image) ||
      oldDelegate.renderedW != renderedW ||
      oldDelegate.renderedH != renderedH ||
      oldDelegate.u != u ||
      oldDelegate.v != v ||
      oldDelegate.effectiveZoom != effectiveZoom;
}

class _LoupeReticlePainter extends CustomPainter {
  final bool isSelecting;

  const _LoupeReticlePainter({required this.isSelecting});

  @override
  void paint(Canvas canvas, Size size) {
    // Subtle top glass highlight.
    final sheen = Paint()
      ..shader = ui.Gradient.linear(
        Offset.zero,
        Offset(0, size.height * 0.35),
        [Colors.white.withOpacity(0.11), Colors.white.withOpacity(0.0)],
      );
    canvas.drawRect(Offset.zero & size, sheen);

    // High-contrast precision crosshair at exact loupe center.
    final cx = size.width / 2.0;
    final cy = size.height / 2.0;
    final outline = Paint()
      ..color = Colors.black.withOpacity(0.68)
      ..strokeWidth = 2.8
      ..strokeCap = StrokeCap.round;
    final foreground = Paint()
      ..color = isSelecting ? const Color(0xFF5CC8FF) : Colors.white
      ..strokeWidth = 1.4
      ..strokeCap = StrokeCap.round;

    void drawArms(Paint paint) {
      canvas.drawLine(Offset(cx - 11, cy), Offset(cx - 4, cy), paint);
      canvas.drawLine(Offset(cx + 4, cy), Offset(cx + 11, cy), paint);
      canvas.drawLine(Offset(cx, cy - 11), Offset(cx, cy - 4), paint);
      canvas.drawLine(Offset(cx, cy + 4), Offset(cx, cy + 11), paint);
    }

    drawArms(outline);
    drawArms(foreground);

    canvas.drawCircle(
      Offset(cx, cy),
      2.0,
      Paint()..color = isSelecting ? const Color(0xFF5CC8FF) : Colors.white,
    );
  }

  @override
  bool shouldRepaint(covariant _LoupeReticlePainter oldDelegate) =>
      oldDelegate.isSelecting != isSelecting;
}
