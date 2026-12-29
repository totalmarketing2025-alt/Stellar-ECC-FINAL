import 'package:flutter/foundation.dart';

/// Only fixed event codes belong here. Never pass identifiers, user content,
/// exception text, or stack traces. The privacy test checks the call sites.
void debugEvent(String code) {
  if (kDebugMode) debugPrint('Stellar: $code');
}
