import 'package:flutter_test/flutter_test.dart';
import 'package:stellar_ecc/core/calls/call_signal_router.dart';
import 'package:stellar_ecc/core/calls/pending_incoming_call_gate.dart';
import 'package:stellar_ecc/domain/models/call_session.dart';

void main() {
  CallSession session({
    String callId = 'call-1',
    String chatId = 'chat-1',
    CallKind kind = CallKind.voice,
    String remote = 'alice',
  }) =>
      CallSession(
        callId: callId,
        chatId: chatId,
        kind: kind,
        state: CallState.ringing,
        remoteNickname: remote,
      );

  CallSignal terminal(CallSession value, [String type = 'end']) =>
      CallSignal(session: value, type: type, payload: const {});

  test('end during Android check suppresses the pending offer', () {
    final gate = PendingIncomingCallGate();
    final incoming = session();

    expect(gate.begin(incoming), isTrue);
    expect(gate.captureTermination(terminal(incoming)), isTrue);
    expect(gate.wasTerminated(incoming), isTrue);
    expect(gate.isPending(incoming), isTrue);

    gate.finish(incoming);
    expect(gate.isPending(incoming), isFalse);
    expect(gate.begin(incoming), isFalse);
  });

  test('reject during Android check suppresses the pending offer', () {
    final gate = PendingIncomingCallGate();
    final incoming = session();

    expect(gate.begin(incoming), isTrue);
    expect(gate.captureTermination(terminal(incoming, 'reject')), isTrue);
    expect(gate.wasTerminated(incoming), isTrue);
  });

  test('a terminal signal received before its offer suppresses reordering', () {
    final gate = PendingIncomingCallGate();
    final incoming = session();

    expect(gate.captureTermination(terminal(incoming)), isFalse);
    expect(gate.begin(incoming), isFalse);
  });

  test('identity mismatch cannot terminate a different pending call', () {
    final gate = PendingIncomingCallGate();
    final incoming = session();

    expect(gate.begin(incoming), isTrue);
    expect(
      gate.captureTermination(
        terminal(session(chatId: 'another-chat')),
      ),
      isFalse,
    );
    expect(gate.wasTerminated(incoming), isFalse);
    expect(gate.isPending(incoming), isTrue);
  });

  test('markers expire and clear removes pending state', () {
    var now = DateTime(2026, 12, 4);
    final gate = PendingIncomingCallGate(now: () => now);
    final incoming = session();

    gate.captureTermination(terminal(incoming));
    expect(gate.begin(incoming), isFalse);

    now = now.add(const Duration(minutes: 3));
    expect(gate.begin(incoming), isTrue);
    gate.clear();
    expect(gate.isPending(incoming), isFalse);
    expect(gate.wasTerminated(incoming), isFalse);
  });
}
