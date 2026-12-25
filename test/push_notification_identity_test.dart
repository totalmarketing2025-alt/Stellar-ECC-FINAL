import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/core/network/push_notification_identity.dart';

void main() {
  test('message notification identity is the SHA-256 of the envelope bytes', () {
    expect(
      messageNotificationKey(const <int>[]),
      'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
    );
    expect(
      messageNotificationKey(const <int>[1, 2, 3]),
      messageNotificationKey(const <int>[1, 2, 3]),
    );
    expect(
      messageNotificationKey(const <int>[1, 2, 3]),
      isNot(messageNotificationKey(const <int>[1, 2, 4])),
    );
  });
}
