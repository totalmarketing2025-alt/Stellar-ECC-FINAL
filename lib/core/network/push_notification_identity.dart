import 'package:crypto/crypto.dart';

/// Stable, opaque identity shared by the FCM system alert and the local
/// notification for the same encrypted relay envelope.
String messageNotificationKey(List<int> envelopeBytes) =>
    sha256.convert(envelopeBytes).toString();
