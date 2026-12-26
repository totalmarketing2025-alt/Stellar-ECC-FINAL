import 'dart:io';

/// On Windows a relay replay after sleep can contain an older invitation.
/// Bound ringing to the original offer. Other platforms keep their own
/// watchdog and native call timeout behavior.
Duration incomingRingTimeout(Object? sentAt, {bool? windows, int? nowMs}) {
  const limit = Duration(seconds: 45);
  if (!(windows ?? Platform.isWindows)) return limit;
  if (sentAt is! int) return Duration.zero;
  final elapsed = (nowMs ?? DateTime.now().millisecondsSinceEpoch) - sentAt;
  if (elapsed.abs() >= limit.inMilliseconds) return Duration.zero;
  if (elapsed <= 0) return limit;
  return Duration(milliseconds: limit.inMilliseconds - elapsed);
}
