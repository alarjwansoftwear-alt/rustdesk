import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart';

import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/input_model.dart';

import './gestures.dart';

class RawKeyFocusScope extends StatelessWidget {
  final FocusNode? focusNode;
  final ValueChanged<bool>? onFocusChange;
  final InputModel inputModel;
  final Widget child;

  RawKeyFocusScope({
    this.focusNode,
    this.onFocusChange,
    required this.inputModel,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    // https://github.com/flutter/flutter/issues/154053
    final useRawKeyEvents = isLinux && !isWeb;
    // FIXME: On Windows, `AltGr` will generate `Alt` and `Control` key events,
    // while `Alt` and `Control` are separated key events for en-US input method.
    return FocusScope(
        autofocus: true,
        child: Focus(
            autofocus: true,
            canRequestFocus: true,
            focusNode: focusNode,
            onFocusChange: onFocusChange,
            onKey: useRawKeyEvents
                ? (FocusNode data, RawKeyEvent event) =>
                    inputModel.handleRawKeyEvent(event)
                : null,
            onKeyEvent: useRawKeyEvents
                ? null
                : (FocusNode node, KeyEvent event) =>
                    inputModel.handleKeyEvent(event),
            child: child));
  }
}

// For virtual mouse when using the mouse mode on mobile.
// Special hold-drag mode: one finger holds a button (left/right button), another finger pans.
// This flag is to override the scale gesture to a pan gesture.
bool isSpecialHoldDragActive = false;
// Cache the last focal point to calculate deltas in special hold-drag mode.
Offset _lastSpecialHoldDragFocalPoint = Offset.zero;

class RawTouchGestureDetectorRegion extends StatefulWidget {
  final Widget child;
  final FFI ffi;
  final bool isCamera;
  late final InputModel inputModel = ffi.inputModel;
  late final FfiModel ffiModel = ffi.ffiModel;

  RawTouchGestureDetectorRegion({
    required this.child,
    required this.ffi,
    this.isCamera = false,
  });

  @override
  State<RawTouchGestureDetectorRegion> createState() =>
      _RawTouchGestureDetectorRegionState();
}

/// touchMode only (Custom v3: no cursor at all, taps/drags map directly):
///   Tap -> left click (sent by onTap, after the double-tap window)
///   DoubleTap -> right click, except in the top strip -> double left click
///   OneFingerPan -> scroll (drag deltas as wheel notches, flick = fast scroll)
///   LongPress+drag -> scroll, except from the top strip -> left drag
///   TwoFingerDrag (scale ~ 1) -> left drag; pinch still zooms the canvas
///   onDoubleTapDown -> move to (position sync only, no visible cursor)
///   onLongPressDown => cache position only
///
/// mouseMode only:
///   DoubleFiner -> right click
///   HoldDrag -> left drag
class _RawTouchGestureDetectorRegionState
    extends State<RawTouchGestureDetectorRegion> {
  Offset _cacheLongPressPosition = Offset(0, 0);
  double _mouseScrollIntegral = 0; // mouse scroll speed controller
  double _scale = 1;

  PointerDeviceKind? lastDeviceKind;

  // For touch mode, onDoubleTap
  // `onDoubleTap()` does not provide the position of the tap event.
  Offset _lastPosOfDoubleTapDown = Offset.zero;
  bool _touchModePanStarted = false;
  bool _holdDragPressed = false;
  Offset _doubleFinerTapPosition = Offset.zero;

  // Custom v3 (touch mode without cursor): no cursor is shown or moved
  // visibly; taps and drags map directly to remote clicks and scroll.
  // The "title bar" is the top 32 remote pixels of the screen.
  static const double _v3TopStripRemotePx = 32;
  // One wheel notch per this many pixels of one-finger drag (tunable).
  static const double _v3ScrollPxPerNotch = 20;
  // Position of the last single tap, for the deferred left click in onTap.
  Offset? _v3TapPosition;
  // Accumulated drag distance (px) not yet sent as wheel notches.
  double _v3ScrollIntegral = 0;
  double _v3LongPressScrollIntegral = 0;
  // Long-press drag state (touch mode, non-peer-mobile).
  bool _v3LongPressActive = false;
  bool _v3LongPressInTopStrip = false;
  bool _v3TitleDragActive = false;
  // Last total offset of the long-press drag, for incremental deltas
  // (LongPressMoveUpdateDetails has offsetFromOrigin, not delta).
  Offset _v3LongPressLastOffset = Offset.zero;
  // Two-finger drag state (touch mode): left-button drag on the remote.
  bool _v3TwoFingerDragActive = false;

  // For mouse mode, we need to block the events when the cursor is in a blocked area.
  // So we need to cache the last tap down position.
  Offset? _lastTapDownPositionForMouseMode;
  // Cache global position for onTap (which lacks position info).
  Offset? _lastTapDownGlobalPosition;

  FFI get ffi => widget.ffi;
  FfiModel get ffiModel => widget.ffiModel;
  InputModel get inputModel => widget.inputModel;
  bool get handleTouch => (isDesktop || isWebDesktop) || ffiModel.touchMode;
  SessionID get sessionId => ffi.sessionId;
  bool get canvasLocked => isMobile && ffi.canvasModel.locked;

  @override
  Widget build(BuildContext context) {
    return RawGestureDetector(
      child: widget.child,
      gestures: makeGestures(context),
    );
  }

  bool isNotTouchBasedDevice() {
    return !kTouchBasedDeviceKinds.contains(lastDeviceKind);
  }

  // Mobile, mouse mode.
  // Check if should block the mouse tap event (`_lastTapDownPositionForMouseMode`).
  bool shouldBlockMouseModeEvent() {
    return _lastTapDownPositionForMouseMode != null &&
        ffi.cursorModel.shouldBlock(_lastTapDownPositionForMouseMode!.dx,
            _lastTapDownPositionForMouseMode!.dy);
  }

  // Custom v3: the client sees pixels only, so the "title bar" is defined
  // as the top 32 remote pixels of the screen. Uses the same local ->
  // remote mapping as CursorModel.move.
  bool _isInTopStrip(Offset localPosition) {
    final remotePos = ffi.cursorModel.getRemotePosInRect(localPosition);
    if (remotePos == null) return false;
    final rect = ffiModel.rect;
    if (rect == null) return false;
    return remotePos.dy - rect.top < _v3TopStripRemotePx;
  }

  onTapDown(TapDownDetails d) async {
    lastDeviceKind = d.kind;
    _lastTapDownGlobalPosition = d.globalPosition;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      _lastPosOfDoubleTapDown = d.localPosition;
      // Desktop or mobile "Touch mode"
      // Custom v3: position for the deferred left click in onTap.
      _v3TapPosition = d.localPosition;
    } else {
      _lastTapDownPositionForMouseMode = d.localPosition;
    }
  }

  onTapUp(TapUpDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    // Filter duplicate touch tap events on iOS (Magic Mouse issue).
    if (inputModel.shouldIgnoreTouchTap(d.globalPosition)) {
      return;
    }
    if (handleTouch) {
      // Custom v3: sync the remote cursor position only. The click itself
      // is sent by onTap, after the double-tap window, so a double-tap
      // does not also produce a left click. No visible cursor is drawn
      // in touch mode (FloatingMouse/CursorPaint are hidden).
      if (!_touchModePanStarted) {
        await ffi.cursorModel.move(d.localPosition.dx, d.localPosition.dy);
      }
    }
  }

  onTap() async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    // Filter duplicate touch tap events on iOS (Magic Mouse issue).
    final lastPos = _lastTapDownGlobalPosition;
    if (lastPos != null && inputModel.shouldIgnoreTouchTap(lastPos)) {
      return;
    }
    if (handleTouch) {
      // Custom v3: single tap = left click. onTap fires after the
      // double-tap window, so a double-tap reaches onDoubleTap instead
      // (right click) and never produces this left click.
      final pos = _v3TapPosition;
      _v3TapPosition = null;
      if (pos != null && !_touchModePanStarted) {
        final isMoved = await ffi.cursorModel.move(pos.dx, pos.dy);
        if (isMoved) {
          await inputModel.tap(MouseButtons.left);
        }
      }
      return;
    }
    if (!handleTouch) {
      // Cannot use the tap-down details because Flutter calls `onTapUp`
      // before `onTap`, clearing the cached details.
      // Using `_lastTapDownPositionForMouseMode` instead.
      if (shouldBlockMouseModeEvent()) {
        return;
      }
      // Mobile, "Mouse mode"
      await inputModel.tap(MouseButtons.left);
    }
  }

  onDoubleTapDown(TapDownDetails d) async {
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      _lastPosOfDoubleTapDown = d.localPosition;
      // Custom v3: the double-tap owns this gesture now; cancel any
      // pending single-tap click.
      _v3TapPosition = null;
      await ffi.cursorModel.move(d.localPosition.dx, d.localPosition.dy);
    } else {
      _lastTapDownPositionForMouseMode = d.localPosition;
    }
  }

  onDoubleTap() async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (ffiModel.touchMode && ffi.cursorModel.lastIsBlocked) {
      return;
    }
    if (handleTouch &&
        !ffi.cursorModel.isInRemoteRect(_lastPosOfDoubleTapDown)) {
      return;
    }
    // Check if the position is in a blocked area when using the mouse mode.
    if (!handleTouch) {
      if (shouldBlockMouseModeEvent()) {
        return;
      }
    }
    if (handleTouch) {
      // Custom v3: double-tap = right click, except on the window title
      // bar (top 32 remote pixels) where it is a double left click,
      // which maximizes/restores the window.
      if (_isInTopStrip(_lastPosOfDoubleTapDown)) {
        await inputModel.tap(MouseButtons.left);
        await inputModel.tap(MouseButtons.left);
      } else {
        await inputModel.tap(MouseButtons.right);
      }
      return;
    }
    await inputModel.tap(MouseButtons.left);
    await inputModel.tap(MouseButtons.left);
  }

  onLongPressDown(LongPressDownDetails d) async {
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      _lastPosOfDoubleTapDown = d.localPosition;
      _cacheLongPressPosition = d.localPosition;
      if (!ffi.cursorModel.isInRemoteRect(d.localPosition)) {
        return;
      }
      // Custom v3: record the drag mode for the coming long-press drag.
      // No cursor move and no click here; the drag itself decides.
      _v3LongPressActive = true;
      _v3LongPressInTopStrip = _isInTopStrip(d.localPosition);
      _v3TitleDragActive = false;
      _v3LongPressScrollIntegral = 0;
      _v3LongPressLastOffset = Offset.zero;
      if (ffiModel.isPeerMobile) {
        await ffi.cursorModel
            .move(_cacheLongPressPosition.dx, _cacheLongPressPosition.dy);
        await inputModel.tapDown(MouseButtons.left);
      }
    } else {
      _lastTapDownPositionForMouseMode = d.localPosition;
    }
  }

  onLongPressUp() async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      // Custom v3: release the left button only if one was actually held:
      // the peer-mobile long-press (upstream) or a title-bar drag.
      // A plain long-press or a scroll drag held no button.
      if (ffiModel.isPeerMobile || _v3TitleDragActive) {
        _v3TitleDragActive = false;
        await inputModel.tapUp(MouseButtons.left);
      }
      _v3LongPressActive = false;
    }
  }

  // for mobiles
  onLongPress() async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!ffi.ffiModel.isPeerMobile) {
      if (handleTouch) {
        // Custom v3: a plain long-press does nothing in touch mode.
        // Long-press + drag scrolls (or drags the window from the title
        // bar); the right click is the double-tap now.
        return;
      } else {
        if (shouldBlockMouseModeEvent()) {
          return;
        }
      }
      await inputModel.tap(MouseButtons.right);
    } else {
      // It's better to send a message to tell the controlled device that the long press event is triggered.
      // We're now using a `TimerTask` in `InputService.kt` to decide whether to trigger the long press event.
      // It's not accurate and it's better to use the same detection logic in the controlling side.
    }
  }

  onLongPressMoveUpdate(LongPressMoveUpdateDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch && !ffiModel.isPeerMobile) {
      // Custom v3: long-press + drag. From the title bar it drags the
      // window (left-button drag); anywhere else it scrolls the page.
      if (!_v3LongPressActive) {
        return;
      }
      if (!ffi.cursorModel.isInRemoteRect(d.localPosition)) {
        return;
      }
      // LongPressMoveUpdateDetails has no delta; derive the incremental
      // delta from the total offset from the long-press origin.
      final delta = d.offsetFromOrigin - _v3LongPressLastOffset;
      _v3LongPressLastOffset = d.offsetFromOrigin;
      if (_v3LongPressInTopStrip) {
        if (!_v3TitleDragActive) {
          final isMoved = await ffi.cursorModel.move(
              _cacheLongPressPosition.dx, _cacheLongPressPosition.dy);
          if (!isMoved) {
            return;
          }
          await inputModel.sendMouse('down', MouseButtons.left);
          _v3TitleDragActive = true;
        }
        await ffi.cursorModel.updatePan(delta, d.localPosition, handleTouch);
      } else {
        _v3LongPressScrollIntegral += delta.dy / _v3ScrollPxPerNotch;
        if (_v3LongPressScrollIntegral > 1) {
          await inputModel.scroll(1);
          _v3LongPressScrollIntegral = 0;
        } else if (_v3LongPressScrollIntegral < -1) {
          await inputModel.scroll(-1);
          _v3LongPressScrollIntegral = 0;
        }
      }
      return;
    }
    if (!ffiModel.isPeerMobile) {
      return;
    }
    if (handleTouch) {
      if (!ffi.cursorModel.isInRemoteRect(d.localPosition)) {
        return;
      }
      await ffi.cursorModel.move(d.localPosition.dx, d.localPosition.dy);
    }
  }

  onDoubleFinerTapDown(TapDownDetails d) async {
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    _doubleFinerTapPosition = d.localPosition;
    // ignore for desktop and mobile
  }

  onDoubleFinerTap(TapDownDetails d) async {
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }

    // mobile mouse mode or desktop touch screen
    final isMobileMouseMode = isMobile && !ffiModel.touchMode;
    // We can't use `d.localPosition` here because it's always (0, 0) on desktop.
    final isDesktopInRemoteRect = (isDesktop || isWebDesktop) &&
        ffi.cursorModel.isInRemoteRect(_doubleFinerTapPosition);
    if (isMobileMouseMode || isDesktopInRemoteRect) {
      await inputModel.tap(MouseButtons.right);
    }
  }

  onHoldDragStart(DragStartDetails d) async {
    lastDeviceKind = d.kind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    final mobile = isWeb ? !isWebDesktop : isMobile;
    if (mobile && !ffiModel.touchMode) {
      if (isSpecialHoldDragActive) return;
      if (!inputModel.keyboardPerm || inputModel.isViewCamera) return;
      _holdDragPressed = true;
      await inputModel.sendMouse('down', MouseButtons.left);
    }
  }

  onHoldDragUpdate(DragUpdateDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (!handleTouch) {
      if (isSpecialHoldDragActive) return;
      await ffi.cursorModel.updatePan(d.delta, d.localPosition, handleTouch);
    }
  }

  Future<void> onHoldDragEnd([DragEndDetails? details]) async {
    // The recognizer also cancels rejected gestures that never started a drag.
    if (!_holdDragPressed) return;
    _holdDragPressed = false;
    await inputModel.sendMouse('up', MouseButtons.left);
  }

  onOneFingerPanStart(BuildContext context, DragStartDetails d) async {
    lastDeviceKind = d.kind ?? lastDeviceKind;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (handleTouch) {
      // Custom v3: one-finger drag scrolls the page. No cursor move and
      // no left button down; a tap that turns into a pan must not click.
      _v3TapPosition = null;
      if (ffi.cursorModel.shouldBlock(d.localPosition.dx, d.localPosition.dy)) {
        return;
      }
      if (!ffi.cursorModel.isInRemoteRect(d.localPosition)) {
        return;
      }

      _touchModePanStarted = true;
      _v3ScrollIntegral = 0;
      if (isDesktop || isWebDesktop) {
        ffi.cursorModel.trySetRemoteWindowCoords();
      }
    } else {
      final offset = ffi.cursorModel.offset;
      final cursorX = offset.dx;
      final cursorY = offset.dy;
      final visible =
          ffi.cursorModel.getVisibleRect().inflate(1); // extend edges
      final size = MediaQueryData.fromView(View.of(context)).size;
      if (!visible.contains(Offset(cursorX, cursorY))) {
        await ffi.cursorModel.move(size.width / 2, size.height / 2);
      }
    }
  }

  onOneFingerPanUpdate(DragUpdateDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (ffi.cursorModel.shouldBlock(d.localPosition.dx, d.localPosition.dy)) {
      return;
    }
    if (handleTouch && !_touchModePanStarted) {
      return;
    }
    if (handleTouch) {
      // Custom v3: one-finger drag scrolls the page. Dragging down pulls
      // the content down (wheel y > 0 = scroll up), like native touch.
      _v3ScrollIntegral += d.delta.dy / _v3ScrollPxPerNotch;
      if (_v3ScrollIntegral > 1) {
        await inputModel.scroll(1);
        _v3ScrollIntegral = 0;
      } else if (_v3ScrollIntegral < -1) {
        await inputModel.scroll(-1);
        _v3ScrollIntegral = 0;
      }
      return;
    }
    // In relative mouse mode, send delta directly without position tracking.
    if (inputModel.relativeMouseMode.value) {
      await inputModel.sendMobileRelativeMouseMove(d.delta.dx, d.delta.dy);
    } else {
      await ffi.cursorModel.updatePan(d.delta, d.localPosition, handleTouch);
    }
  }

  onOneFingerPanEnd(DragEndDetails d) async {
    _touchModePanStarted = false;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (isDesktop || isWebDesktop) {
      ffi.cursorModel.clearRemoteWindowCoords();
    }
    if (handleTouch) {
      // Custom v3: no left button was held, so no mouse up. A fast flick
      // keeps scrolling: extra wheel notches from the release velocity.
      final vy = d.velocity.pixelsPerSecond.dy;
      if (vy.abs() > 800) {
        final extra = (vy.abs() ~/ 500).clamp(0, 15);
        final dir = vy > 0 ? 1 : -1;
        for (var i = 0; i < extra; i++) {
          await inputModel.scroll(dir);
        }
      }
    }
  }

  // Reset `_touchModePanStarted` if the one-finger pan gesture is cancelled
  // or rejected by the gesture arena. Without this, the flag can remain
  // stuck in the "started" state and cause issues such as the Magic Mouse
  // double-click problem on iPad with magic mouse.
  onOneFingerPanCancel() {
    _touchModePanStarted = false;
    // Custom v3: a cancelled pan must not click later.
    _v3TapPosition = null;
  }

  // scale + pan event
  onTwoFingerScaleStart(ScaleStartDetails d) {
    // Custom v3: a two-finger gesture owns the touch now; cancel any
    // pending single-tap click and any two-finger drag.
    _v3TapPosition = null;
    _v3TwoFingerDragActive = false;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if (isSpecialHoldDragActive) {
      // Initialize the last focal point to calculate deltas manually.
      _lastSpecialHoldDragFocalPoint = d.focalPoint;
    }
  }

  onTwoFingerScaleUpdate(ScaleUpdateDetails d) async {
    if (isNotTouchBasedDevice()) {
      return;
    }

    // If in special drag mode, perform a pan instead of a scale.
    if (isSpecialHoldDragActive) {
      // Calculate delta manually to avoid the jumpy behavior.
      final delta = d.focalPoint - _lastSpecialHoldDragFocalPoint;
      _lastSpecialHoldDragFocalPoint = d.focalPoint;
      await ffi.cursorModel.updatePan(delta * 2.0, d.focalPoint, handleTouch);
      return;
    }

    if (canvasLocked) return;

    if ((isDesktop || isWebDesktop)) {
      final scale = ((d.scale - _scale) * 1000).toInt();
      _scale = d.scale;

      if (scale != 0) {
        if (widget.isCamera) return;
        await bind.sessionSendPointer(
            sessionId: sessionId,
            msg: json.encode(
                PointerEventToRust(kPointerEventKindTouch, 'scale', scale)
                    .toJson()));
      }
    } else {
      // mobile
      if (handleTouch) {
        // Custom v3: a two-finger drag (fingers moving together, scale
        // ~ 1) is a left-button drag on the remote; a real pinch still
        // zooms/pans the canvas as before.
        if (_v3TwoFingerDragActive) {
          if ((d.scale - 1.0).abs() >= 0.1) {
            // Turned into a pinch: release the button, fall through to zoom.
            _v3TwoFingerDragActive = false;
            await inputModel.sendMouse('up', MouseButtons.left);
          } else {
            await ffi.cursorModel
                .updatePan(d.focalPointDelta, d.focalPoint, handleTouch);
            return;
          }
        } else if ((d.scale - 1.0).abs() < 0.1 &&
            d.focalPointDelta.distance > 2) {
          final isMoved = await ffi.cursorModel
              .move(d.focalPoint.dx, d.focalPoint.dy);
          if (isMoved) {
            await inputModel.sendMouse('down', MouseButtons.left);
            _v3TwoFingerDragActive = true;
          }
          return;
        }
      }
      ffi.canvasModel.updateScale(d.scale / _scale, d.focalPoint);
      _scale = d.scale;
      ffi.canvasModel.panX(d.focalPointDelta.dx);
      ffi.canvasModel.panY(d.focalPointDelta.dy);
    }
  }

  onTwoFingerScaleEnd(ScaleEndDetails d) async {
    // Custom v3: any two-finger drag ends here (the left-up below
    // already covers its release).
    _v3TwoFingerDragActive = false;
    if (isNotTouchBasedDevice()) {
      return;
    }
    if ((isDesktop || isWebDesktop)) {
      if (widget.isCamera) return;
      await bind.sessionSendPointer(
          sessionId: sessionId,
          msg: json.encode(
              PointerEventToRust(kPointerEventKindTouch, 'scale', 0).toJson()));
    } else {
      // mobile
      _scale = 1;
      // No idea why we need to set the view style to "" here.
      // bind.sessionSetViewStyle(sessionId: sessionId, value: "");
    }
    if (!isSpecialHoldDragActive) {
      await inputModel.sendMouse('up', MouseButtons.left);
    }
  }

  get onThreeFingerVerticalDragUpdate => ffi.ffiModel.isPeerAndroid
      ? null
      : (d) {
          _mouseScrollIntegral += d.delta.dy / 4;
          if (_mouseScrollIntegral > 1) {
            inputModel.scroll(1);
            _mouseScrollIntegral = 0;
          } else if (_mouseScrollIntegral < -1) {
            inputModel.scroll(-1);
            _mouseScrollIntegral = 0;
          }
        };

  makeGestures(BuildContext context) {
    return <Type, GestureRecognizerFactory>{
      // Official
      TapGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
              () => TapGestureRecognizer(), (instance) {
        instance
          ..onTapDown = onTapDown
          ..onTapUp = onTapUp
          ..onTap = onTap;
      }),
      DoubleTapGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<DoubleTapGestureRecognizer>(
              () => DoubleTapGestureRecognizer(), (instance) {
        instance
          ..onDoubleTapDown = onDoubleTapDown
          ..onDoubleTap = onDoubleTap;
      }),
      LongPressGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
              () => LongPressGestureRecognizer(), (instance) {
        instance
          ..onLongPressDown = onLongPressDown
          ..onLongPressUp = onLongPressUp
          ..onLongPress = onLongPress
          ..onLongPressMoveUpdate = onLongPressMoveUpdate;
      }),
      // Customized
      HoldTapMoveGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<HoldTapMoveGestureRecognizer>(
              () => HoldTapMoveGestureRecognizer(),
              (instance) => instance
                ..onHoldDragStart = onHoldDragStart
                ..onHoldDragUpdate = onHoldDragUpdate
                ..onHoldDragCancel = onHoldDragEnd
                ..onHoldDragEnd = onHoldDragEnd),
      DoubleFinerTapGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<DoubleFinerTapGestureRecognizer>(
              () => DoubleFinerTapGestureRecognizer(), (instance) {
        instance
          ..onDoubleFinerTap = onDoubleFinerTap
          ..onDoubleFinerTapDown = onDoubleFinerTapDown;
      }),
      CustomTouchGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<CustomTouchGestureRecognizer>(
              () => CustomTouchGestureRecognizer(), (instance) {
        instance.onOneFingerPanStart =
            (DragStartDetails d) => onOneFingerPanStart(context, d);
        instance
          ..onOneFingerPanUpdate = onOneFingerPanUpdate
          ..onOneFingerPanEnd = onOneFingerPanEnd
          ..onOneFingerPanCancel = onOneFingerPanCancel
          ..onTwoFingerScaleStart = onTwoFingerScaleStart
          ..onTwoFingerScaleUpdate = onTwoFingerScaleUpdate
          ..onTwoFingerScaleEnd = onTwoFingerScaleEnd
          ..onThreeFingerVerticalDragUpdate = onThreeFingerVerticalDragUpdate;
      }),
    };
  }
}

class RawPointerMouseRegion extends StatelessWidget {
  final InputModel inputModel;
  final Widget child;
  final MouseCursor? cursor;
  final PointerEnterEventListener? onEnter;
  final PointerExitEventListener? onExit;
  final PointerDownEventListener? onPointerDown;
  final PointerUpEventListener? onPointerUp;

  RawPointerMouseRegion({
    this.onEnter,
    this.onExit,
    this.cursor,
    this.onPointerDown,
    this.onPointerUp,
    required this.inputModel,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerHover: inputModel.onPointHoverImage,
      onPointerDown: (evt) {
        onPointerDown?.call(evt);
        inputModel.onPointDownImage(evt);
      },
      onPointerUp: (evt) {
        onPointerUp?.call(evt);
        inputModel.onPointUpImage(evt);
      },
      onPointerMove: inputModel.onPointMoveImage,
      onPointerSignal: inputModel.onPointerSignalImage,
      onPointerPanZoomStart: inputModel.onPointerPanZoomStart,
      onPointerPanZoomUpdate: inputModel.onPointerPanZoomUpdate,
      onPointerPanZoomEnd: inputModel.onPointerPanZoomEnd,
      child: MouseRegion(
        cursor: inputModel.isViewOnly
            ? MouseCursor.defer
            : (cursor ?? MouseCursor.defer),
        onEnter: onEnter,
        onExit: onExit,
        child: child,
      ),
    );
  }
}

class CameraRawPointerMouseRegion extends StatelessWidget {
  final InputModel inputModel;
  final Widget child;
  final PointerEnterEventListener? onEnter;
  final PointerExitEventListener? onExit;
  final PointerDownEventListener? onPointerDown;
  final PointerUpEventListener? onPointerUp;

  CameraRawPointerMouseRegion({
    this.onEnter,
    this.onExit,
    this.onPointerDown,
    this.onPointerUp,
    required this.inputModel,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerHover: (evt) {
        final offset = evt.position;
        double x = offset.dx;
        double y = max(0.0, offset.dy);
        inputModel.handlePointerDevicePos(
            kPointerEventKindMouse, x, y, true, kMouseEventTypeDefault);
      },
      onPointerDown: (evt) {
        onPointerDown?.call(evt);
      },
      onPointerUp: (evt) {
        onPointerUp?.call(evt);
      },
      child: MouseRegion(
        cursor: MouseCursor.defer,
        onEnter: onEnter,
        onExit: onExit,
        child: child,
      ),
    );
  }
}
