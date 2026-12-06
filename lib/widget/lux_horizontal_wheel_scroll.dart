import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

/// Translates vertical mouse-wheel scrolling and vertical two-finger trackpad
/// pan gestures into horizontal scrolling on [controller], so horizontal filter
/// bars can be scrolled comfortably with any scroll wheel or trackpad.
class LuxHorizontalWheelScroll extends StatefulWidget {
  final ScrollController controller;
  final Widget child;

  const LuxHorizontalWheelScroll({
    super.key,
    required this.controller,
    required this.child,
  });

  @override
  State<LuxHorizontalWheelScroll> createState() =>
      _LuxHorizontalWheelScrollState();
}

class _LuxHorizontalWheelScrollState extends State<LuxHorizontalWheelScroll> {
  final Map<int, bool?> _verticalPanLock = {};

  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || widget.controller.positions.length != 1) {
      return;
    }
    final dx = event.scrollDelta.dx;
    final dy = event.scrollDelta.dy;
    if (dy == 0.0 || dy.abs() <= dx.abs()) return;

    final pos = widget.controller.position;
    if (pos.maxScrollExtent <= pos.minScrollExtent) return;

    final target = (pos.pixels + dy).clamp(pos.minScrollExtent, pos.maxScrollExtent);
    if (target == pos.pixels) return;

    GestureBinding.instance.pointerSignalResolver.register(
      event,
      (PointerEvent resolved) {
        if (widget.controller.positions.length != 1) return;
        widget.controller.position.pointerScroll(dy);
        (resolved as PointerScrollEvent).respond(allowPlatformDefault: false);
      },
    );
  }

  void _onPointerPanZoomStart(PointerPanZoomStartEvent event) {
    _verticalPanLock[event.pointer] = null;
  }

  void _onPointerPanZoomUpdate(PointerPanZoomUpdateEvent event) {
    if (event.scale != 1.0 || event.rotation != 0.0) {
      _verticalPanLock[event.pointer] = false;
      return;
    }

    var locked = _verticalPanLock[event.pointer];
    if (locked == null) {
      if (event.pan.dx == 0.0 && event.pan.dy != 0.0) {
        locked = true;
      } else if (event.pan.dy == 0.0 && event.pan.dx != 0.0) {
        locked = false;
      } else if (event.pan.distance >= 4.0) {
        locked = event.pan.dy.abs() > event.pan.dx.abs();
      } else {
        return;
      }
      _verticalPanLock[event.pointer] = locked;
    }

    if (!locked || widget.controller.positions.length != 1) return;
    final pos = widget.controller.position;
    if (pos.maxScrollExtent <= pos.minScrollExtent) return;

    final next = (pos.pixels - event.panDelta.dy)
        .clamp(pos.minScrollExtent, pos.maxScrollExtent);
    if (next != pos.pixels) {
      widget.controller.jumpTo(next);
    }
  }

  void _onPointerPanZoomEnd(PointerPanZoomEndEvent event) {
    _verticalPanLock.remove(event.pointer);
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerSignal: _onPointerSignal,
      onPointerPanZoomStart: _onPointerPanZoomStart,
      onPointerPanZoomUpdate: _onPointerPanZoomUpdate,
      onPointerPanZoomEnd: _onPointerPanZoomEnd,
      child: widget.child,
    );
  }
}
