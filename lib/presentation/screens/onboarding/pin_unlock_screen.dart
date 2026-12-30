import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/theme/stellar_theme.dart';
import '../../../l10n/stellar_translations.dart';
import '../../../domain/models/call_session.dart';
import '../../state/app_lock_controller.dart';
import '../../state/app_providers.dart';
import '../../state/security_providers.dart';
import '../../widgets/stellar_onboarding_background.dart';

class PinUnlockScreen extends ConsumerStatefulWidget {
  const PinUnlockScreen({super.key});

  @override
  ConsumerState<PinUnlockScreen> createState() => _PinUnlockScreenState();
}

class _PinUnlockScreenState extends ConsumerState<PinUnlockScreen> {
  final _pinController = TextEditingController();
  String? _error;
  bool _checking = false;
  Future<bool>? _windowsPin;

  @override
  void initState() {
    super.initState();
    if (ref.read(appLockControllerProvider).usesWindowsHello) {
      _windowsPin = ref.read(platformKeyStoreProvider).hasPin();
    }
  }

  Future<void> _retryHello() async {
    if (_checking) return;
    setState(() => _checking = true);
    final verified = await ref.read(appLockControllerProvider).authenticate();
    if (!mounted) return;
    if (verified) {
      context.go('/chats');
    } else {
      setState(() => _checking = false);
    }
  }

  Future<void> _unlock() async {
    final pin = _pinController.text;

    if (pin.length < 4) {
      setState(() => _error = 'Enter your PIN.');
      return;
    }

    setState(() {
      _checking = true;
      _error = null;
    });

    final keyStore = ref.read(platformKeyStoreProvider);
    final valid = await keyStore.verifyPin(pin);

    if (!mounted) return;

    if (valid) {
      await keyStore.resetPinFailedAttempts();
      ref.read(isUnlockedProvider.notifier).state = true;
      final pendingCallId = ref.read(pendingIncomingCallNavigationProvider);
      final coordinator = ref.read(callCoordinatorProvider);
      final session = coordinator.activeSession;
      final offer = coordinator.lastSignal;
      if (pendingCallId != null &&
          session != null &&
          session.callId == pendingCallId &&
          session.state == CallState.ringing &&
          offer?.type == 'offer' &&
          offer?.session.callId == pendingCallId) {
        ref.read(pendingIncomingCallNavigationProvider.notifier).state = null;
        final kind = session.kind == CallKind.video ? 'video' : 'voice';
        context.go(
          '/call/$kind/${Uri.encodeComponent(session.localChatId)}?incoming=1',
        );
      } else {
        ref.read(pendingIncomingCallNavigationProvider.notifier).state = null;
        context.go('/chats');
      }
    } else {
      final attempts =
          await keyStore.incrementPinFailedAttempts();

      if (attempts >= 4) {
        setState(() {
          _checking = false;
          _error =
              'Too many incorrect PIN attempts. Stellar is being reset.';
        });

        _pinController.clear();

        try {
          await ref.read(wantedModeControllerProvider).wipeAndLock();
        } finally {
          if (mounted) {
            context.go('/onboarding/welcome');
          }
        }
        return;
      }

      setState(() {
        _checking = false;
        _error =
            '${stellarText(context, 'Incorrect PIN. Attempts remaining:')} ${4 - attempts}.';
      });
      _pinController.clear();
    }
  }

  @override
  void dispose() {
    _pinController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pin = _windowsPin;
    if (pin == null) return _buildPin(context);
    return FutureBuilder<bool>(
      future: pin,
      builder: (context, state) {
        if (state.data == true) return _buildPin(context);
        // A Windows Hello-only user must never be asked to guess a missing
        // PIN or incur a failed attempt for cancelling a system prompt.
        final waiting = _checking || state.connectionState != ConnectionState.done;
        return Scaffold(
          body: StellarOnboardingBackground(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.lock_outline, size: 48),
                    const SizedBox(height: 16),
                    Text(stellarText(context, 'Unlock Stellar ECC')),
                    const SizedBox(height: 16),
                    if (waiting)
                      const CircularProgressIndicator()
                    else if (state.hasError)
                      FilledButton(
                        onPressed: () => setState(() {
                          _windowsPin = ref.read(platformKeyStoreProvider).hasPin();
                        }),
                        child: Text(stellarText(context, 'Try again')),
                      )
                    else
                      FilledButton(
                        onPressed: _retryHello,
                        child: Text("Windows Hello · ${stellarText(context, 'Try again')}"),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildPin(BuildContext context) {
    return Scaffold(
      body: StellarOnboardingBackground(
        child: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Icon(
                Icons.lock_outline,
                color: StellarColors.accentBlue,
                size: 48,
              ),
              const SizedBox(height: 20),
              Text(
                stellarText(context, 'Unlock Stellar ECC'),
                style: TextStyle(
                  fontSize: 26,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                stellarText(context, 'Enter your PIN to access your messages.'),
                style: TextStyle(
                  color: StellarColors.textSecondary,
                ),
              ),
              const SizedBox(height: 28),
              TextField(
                controller: _pinController,
                obscureText: true,
                keyboardType: TextInputType.number,
                maxLength: 6,
                autofocus: true,
                onSubmitted: (_) => _unlock(),
                decoration: InputDecoration(
                  labelText: stellarText(context, 'PIN'),
                  errorText: _error,
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: _checking ? null : _unlock,
                  child: Text(_checking ? stellarText(context, "Checking...") : stellarText(context, "Unlock")),
                ),
              ),
              const SizedBox(height: 24),
            ],
          ),
          ),
        ),
      ),
    );
  }
}
