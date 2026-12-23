import 'package:flutter/widgets.dart';
import 'package:xterm/core.dart';
import 'package:xterm/src/ui/infinite_scroll_view.dart';

/// Handles scrolling gestures in the alternate screen buffer. In alternate
/// screen buffer, the terminal don't have a scrollback buffer, instead, the
/// scroll gestures are converted to escape sequences based on the current
/// report mode declared by the application.
class TerminalScrollGestureHandler extends StatefulWidget {
  const TerminalScrollGestureHandler({
    super.key,
    required this.terminal,
    required this.getCellOffset,
    required this.getLineHeight,
    this.simulateScroll = true,
    required this.child,
  });

  final Terminal terminal;

  /// Returns the cell offset for the pixel offset.
  final CellOffset Function(Offset) getCellOffset;

  /// Returns the pixel height of lines in the terminal.
  final double Function() getLineHeight;

  /// Whether to simulate scroll events in the terminal when the application
  /// doesn't declare it supports mouse wheel events. true by default as it
  /// is the default behavior of most terminals.
  final bool simulateScroll;

  final Widget child;

  @override
  State<TerminalScrollGestureHandler> createState() =>
      _TerminalScrollGestureHandlerState();
}

class _TerminalScrollGestureHandlerState
    extends State<TerminalScrollGestureHandler> {
  /// Whether the application is in alternate screen buffer. If false, then this
  /// widget does nothing.
  var isAltBuffer = false;

  /// Scroll distance of one mouse wheel notch on the desktop embedders
  /// (GTK reports 53 logical pixels per notch).
  static const double wheelNotchPixels = 53.0;

  /// Arrow keys sent per notch when the application did not ask for mouse
  /// reports and the wheel is simulated with cursor keys.
  static const int simulatedLinesPerNotch = 3;

  /// Largest jump of the scroll offset, in notches, taken as user input.
  static const int maxNotchesPerEvent = 8;

  /// Wheel reports already sent, counted in whole notches of the scroll
  /// offset. The fraction of a notch stays in the scroll position itself, so
  /// small touchpad deltas add up instead of being dropped.
  var lastWheelStep = 0;

  /// Same bookkeeping for simulated cursor keys, in thirds of a notch.
  var lastArrowStep = 0;

  /// This variable tracks the last offset where the scroll gesture started.
  /// Used to calculate the cell offset of the terminal mouse event.
  var lastPointerPosition = Offset.zero;

  @override
  void initState() {
    widget.terminal.addListener(_onTerminalUpdated);
    isAltBuffer = widget.terminal.isUsingAltBuffer;
    super.initState();
  }

  @override
  void dispose() {
    widget.terminal.removeListener(_onTerminalUpdated);
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant TerminalScrollGestureHandler oldWidget) {
    if (oldWidget.terminal != widget.terminal) {
      oldWidget.terminal.removeListener(_onTerminalUpdated);
      widget.terminal.addListener(_onTerminalUpdated);
      isAltBuffer = widget.terminal.isUsingAltBuffer;
    }
    super.didUpdateWidget(oldWidget);
  }

  void _onTerminalUpdated() {
    if (isAltBuffer != widget.terminal.isUsingAltBuffer) {
      isAltBuffer = widget.terminal.isUsingAltBuffer;
      // The scrollable is rebuilt with the buffer, starting again at zero.
      lastWheelStep = 0;
      lastArrowStep = 0;
      setState(() {});
    }
  }

  /// Sends one wheel report to the application. Returns false when the
  /// application does not listen to the mouse wheel.
  bool _sendWheelEvent(bool up) {
    final position = widget.getCellOffset(lastPointerPosition);

    return widget.terminal.mouseInput(
      up ? TerminalMouseButton.wheelUp : TerminalMouseButton.wheelDown,
      TerminalMouseButtonState.down,
      position,
    );
  }

  /// Translates the scroll offset into wheel reports: one per notch, like
  /// every terminal emulator. The application decides how many lines a
  /// report scrolls (tmux copy-mode: 5, vim: 3).
  ///
  /// It used to send one report per text line of travel, two or three per
  /// notch, which tmux multiplied into 10-15 lines.
  ///
  /// When the application does not take wheel reports and [simulateScroll]
  /// is on, the wheel becomes cursor keys, [simulatedLinesPerNotch] a notch.
  void _onScroll(double offset) {
    final wheelStep = (offset / wheelNotchPixels).floor();
    final arrowStep =
        (offset * simulatedLinesPerNotch / wheelNotchPixels).floor();

    final wheelDelta = wheelStep - lastWheelStep;
    final arrowDelta = arrowStep - lastArrowStep;
    lastWheelStep = wheelStep;
    lastArrowStep = arrowStep;

    // No real input moves this far in one event: the baseline was stale (the
    // scroll position was recreated or restored). Resync without flooding
    // the application with reports.
    if (wheelDelta.abs() > maxNotchesPerEvent) return;

    final listensToWheel = widget.terminal.mouseMode != MouseMode.none &&
        widget.terminal.mouseMode != MouseMode.clickOnly;

    if (listensToWheel) {
      for (var i = 0; i < wheelDelta.abs(); i++) {
        if (!_sendWheelEvent(wheelDelta < 0)) break;
      }
      return;
    }

    if (!widget.simulateScroll) return;

    for (var i = 0; i < arrowDelta.abs(); i++) {
      widget.terminal.keyInput(
        arrowDelta < 0 ? TerminalKey.arrowUp : TerminalKey.arrowDown,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!isAltBuffer) {
      return widget.child;
    }

    return Listener(
      onPointerSignal: (event) {
        lastPointerPosition = event.position;
      },
      onPointerDown: (event) {
        lastPointerPosition = event.position;
      },
      child: InfiniteScrollView(
        onScroll: _onScroll,
        child: widget.child,
      ),
    );
  }
}
