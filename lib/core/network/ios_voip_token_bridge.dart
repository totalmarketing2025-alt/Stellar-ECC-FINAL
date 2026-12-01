import 'package:flutter/services.dart';

class IosVoipRegistration {
  const IosVoipRegistration({
    required this.token,
    required this.environment,
  });

  final String token;
  final String environment;

  static const MethodChannel _channel =
      MethodChannel('ecc.stellar.app/ios_voip');

  static Future<IosVoipRegistration?> current() async {
    try {
      final value = await _channel.invokeMapMethod<String, dynamic>(
        'getVoipToken',
      );
      final token = value?['token'] as String?;
      final environment = value?['environment'] as String?;
      if (token == null || token.isEmpty || environment == null ||
          (environment != 'development' && environment != 'production')) {
        return null;
      }
      return IosVoipRegistration(token: token, environment: environment);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  static void listen(void Function() onTokenChanged) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'voipTokenUpdated') onTokenChanged();
    });
  }
}
