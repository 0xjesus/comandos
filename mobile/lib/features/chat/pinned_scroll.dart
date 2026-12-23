import 'package:flutter/widgets.dart';

/// Scroll controller of the chat feed (`.cv-feed`).
///
/// A browser keeps `scrollTop` when the page grows and the web chat then
/// sets it to the end if the reader was there. Here the same happens inside
/// layout, so no frame ever shows the feed away from where it must be:
///
/// * while [shouldPin] says so, the end of the feed stays at the bottom of
///   the view whenever the content or the view changes size (a new message,
///   a bubble that grows, the keyboard);
/// * [keepDistanceFromBottomOnce] keeps what the reader sees in place while
///   the feed changes size above it, when every message is laid out;
/// * [moveOrigin] does it for the lazy feed, where older messages go in a
///   sliver above the viewport's centre and only the origin moves.
class PinnedScrollController extends ScrollController {
  PinnedScrollController({required this.shouldPin, this.trailingExtent});

  final bool Function() shouldPin;

  /// How long the feed is from the viewport's centre (offset 0) to its end,
  /// when the feed has content before the centre; null when unknown.
  final double? Function()? trailingExtent;
  double? _keepFromBottom;

  /// The offset that shows the end of the feed: `maxScrollExtent`, except
  /// when what follows the centre is shorter than the view and there is
  /// content before it (older messages above the last answer). Then the end
  /// of the feed sits at the bottom of the view, with the older messages
  /// above it, instead of half a view left empty.
  double bottomOf(double min, double max, double viewport) {
    if (max > 0 || min >= 0) return max;
    final double? after = trailingExtent?.call();
    return after == null ? max : (after - viewport).clamp(min, max);
  }

  /// [bottomOf] the feed as it is laid out now.
  double get bottom {
    final ScrollPosition p = position;
    return bottomOf(p.minScrollExtent, p.maxScrollExtent, p.viewportDimension);
  }

  /// The next change of size keeps the current distance to the end.
  void keepDistanceFromBottomOnce() {
    if (!hasClients) return;
    final ScrollPosition p = position;
    if (p.hasContentDimensions) _keepFromBottom = p.maxScrollExtent - p.pixels;
  }

  /// The viewport's centre moved to a place [edge] pixels from where it was
  /// (another message is now the origin of the feed): the offset follows, so
  /// what the reader sees stays put, and a fling goes on from there.
  void moveOrigin(double edge) {
    if (!hasClients || edge == 0) return;
    final ScrollPosition p = position;
    if (p is _PinnedPosition) {
      p.moveOrigin(edge);
    } else {
      p.correctPixels(p.pixels - edge);
    }
  }

  double? _target(double min, double max, double viewport) {
    final double? keep = _keepFromBottom;
    if (keep != null) {
      _keepFromBottom = null;
      return (max - keep).clamp(min, max);
    }
    return shouldPin() ? bottomOf(min, max, viewport) : null;
  }

  @override
  ScrollPosition createScrollPosition(ScrollPhysics physics, ScrollContext context, ScrollPosition? oldPosition) =>
      _PinnedPosition(this, physics: physics, context: context, oldPosition: oldPosition, debugLabel: debugLabel);
}

class _PinnedPosition extends ScrollPositionWithSingleContext {
  _PinnedPosition(
    this._owner, {
    required super.physics,
    required super.context,
    super.oldPosition,
    super.debugLabel,
  });

  final PinnedScrollController _owner;
  double? _lastMax;
  double? _lastViewport;
  double? _lastAfter;

  bool get _userMoving => activity is DragScrollActivity || activity is BallisticScrollActivity;

  void moveOrigin(double edge) {
    final bool flung = activity is BallisticScrollActivity;
    final double velocity = activity?.velocity ?? 0;
    correctPixels(pixels - edge);
    // A fling aims at an offset of the old origin: start it again from here.
    if (flung) goBallistic(velocity);
  }

  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    final bool hasKeep = _owner._keepFromBottom != null;
    // A feed shorter than the view after its centre grows without moving
    // `maxScrollExtent` (it stays 0): its own length says it changed.
    final double? after = minScrollExtent < 0 && maxScrollExtent <= 0 ? _owner.trailingExtent?.call() : null;
    final bool sizeChanged = _lastMax == null ||
        (maxScrollExtent - _lastMax!).abs() > 0.5 ||
        _lastViewport == null ||
        (viewportDimension - _lastViewport!).abs() > 0.5 ||
        ((after ?? 0) - (_lastAfter ?? 0)).abs() > 0.5;
    _lastMax = maxScrollExtent;
    _lastViewport = viewportDimension;
    _lastAfter = after;

    if (hasPixels && (hasKeep || (sizeChanged && !_userMoving))) {
      final double? target = _owner._target(minScrollExtent, maxScrollExtent, viewportDimension);
      if (target != null && (target - pixels).abs() > 0.01) {
        correctPixels(target);
        return false;
      }
    }
    return super.applyContentDimensions(minScrollExtent, maxScrollExtent);
  }
}
