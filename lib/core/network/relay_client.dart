import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:crypto/crypto.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:web_socket_channel/status.dart' as ws_status;

import 'directory_client.dart';
import 'usage_counts.dart';
import '../calls/call_signal_cipher.dart';
import 'envelope.dart';
import '../crypto/signal_stores.dart';
import '../security/debug_event.dart';

class RelayDelivery {
  const RelayDelivery({
    required this.bytes,
    required this.deliveryId,
    required this.senderNickname,
    this.accountGeneration = 0,
  });

  final Uint8List bytes;
  final int accountGeneration;

  /// Non-null only for a queued relay delivery.
  final int? deliveryId;

  /// Authenticated sender identity supplied by the relay.
  ///
  /// This is routing metadata only. The encrypted envelope remains
  /// responsible for cryptographic authentication.
  final String? senderNickname;
}

class _PendingRelayDelivery {
  _PendingRelayDelivery({
    this.deliveryId,
    this.senderNickname,
  });

  final int? deliveryId;
  String? senderNickname;

  String? chunkTransferId;
  int? chunkCount;
  int nextChunkIndex = 0;
  final List<Uint8List> chunks = <Uint8List>[];

  bool get isChunked =>
      chunkTransferId != null &&
      chunkCount != null &&
      chunkCount! > 0;

  bool get isComplete =>
      isChunked &&
      nextChunkIndex == chunkCount &&
      chunks.length == chunkCount;
}

/// WebSocket client for the Stellar relay.
///
/// The relay only transports opaque bytes. Signal encryption/decryption
/// happens before/after transport and is never performed by this client.
class RelayClient {
  RelayClient({
    required this.relayUrl,
    required this.identityStore,
    this.callCipher,
  });

  final CallSignalCipher? callCipher;

  final String relayUrl;
  final StellarIdentityKeyStore identityStore;

  WebSocketChannel? _channel;
  StreamController<Uint8List>? _incomingController;
  StreamController<RelayDelivery>? _incomingDeliveryController;
  final StreamController<bool> _connectionStateController =
      StreamController<bool>.broadcast();

  // Broadcast streams drop events when there are no listeners.
  // Keep a small bounded delivery buffer during startup so a valid
  // relay delivery cannot be lost before RelayListener subscribes.
  static const _maxBufferedIncomingDeliveries = 128;
  static const _maxBufferedBytes = 16 * 1024 * 1024;
  int _bufferedBytes = 0;
  bool _needsReplay = false;
  int _accountGeneration = 0;
  final _confirming = <int, Future<void>>{};
  final List<RelayDelivery> _bufferedIncomingDeliveries =
      <RelayDelivery>[];

  final List<_PendingRelayDelivery> _pendingDeliveries =
      <_PendingRelayDelivery>[];

  _PendingRelayDelivery? _expectedChunkBinary;

  bool _manuallyDisconnected = false;
  int _backoffMs = 250;

  static const _maxBackoffMs = 30000;

  static const _challengePrefix =
      'STELLAR_RELAY_AUTH_CHALLENGE_V1:';

  static const _responsePrefix =
      'STELLAR_RELAY_AUTH_RESPONSE_V1:';

  static const _authOk =
      'STELLAR_RELAY_AUTH_OK_V1';

  static const _deliveryPrefix =
      'STELLAR_RELAY_DELIVERY_V1:';

  static const _senderPrefix =
      'STELLAR_RELAY_SENDER_V1:';

  static const _chunkPrefix =
      'STELLAR_RELAY_CHUNK_V1:';

  static const _ackPrefix =
      'STELLAR_RELAY_ACK_V1:';

  static const _ackOkPrefix =
      'STELLAR_RELAY_ACK_OK_V1:';

  // Transport-level confirmation for an outgoing envelope.
  static const _sendReceiptPrefix =
      'STELLAR_RELAY_SEND_V1:';

  static const _sendReceiptOkPrefix =
      'STELLAR_RELAY_SEND_OK_V1:';

  static const _uploadStartPrefix =
      'STELLAR_UPLOAD_START_V1:';

  static const _uploadFrameMagic = 'STUP1';

  static const _uploadAckPrefix =
      'STELLAR_UPLOAD_ACK_V1:';

  static const _uploadDonePrefix =
      'STELLAR_UPLOAD_DONE_V1:';

  static const _uploadErrorPrefix =
      'STELLAR_UPLOAD_ERROR_V1:';

  static const _uploadChunkSize = 128 * 1024;
  static const _uploadWindowSize = 4;
  // 8 MiB attachments are base64-encoded in the Signal message payload,
  // so the encrypted relay envelope can exceed 10.7 MiB.
  static const _uploadMaxBytes = 12 * 1024 * 1024;
  static const directEnvelopeMaxBytes = 512 * 1024;

  /// Receipt-based sends use the direct protocol only.
  /// Larger envelopes continue through the existing upload protocol.
  bool supportsSendReceipt(Uint8List envelopeBytes) =>
      envelopeBytes.length <= directEnvelopeMaxBytes;

  String? _lastPeer;

  Stream<Uint8List> get incoming =>
      (_incomingController ??=
              StreamController<Uint8List>.broadcast())
          .stream;

  Stream<RelayDelivery> get incomingDelivery =>
      (_incomingDeliveryController ??=
              StreamController<RelayDelivery>.broadcast(
                onListen: _flushBufferedIncomingDeliveries,
              ))
          .stream;

  void _emitIncomingDelivery(RelayDelivery delivery) {
    final controller = _incomingDeliveryController ??=
        StreamController<RelayDelivery>.broadcast(
          onListen: _flushBufferedIncomingDeliveries,
        );

    if (!controller.hasListener) {
      if (_needsReplay ||
          _bufferedIncomingDeliveries.length >= _maxBufferedIncomingDeliveries ||
          _bufferedBytes + delivery.bytes.length > _maxBufferedBytes) {
        // Do not partially consume an ordered backlog. No ACK was sent.
        _needsReplay = true;
        _bufferedIncomingDeliveries.clear();
        _bufferedBytes = 0;
        return;
      }
      _bufferedBytes += delivery.bytes.length;
      _bufferedIncomingDeliveries.add(delivery);
      return;
    }

    controller.add(delivery);
  }

  void _flushBufferedIncomingDeliveries() {
    final controller = _incomingDeliveryController;

    if (_needsReplay && controller != null && controller.hasListener) {
      _needsReplay = false;
      final channel = _channel;
      if (channel != null) {
        _handleDisconnect();
        unawaited(channel.sink.close(ws_status.normalClosure).then<void>(
          (_) {}, onError: (Object _) {},
        ));
      }
      return;
    }
    if (controller == null ||
        !controller.hasListener ||
        _bufferedIncomingDeliveries.isEmpty) {
      return;
    }

    final buffered =
        List<RelayDelivery>.from(_bufferedIncomingDeliveries);
    _bufferedIncomingDeliveries.clear();
    _bufferedBytes = 0;

    for (final delivery in buffered) {
      controller.add(delivery);
    }
  }

  bool get isConnected => _channel != null && _ready == true;
  Stream<bool> get connectionStateChanges =>
      _connectionStateController.stream;

  bool _lastPublishedConnectionState = false;

  void _publishConnectionState() {
    final connected = isConnected;
    if (connected == _lastPublishedConnectionState ||
        _connectionStateController.isClosed) {
      return;
    }
    _lastPublishedConnectionState = connected;
    _connectionStateController.add(connected);
  }

  Future<void> dispose() async {
    await disconnect();
    await _connectionStateController.close();
  }

  /// Fired after relay authentication completes, including after reconnect.
  Future<void> Function()? onReady;
  bool? _ready;
  Timer? _reconnectTimer;
  Timer? _presenceTimer;
  Future<void>? _connectFuture;
  DateTime? _lastPowerResume;
  Completer<void>? _authCompleter;
  final Map<int, Completer<void>> _ackWaiters =
      <int, Completer<void>>{};

  final Map<String, Completer<void>> _sendReceiptWaiters =
      <String, Completer<void>>{};

  final Map<String, Completer<Map<String, dynamic>>>
      _uploadAckWaiters =
      <String, Completer<Map<String, dynamic>>>{};

  /// A socket can still appear ready after a long sleep. Retire the transport
  /// without logging out or resetting the account's delivery generation.
  /// Ordinary tray restores only accelerate an outstanding reconnect.
  Future<void> resumeWindowsRelay({
    required String peer,
    required bool powerResume,
  }) async {
    if (_manuallyDisconnected || peer.isEmpty || _lastPeer != peer ||
        _connectFuture != null) return;
    if (powerResume) {
      final now = DateTime.now();
      final previous = _lastPowerResume;
      if (previous != null &&
          now.difference(previous).abs() < const Duration(seconds: 3)) return;
      _lastPowerResume = now;
    }
    if (isConnected) {
      if (!powerResume) return;
      final stale = _channel!;
      _handleDisconnect();
      // The client API accepts 1000 or an application code, not 1001.
      unawaited(stale.sink.close(ws_status.normalClosure).then<void>(
        (_) {}, onError: (Object _) {},
      ));
    }
    try {
      await connect(peer: peer);
    } catch (_) {
      // connect() schedules the ordinary retry with backoff when offline.
    }
  }

  Future<void> connect({
    required String peer,
  }) async {
    if (_lastPeer != null && _lastPeer != peer) {
      await disconnect();
    }
    if (_manuallyDisconnected) {
      _manuallyDisconnected = false;
    }

    _lastPeer = peer;

    final existing = _connectFuture;
    if (existing != null) {
      await existing;
      return;
    }

    final future = _connectInternal(peer);
    _connectFuture = future;

    try {
      await future;
    } finally {
      if (identical(_connectFuture, future)) {
        _connectFuture = null;
      }
    }
  }

  Future<void> _connectInternal(String peer) async {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;

    if (_channel != null && _ready == true) {
      return;
    }

    final base = Uri.parse(relayUrl);
    final uri = base.replace(
      queryParameters: {
        ...base.queryParameters,
        'peer': peer,
      },
    );

    WebSocketChannel? channel;

    try {
      final connectedChannel = WebSocketChannel.connect(uri);
      channel = connectedChannel;

      _channel = connectedChannel;
      _ready = false;
      _pendingDeliveries.clear();
      _expectedChunkBinary = null;

      debugEvent('RELAY_BEFORE_READY');
      await connectedChannel.ready.timeout(const Duration(seconds: 8));
      debugEvent('RELAY_AFTER_READY');

      if (!identical(_channel, channel) || _manuallyDisconnected) {
        await channel.sink.close(ws_status.normalClosure);
        return;
      }

      _ready = false;
      _authCompleter = Completer<void>();

      connectedChannel.stream.listen(
        (data) {
          if (!identical(_channel, connectedChannel)) {
            return;
          }

          if (data is List<int>) {
            final bytes = Uint8List.fromList(data);

            // Only consume a binary frame as a chunk when the immediately
            // preceding valid chunk-control frame selected this delivery.
            final chunkedPending = _expectedChunkBinary;
            _expectedChunkBinary = null;

            if (chunkedPending != null &&
                _pendingDeliveries.contains(chunkedPending) &&
                chunkedPending.isChunked &&
                chunkedPending.nextChunkIndex <
                    (chunkedPending.chunkCount ?? 0)) {
              chunkedPending.chunks.add(bytes);
              chunkedPending.nextChunkIndex++;

              if (chunkedPending.isComplete) {
                final totalLength = chunkedPending.chunks.fold<int>(
                  0,
                  (sum, chunk) => sum + chunk.length,
                );

                final reassembled = Uint8List(totalLength);
                var offset = 0;

                for (final chunk in chunkedPending.chunks) {
                  reassembled.setRange(
                    offset,
                    offset + chunk.length,
                    chunk,
                  );
                  offset += chunk.length;
                }

                _pendingDeliveries.remove(chunkedPending);

                (_incomingController ??=
                        StreamController<Uint8List>.broadcast())
                    .add(reassembled);

                _emitIncomingDelivery(
                  RelayDelivery(
                    accountGeneration: _accountGeneration,
                    bytes: reassembled,
                    deliveryId: chunkedPending.deliveryId,
                    senderNickname: chunkedPending.senderNickname,
                  ),
                );
              }

              return;
            }

            // A normal whole-envelope frame must not consume an unfinished
            // chunked delivery's routing metadata.
            _PendingRelayDelivery? pending;
            for (final candidate in _pendingDeliveries) {
              if (!candidate.isChunked) {
                pending = candidate;
                break;
              }
            }
            if (pending != null) {
              _pendingDeliveries.remove(pending);
            }

            (_incomingController ??=
                    StreamController<Uint8List>.broadcast())
                .add(bytes);

            _emitIncomingDelivery(
              RelayDelivery(
                accountGeneration: _accountGeneration,
                bytes: bytes,
                deliveryId: pending?.deliveryId,
                senderNickname: pending?.senderNickname,
              ),
            );
          } else if (data is String) {
            _expectedChunkBinary = null;

            if (data.startsWith(_uploadAckPrefix)) {
              try {
                final value = jsonDecode(
                  data.substring(_uploadAckPrefix.length),
                );
                if (value is Map<String, dynamic>) {
                  final uploadId = value['uploadId']?.toString() ?? '';
                  final type = value['type']?.toString() ?? '';
                  final index = value['index'] is int
                      ? value['index'] as int
                      : null;
                  final waiter = _uploadAckWaiters[
                    _uploadAckKey(uploadId, type, index)
                  ];
                  if (waiter != null && !waiter.isCompleted) {
                    waiter.complete(value);
                  }
                }
              } catch (_) {
                // Ignore malformed upload control frames.
              }
              return;
            }

            if (data.startsWith(_uploadErrorPrefix)) {
              try {
                final value = jsonDecode(
                  data.substring(_uploadErrorPrefix.length),
                );
                if (value is Map<String, dynamic>) {
                  final uploadId = value['uploadId']?.toString() ?? '';
                  final code = value['code']?.toString() ??
                      'upload_failed';
                  for (final entry in _uploadAckWaiters.entries.toList()) {
                    if (entry.key.startsWith('$uploadId:') &&
                        !entry.value.isCompleted) {
                      entry.value.completeError(
                        StateError('Relay upload failed: $code'),
                      );
                    }
                  }
                }
              } catch (_) {
                // Ignore malformed upload control frames.
              }
              return;
            }

            if (data.startsWith(_sendReceiptOkPrefix)) {
              final receiptId =
                  data.substring(_sendReceiptOkPrefix.length).trim();

              if (receiptId.isNotEmpty) {
                final waiter = _sendReceiptWaiters.remove(receiptId);
                if (waiter != null && !waiter.isCompleted) {
                  waiter.complete();
                }
              }

              return;
            }

            if (data.startsWith(_ackOkPrefix)) {
              final deliveryId = int.tryParse(
                data.substring(_ackOkPrefix.length),
              );

              if (deliveryId != null && deliveryId > 0) {
                final waiter = _ackWaiters.remove(deliveryId);

                if (waiter != null && !waiter.isCompleted) {
                  waiter.complete();
                }
              }

              return;
            }

            if (data.startsWith(_deliveryPrefix)) {
              final deliveryId = int.tryParse(
                data.substring(_deliveryPrefix.length),
              );

              if (deliveryId != null && deliveryId > 0) {
                _pendingDeliveries.add(
                  _PendingRelayDelivery(
                    deliveryId: deliveryId,
                  ),
                );
              }

              return;
            }

            if (data.startsWith(_senderPrefix)) {
              final sender = data
                  .substring(_senderPrefix.length)
                  .trim()
                  .toLowerCase();

              if (sender.isNotEmpty) {
                _PendingRelayDelivery? target;

                for (var i = _pendingDeliveries.length - 1;
                    i >= 0;
                    i--) {
                  final candidate = _pendingDeliveries[i];

                  if (candidate.senderNickname == null) {
                    target = candidate;
                    break;
                  }
                }

                if (target != null) {
                  target.senderNickname = sender;
                } else {
                  _pendingDeliveries.add(
                    _PendingRelayDelivery(
                      senderNickname: sender,
                    ),
                  );
                }
              }

              return;
            }

            if (data.startsWith(_chunkPrefix)) {
              final raw = data.substring(_chunkPrefix.length);
              final parts = raw.split(':');

              if (parts.length != 3) {
                return;
              }

              final transferId = parts[0].trim();
              final chunkIndex = int.tryParse(parts[1]);
              final chunkCount = int.tryParse(parts[2]);

              if (transferId.isEmpty ||
                  chunkIndex == null ||
                  chunkCount == null ||
                  chunkIndex < 0 ||
                  chunkCount <= 0 ||
                  chunkIndex >= chunkCount) {
                return;
              }

              _PendingRelayDelivery? target;

              for (final candidate in _pendingDeliveries) {
                if (candidate.chunkTransferId == transferId) {
                  target = candidate;
                  break;
                }
              }

              if (target == null) {
                /*
                 * Queued deliveries already have a delivery prefix.
                 * The transfer id is the same logical delivery id.
                 */
                for (var i = _pendingDeliveries.length - 1;
                    i >= 0;
                    i--) {
                  final candidate = _pendingDeliveries[i];

                  if (candidate.chunkTransferId == null &&
                      candidate.deliveryId?.toString() ==
                          transferId) {
                    target = candidate;
                    break;
                  }
                }
              }

              if (target == null) {
                /*
                 * Chunk transfers are currently used for queued
                 * deliveries and must be correlated to their
                 * explicit delivery id.
                 *
                 * Never attach an unexpected chunk stream to an
                 * arbitrary pending delivery.
                 */
                return;
              }

              if (target.chunkTransferId == null) {
                target.chunkTransferId = transferId;
                target.chunkCount = chunkCount;
                target.nextChunkIndex = 0;
                target.chunks.clear();
              }

              if (target.chunkTransferId != transferId ||
                  target.chunkCount != chunkCount ||
                  target.nextChunkIndex != chunkIndex) {
                return;
              }

              _expectedChunkBinary = target;
              return;
            }

            if (data.startsWith(_challengePrefix)) {
              unawaited(
                _authenticateRelay(
                  connectedChannel,
                  peer,
                  data.substring(_challengePrefix.length),
                ),
              );
              return;
            }

            // Only upgraded relays request keepalives, after authentication.
            if (data == 'STELLAR_PRESENCE_START_V1' &&
                identical(_channel, connectedChannel) && _ready == true) {
              _presenceTimer?.cancel();
              _presenceTimer = Timer.periodic(const Duration(seconds: 60), (timer) {
                if (!identical(_channel, connectedChannel) || _ready != true) {
                  timer.cancel();
                  return;
                }
                try {
                  connectedChannel.sink.add('STELLAR_PRESENCE_V1:${jsonEncode(UsageCounts.snapshot())}');
                  UsageCounts.reset();
                } catch (_) {
                  timer.cancel();
                }
              });
              return;
            }

            if (data == _authOk) {
              if (identical(_channel, channel)) {
                _backoffMs = 250;
                _ready = true;
                _publishConnectionState();

                final completer = _authCompleter;
                if (completer != null && !completer.isCompleted) {
                  completer.complete();
                }

                final readyCallback = onReady;
                if (readyCallback != null) {
                  unawaited(readyCallback().catchError((Object error) {
                    debugEvent('RELAY_READY_CALLBACK_FAILED');
                  }));
                }
              }
              return;
            }

            /*
             * Relay control frames must never enter the
             * encrypted envelope decoder.
             */
            return;
          }
        },
        onDone: () {
          if (identical(_channel, connectedChannel)) {
            _handleDisconnect();
          }
        },
        onError: (_) {
          if (identical(_channel, connectedChannel)) {
            _handleDisconnect();
          }
        },
        cancelOnError: true,
      );

      final authCompleter = _authCompleter;
      if (authCompleter != null) {
        await authCompleter.future.timeout(
          const Duration(seconds: 10),
          onTimeout: () {
            throw StateError('Relay authentication timed out');
          },
        );
      }

      if (!identical(_channel, channel) ||
          _manuallyDisconnected ||
          _ready != true) {
        throw StateError('Relay authentication failed');
      }
    } catch (_) {
      if (identical(_channel, channel)) {
        _channel = null;
        if (channel != null) {
          unawaited(channel.sink.close(ws_status.normalClosure).then<void>(
            (_) {}, onError: (Object _) {},
          ));
        }
        _ready = false;
        _publishConnectionState();
      }
      _scheduleReconnect();
      rethrow;
    }
  }

  Future<void> _authenticateRelay(
    WebSocketChannel channel,
    String peer,
    String challenge,
  ) async {
    if (!identical(_channel, channel) || _manuallyDisconnected) {
      return;
    }

    try {
      final nickname = peer.trim().toLowerCase();

      final identityKeyPair =
          await identityStore.getIdentityKeyPair();

      final registrationId =
          await identityStore.getLocalRegistrationId();

      const deviceId = 1;

      final message =
          DirectoryClient.buildRelayAuthMessage(
        nickname: nickname,
        deviceId: deviceId,
        registrationId: registrationId,
        challenge: challenge,
      );

      final signature = Curve.calculateSignature(
        identityKeyPair.getPrivateKey(),
        Uint8List.fromList(
          utf8.encode(message),
        ),
      );

      final payload = jsonEncode({
        'challenge': challenge,
        'clientPlatform': defaultTargetPlatform.name.toLowerCase(),
        'clientVersion': const String.fromEnvironment(
          'STELLAR_VERSION', defaultValue: '0.2.0+57',
        ),
        'deviceId': deviceId,
        'registrationId': registrationId,
        'signature': base64Encode(signature),
      });

      if (!identical(_channel, channel) ||
          _manuallyDisconnected) {
        return;
      }

      channel.sink.add(
        '$_responsePrefix$payload',
      );
    } catch (_) {
      if (identical(_channel, channel)) {
        try {
          await channel.sink.close(
            ws_status.policyViolation,
          );
        } catch (_) {}
      }
    }
  }

  void _handleDisconnect() {
    _presenceTimer?.cancel();
    _presenceTimer = null;
    final completer = _authCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.completeError(
        StateError('Relay connection disconnected before authentication'),
      );
    }

    _authCompleter = null;

    for (final waiter in _ackWaiters.values) {
      if (!waiter.isCompleted) {
        waiter.completeError(
          StateError(
            'Relay connection closed before ACK confirmation',
          ),
        );
      }
    }

    _ackWaiters.clear();

    for (final waiter in _uploadAckWaiters.values) {
      if (!waiter.isCompleted) {
        waiter.completeError(
          StateError(
            'Relay connection closed during attachment upload',
          ),
        );
      }
    }

    _uploadAckWaiters.clear();

    for (final waiter in _sendReceiptWaiters.values) {
      if (!waiter.isCompleted) {
        waiter.completeError(
          StateError(
            'Relay connection closed before send receipt confirmation',
          ),
        );
      }
    }

    _sendReceiptWaiters.clear();

    _channel = null;
    _ready = false;
    _pendingDeliveries.clear();
    _expectedChunkBinary = null;
    _publishConnectionState();

    if (!_manuallyDisconnected) {
      _scheduleReconnect();
    }
  }

  void _scheduleReconnect() {
    final peer = _lastPeer;

    if (peer == null || _manuallyDisconnected) {
      return;
    }

    if (_reconnectTimer?.isActive == true) {
      return;
    }

    final delay = _backoffMs;

    _reconnectTimer = Timer(
      Duration(milliseconds: delay),
      () async {
        _reconnectTimer = null;

        if (_manuallyDisconnected) {
          return;
        }

        _backoffMs =
            (_backoffMs * 2).clamp(250, _maxBackoffMs);

        try {
          await connect(peer: peer);
        } catch (_) {
          // connect() already scheduled the next reconnect.
        }
      },
    );
  }

  Future<Map<String, dynamic>> _waitForUploadAck(
    String uploadId,
    String type, {
    int? index,
    Duration timeout = const Duration(seconds: 90),
  }) async {
    final waiterKey = _uploadAckKey(uploadId, type, index);
    if (_uploadAckWaiters.containsKey(waiterKey)) {
      throw StateError('Upload ACK waiter already exists');
    }

    final completer = Completer<Map<String, dynamic>>();
    _uploadAckWaiters[waiterKey] = completer;

    try {
      return await completer.future.timeout(
        timeout,
        onTimeout: () => throw TimeoutException(
          'Timed out waiting for relay upload ACK',
        ),
      );
    } finally {
      if (identical(_uploadAckWaiters[waiterKey], completer)) {
        _uploadAckWaiters.remove(waiterKey);
      }
    }
  }

  String _uploadAckKey(String uploadId, String type, int? index) =>
      '$uploadId:$type:${index ?? ""}';

  String _newUploadId({String? stableId}) {
    if (stableId != null && stableId.isNotEmpty) {
      final digest = sha256.convert(utf8.encode('stellar-upload-v1:$stableId'));
      final bytes = digest.bytes.take(16).toList();
      bytes[6] = (bytes[6] & 0x0f) | 0x50;
      bytes[8] = (bytes[8] & 0x3f) | 0x80;
      final hex = bytes
          .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
          .join();
      return '${hex.substring(0, 8)}-'
          '${hex.substring(8, 12)}-'
          '${hex.substring(12, 16)}-'
          '${hex.substring(16, 20)}-'
          '${hex.substring(20, 32)}';
    }

    const digits = '0123456789abcdef';
    final random = Random.secure();
    final hex = List<String>.generate(
      32,
      (_) => digits[random.nextInt(digits.length)],
    ).join();

    return '${hex.substring(0, 8)}-'
        '${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-'
        '${hex.substring(16, 20)}-'
        '${hex.substring(20, 32)}';
  }

  void _requireUploadAck(
    Map<String, dynamic> ack, {
    required String type,
    required String uploadId,
    int? index,
  }) {
    if (ack['type'] != type || ack['uploadId'] != uploadId) {
      throw StateError('Unexpected relay upload ACK');
    }

    if (index != null && ack['index'] != index) {
      throw StateError('Relay acknowledged an unexpected chunk');
    }
  }

  Future<void> _sendLargeEnvelope(
    Uint8List envelopeBytes, {
    String? receiptId,
    void Function(int receivedBytes, int totalBytes)? onProgress,
    FutureOr<bool> Function()? canContinue,
  }) async {
    if (envelopeBytes.isEmpty ||
        envelopeBytes.length > _uploadMaxBytes) {
      throw ArgumentError(
        'Envelope size is outside the supported upload limit',
      );
    }

    final channel = _channel;
    if (channel == null || _ready != true) {
      throw StateError('Relay is not connected and ready');
    }

    final envelope = Envelope.decode(envelopeBytes);
    final recipient = envelope.recipientRoute;

    if (recipient.trim().isEmpty || recipient.length > 128) {
      throw ArgumentError('Invalid envelope recipient');
    }

    // Persisted receipt IDs give retried outbox sends the same upload ID.
    final uploadId = _newUploadId(stableId: receiptId);
    final chunkCount =
        (envelopeBytes.length + _uploadChunkSize - 1) ~/
            _uploadChunkSize;

    final startFuture = _waitForUploadAck(uploadId, 'started');
    onProgress?.call(0, envelopeBytes.length);
    channel.sink.add(
      '$_uploadStartPrefix${jsonEncode({
        'uploadId': uploadId,
        'recipient': recipient,
        'totalBytes': envelopeBytes.length,
        'chunkCount': chunkCount,
        if (receiptId != null) 'receiptId': receiptId,
      })}',
    );

    final startAck = await startFuture;
    _requireUploadAck(
      startAck,
      type: 'started',
      uploadId: uploadId,
    );

    final receivedIndexes = <int>{};
    final receivedRaw = startAck['receivedIndexes'];
    if (receivedRaw is List) {
      for (final value in receivedRaw) {
        if (value is int && value >= 0 && value < chunkCount) {
          receivedIndexes.add(value);
        }
      }
    }
    if (startAck['completed'] == true) {
      receivedIndexes.addAll(List<int>.generate(chunkCount, (i) => i));
    }

    var acknowledgedBytes = 0;
    for (final index in receivedIndexes) {
      final start = index * _uploadChunkSize;
      final end = (start + _uploadChunkSize < envelopeBytes.length)
          ? start + _uploadChunkSize
          : envelopeBytes.length;
      acknowledgedBytes += end - start;
    }
    onProgress?.call(acknowledgedBytes, envelopeBytes.length);

    var nextIndex = 0;
    var windowSize = 1;
    while (nextIndex < chunkCount) {
      if (!identical(_channel, channel) || _ready != true) {
        throw StateError('Relay disconnected during attachment upload');
      }

      final pending = <({int index, Future<Map<String, dynamic>> ack})>[];
      while (nextIndex < chunkCount && pending.length < windowSize) {
        final index = nextIndex++;
        if (receivedIndexes.contains(index)) continue;
        final start = index * _uploadChunkSize;
        final candidateEnd = start + _uploadChunkSize;
        final end = candidateEnd < envelopeBytes.length
            ? candidateEnd
            : envelopeBytes.length;
        final chunk = envelopeBytes.sublist(start, end);

        // Wire header: STUP1 (5 bytes), UUID (36 bytes), then
        // chunk index, chunk count and total envelope size (u32 BE).
        final frame = Uint8List(53 + chunk.length);
        frame.setRange(0, 5, _uploadFrameMagic.codeUnits);
        frame.setRange(5, 41, uploadId.codeUnits);
        final header = ByteData.sublistView(frame);
        header.setUint32(41, index, Endian.big);
        header.setUint32(45, chunkCount, Endian.big);
        header.setUint32(49, envelopeBytes.length, Endian.big);
        frame.setRange(53, frame.length, chunk);

        pending.add((
          index: index,
          ack: _sendUploadChunkWithRetry(channel, uploadId, index, frame, canContinue),
        ));
      }

      if (pending.isEmpty) continue;

      final batchTimer = Stopwatch()..start();
      final acknowledgements = await Future.wait(
        pending.map((item) => item.ack),
      );
      for (var i = 0; i < acknowledgements.length; i++) {
        final chunkAck = acknowledgements[i];
        final index = pending[i].index;
        _requireUploadAck(
          chunkAck,
          type: 'chunk',
          uploadId: uploadId,
          index: index,
        );
        final received = chunkAck['receivedBytes'];
        if (received is! int || received < 0 ||
            received > envelopeBytes.length) {
          throw StateError('Relay reported an invalid received byte count');
        }
        receivedIndexes.add(index);
        if (received > acknowledgedBytes) acknowledgedBytes = received;
        onProgress?.call(acknowledgedBytes, envelopeBytes.length);
      }
      final ackMs = batchTimer.elapsedMilliseconds;
      windowSize = ackMs < 900
          ? _uploadWindowSize
          : ackMs < 3000
              ? 2
              : 1;
    }

    if (canContinue != null && !await canContinue()) {
      throw StateError('Upload retired');
    }
    if (!identical(_channel, channel) || _ready != true) {
      throw StateError('Relay disconnected before upload completion');
    }
    final doneFuture = _waitForUploadAck(uploadId, 'done');
    channel.sink.add(
      '$_uploadDonePrefix${jsonEncode({
        'uploadId': uploadId,
      })}',
    );

    final doneAck = await doneFuture;
    _requireUploadAck(
      doneAck,
      type: 'done',
      uploadId: uploadId,
    );

    if (doneAck['totalBytes'] != envelopeBytes.length) {
      throw StateError('Relay confirmed an unexpected envelope size');
    }
    onProgress?.call(envelopeBytes.length, envelopeBytes.length);
  }

  Future<Map<String, dynamic>> _sendUploadChunkWithRetry(
    WebSocketChannel channel,
    String uploadId,
    int index,
    Uint8List frame,
    FutureOr<bool> Function()? canContinue,
  ) async {
    for (var attempt = 0; attempt < 3; attempt++) {
      if (canContinue != null && !await canContinue()) {
        throw StateError('Upload retired');
      }
      if (!identical(_channel, channel) || _ready != true) {
        throw StateError('Relay disconnected during attachment upload');
      }
      final ackFuture = _waitForUploadAck(
        uploadId,
        'chunk',
        index: index,
        // 128 KiB can take tens of seconds on EDGE; allow a slow link to ACK.
        timeout: const Duration(seconds: 90),
      );
      channel.sink.add(frame);
      try {
        return await ackFuture;
      } on TimeoutException {
        if (attempt == 2) rethrow;
      }
    }
    throw StateError('Upload chunk retry limit exceeded');
  }

  Future<void> send(Uint8List envelopeBytes) async {
    final channel = _channel;

    if (channel == null || _ready != true) {
      throw StateError(
        'Relay is not connected and ready',
      );
    }

    if (envelopeBytes.length > directEnvelopeMaxBytes) {
      await _sendLargeEnvelope(envelopeBytes);
      return;
    }

    channel.sink.add(envelopeBytes);
  }

  /// Sends an envelope with a relay-level acceptance receipt.
  ///
  /// The relay server must implement STELLAR_RELAY_SEND_V1 and return
  /// STELLAR_RELAY_SEND_OK_V1 with the same receipt ID only after it
  /// has accepted responsibility for the envelope.
  ///
  /// This method is introduced separately; existing send() behavior
  /// remains unchanged until the server and outbox patches are applied.
  Future<void> sendWithReceipt({
    required String receiptId,
    required Uint8List envelopeBytes,
    void Function(int receivedBytes, int totalBytes)? onUploadProgress,
    String wakeKind = 'message',
    FutureOr<bool> Function()? canContinue,
  }) async {
    final before = _channel;
    if (canContinue != null && !await canContinue()) {
      throw StateError('Send retired');
    }
    if (!identical(before, _channel)) throw StateError('Relay changed');
    final id = receiptId.trim();
    if (id.isEmpty) {
      throw ArgumentError.value(receiptId, 'receiptId', 'Must not be empty');
    }
    if (wakeKind != 'message' && wakeKind != 'receipt') {
      throw ArgumentError.value(
        wakeKind,
        'wakeKind',
        'Must be message or receipt',
      );
    }

    final channel = _channel;
    if (channel == null || _ready != true) {
      throw StateError('Relay is not connected and ready');
    }

    if (envelopeBytes.length > directEnvelopeMaxBytes) {
      await _sendLargeEnvelope(
        envelopeBytes,
        receiptId: id,
        onProgress: onUploadProgress,
        canContinue: canContinue,
      );
      return;
    }

    final waiter = Completer<void>();
    _sendReceiptWaiters[id] = waiter;

    try {
      // Preserve compatibility with older relays for normal messages.
      // Receipt ACKs opt into the relay's silent sync-wake path.
      final wakeMetadata =
          wakeKind == 'receipt' ? '|receipt' : '';
      channel.sink.add('$_sendReceiptPrefix$id$wakeMetadata');
      channel.sink.add(envelopeBytes);

      await waiter.future.timeout(
        const Duration(seconds: 30),
        onTimeout: () {
          throw StateError('Relay send receipt timed out: $id');
        },
      );
    } finally {
      if (identical(_sendReceiptWaiters[id], waiter)) {
        _sendReceiptWaiters.remove(id);
      }
    }
  }

  Future<void> sendCallSignal({
    required String recipient,
    required Uint8List plaintext,
    Future<bool> Function()? stillAllowed,
  }) async {
    final cipher = callCipher;
    if (cipher == null) throw StateError('Call encryption unavailable');
    final generation = _accountGeneration;
    final encrypted = await cipher.seal(recipient, plaintext);
    // Session setup can await a directory lookup. Recheck group membership
    // and local contact policy before handing the packet to the socket.
    if (stillAllowed != null && !await stillAllowed()) {
      throw StateError('Call signal no longer allowed');
    }
    if (generation != _accountGeneration) {
      throw StateError('Inactive call identity');
    }
    final deliveryToken = Uint8List.fromList(
      List<int>.generate(
        16,
        (_) => Random.secure().nextInt(256),
      ),
    );
    final receiptId = deliveryToken
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();

    final envelope = Envelope(
      deliveryToken: deliveryToken,
      recipientRoute: recipient,
      ciphertext: encrypted,
      relayTtlSeconds: 120,
    );

    // Calls cannot recover from a silently lost offer, answer, or ICE
    // candidate. Wait for the relay's durable acceptance receipt so the
    // caller only advances once signaling is safely queued.
    await sendWithReceipt(
      receiptId: 'sig_$receiptId',
      envelopeBytes: envelope.encode(),
      // The dedicated CALL_WAKE owns ringing. Never post a chat alert for ICE.
      wakeKind: 'receipt',
    );
  }

  // Push only wakes the native UI. The verified invitation supplies chatId.
  // The version describes signaling, independent of the V1 wake framing.
  static Map<String, dynamic> callWakePayload({
    required String recipient,
    required String callId,
    required String kind,
    bool group = false,
    String event = 'incoming',
  }) => <String, dynamic>{
      'signalingVersion': 2,
      if (group) 'group': true,
      'event': event,
      'recipient': recipient,
      'callId': callId,
      'kind': kind,
    };

  Future<void> sendCallWake({
    required String recipient,
    required String callId,
    required String kind,
    bool group = false,
    String event = 'incoming',
    Future<bool> Function()? stillAllowed,
  }) async {
    final generation = _accountGeneration;
    final payload = callWakePayload(
      recipient: recipient,
      callId: callId,
      kind: kind,
      group: group,
      event: event,
    );

    Object? lastError;

    for (var attempt = 0; attempt < 3; attempt++) {
      WebSocketChannel? attemptedChannel;

      try {
        var channel = _channel;

        if (channel == null || _ready != true) {
          final peer = _lastPeer;

          if (peer == null || peer.isEmpty) {
            throw StateError(
              'Relay peer is not available for CALL_WAKE retry',
            );
          }

          await connect(peer: peer);

          channel = _channel;

          if (channel == null || _ready != true) {
            throw StateError(
              'Relay did not become ready for CALL_WAKE',
            );
          }
        }

        if (stillAllowed != null && !await stillAllowed()) return;
        if (generation != _accountGeneration) return;
        attemptedChannel = channel;

        channel.sink.add(
          'STELLAR_CALL_WAKE_V1:${jsonEncode(payload)}',
        );

        return;
      } catch (error) {
        lastError = error;

        if (attemptedChannel != null &&
            identical(_channel, attemptedChannel)) {
          _handleDisconnect();
        }

        if (attempt < 2) {
          await Future<void>.delayed(
            const Duration(milliseconds: 300),
          );
        }
      }
    }

    throw StateError(
      'Relay CALL_WAKE failed after 3 attempts: $lastError',
    );
  }

  bool ownsDelivery(RelayDelivery delivery) =>
      delivery.accountGeneration == _accountGeneration;

  Future<void> acknowledgeDelivery(int deliveryId) {
    if (deliveryId <= 0) return Future<void>.value();
    final generation = _accountGeneration;
    return _confirming.putIfAbsent(deliveryId, () =>
        _confirmDelivery(deliveryId, generation).whenComplete(() {
          if (generation == _accountGeneration) _confirming.remove(deliveryId);
        }));
  }

  Future<void> _confirmDelivery(int deliveryId, int generation) async {
    Object? lastError;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (_manuallyDisconnected || generation != _accountGeneration) {
        throw StateError('Relay account changed during ACK');
      }
      final channel = _channel;

      if (channel == null || _ready != true) {
        lastError = StateError(
          'Relay is not connected and ready for ACK',
        );
      } else {
        final waiter = Completer<void>();

        _ackWaiters[deliveryId] = waiter;

        try {
          channel.sink.add(
            '$_ackPrefix$deliveryId',
          );

          await waiter.future.timeout(
            const Duration(seconds: 2),
          );

          return;
        } catch (error) {
          lastError = error;

          if (identical(_ackWaiters[deliveryId], waiter)) {
            _ackWaiters.remove(deliveryId);
          }
        }
      }

      if (attempt < 2) {
        await Future<void>.delayed(
          const Duration(milliseconds: 200),
        );
      }
    }

    throw StateError(
      'Relay ACK confirmation timed out: '
      '$deliveryId ($lastError)',
    );
  }

  Future<void> disconnect() async {
    UsageCounts.reset();
    _manuallyDisconnected = true;
    _lastPowerResume = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;

    _accountGeneration++;
    _confirming.clear();
    _connectFuture = null;
    _lastPeer = null;
    _bufferedIncomingDeliveries.clear();
    _bufferedBytes = 0;
    _needsReplay = false;
    final channel = _channel;
    _handleDisconnect();

    await channel?.sink.close(
      ws_status.normalClosure,
    );
  }
}
