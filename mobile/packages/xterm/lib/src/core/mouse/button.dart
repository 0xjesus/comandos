enum TerminalMouseButton {
  left(id: 0),

  middle(id: 1),

  right(id: 2),

  wheelUp(id: 64, isWheel: true),
  wheelDown(id: 64 + 1, isWheel: true),
  wheelLeft(id: 64 + 2, isWheel: true),
  wheelRight(id: 64 + 3, isWheel: true),
  ;

  /// The id that is used to report a button press or release to the terminal.
  ///
  /// The wheel is reported as buttons 0-3 with 64 added (xterm ctlseqs:
  /// "wheel mice may return buttons 4 and 5 ... the same event codes as
  /// buttons 1 and 2, except that 64 is added").
  ///
  /// These used to be 64 + 4 .. 64 + 7. Bit 2 (value 4) is the Shift
  /// modifier, so every notch reached the program as Shift+wheel: tmux looks
  /// up `S-WheelUpPane`, which nothing binds, instead of `WheelUpPane`.
  final int id;

  /// Whether this button is a mouse wheel button.
  final bool isWheel;

  const TerminalMouseButton({required this.id, this.isWheel = false});
}
