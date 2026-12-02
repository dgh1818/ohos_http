import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/services.dart' show PlatformException;
import 'package:web_socket/web_socket.dart';

import 'native_http_api_ohos.g.dart';
import 'request_id_generator.dart';

class OhosWebSocket implements WebSocket {
  OhosWebSocket._({
    required int socketId,
    required NativeHttpApiOhos nativeApi,
    required String protocol,
  }) : _socketId = socketId,
       _nativeApi = nativeApi,
       _protocol = protocol;

  final int _socketId;
  final NativeHttpApiOhos _nativeApi;
  String _protocol;
  final StreamController<WebSocketEvent> _events =
      StreamController<WebSocketEvent>();

  bool _closed = false;

  static final Map<int, OhosWebSocket> _sockets = {};
  static int _nextSocketId = createOhosHttpInitialRequestId();
  static bool _flutterApiRegistered = false;

  static Future<OhosWebSocket> connect(
    Uri url, {
    Map<String, String>? headers,
    Iterable<String>? protocols,
    Duration connectTimeout = const Duration(seconds: 30),
    NativeHttpApiOhos? nativeApi,
  }) async {
    if (!url.isScheme('ws') && !url.isScheme('wss')) {
      throw ArgumentError.value(
        url,
        'url',
        'only ws: and wss: schemes are supported',
      );
    }

    _ensureFlutterApiRegistered();

    final api = nativeApi ?? NativeHttpApiOhos();
    final socketId = _nextSocketId++;
    final protocolList = protocols?.toList(growable: false) ?? const <String>[];
    final socket = OhosWebSocket._(
      socketId: socketId,
      nativeApi: api,
      protocol: '',
    );
    _sockets[socketId] = socket;

    try {
      final protocol = await api
          .connectWebSocket(
            socketId,
            NativeWebSocketRequestOhos(
              url: url.toString(),
              headers: Map<String, String>.from(
                headers ?? const <String, String>{},
              ),
              protocols: protocolList,
              connectTimeoutMs: connectTimeout.inMilliseconds,
            ),
          )
          .timeout(connectTimeout);
      socket._protocol = protocol;
      return socket;
    } on PlatformException catch (error) {
      _sockets.remove(socketId);
      unawaited(socket._events.close());
      throw WebSocketException(_formatPlatformException(error));
    } catch (error) {
      _sockets.remove(socketId);
      unawaited(socket._events.close());
      if (error is TimeoutException) {
        Future<void>.sync(() => api.closeWebSocket(socketId, 0, '')).ignore();
      }
      throw WebSocketException(error.toString());
    }
  }

  @override
  Stream<WebSocketEvent> get events => _events.stream;

  @override
  String get protocol => _protocol;

  @override
  void sendText(String s) {
    _throwIfClosed();
    unawaited(
      _nativeApi.sendWebSocketText(_socketId, s).catchError(_handleSendError),
    );
  }

  @override
  void sendBytes(Uint8List b) {
    _throwIfClosed();
    unawaited(
      _nativeApi.sendWebSocketBytes(_socketId, b).catchError(_handleSendError),
    );
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    _throwIfClosed();
    _checkCloseCode(code);
    _checkCloseReason(reason);
    _closed = true;
    try {
      await _nativeApi
          .closeWebSocket(_socketId, code ?? 0, reason ?? '')
          .timeout(const Duration(seconds: 30));
    } finally {
      _sockets.remove(_socketId);
      unawaited(_events.close());
    }
  }

  void _onText(String text) {
    if (_closed) {
      return;
    }
    _events.add(TextDataReceived(text));
  }

  void _onBytes(Uint8List bytes) {
    if (_closed) {
      return;
    }
    _events.add(BinaryDataReceived(bytes));
  }

  void _onClosed(int code, String reason) {
    if (_closed) {
      return;
    }
    _closed = true;
    _events.add(CloseReceived(code == 0 ? null : code, reason));
    _sockets.remove(_socketId);
    unawaited(_events.close());
  }

  void _onError(String code, String message) {
    if (_closed) {
      return;
    }
    _closed = true;
    _events.add(CloseReceived(1006, '$code: $message'));
    _sockets.remove(_socketId);
    unawaited(_events.close());
  }

  void _handleSendError(Object error, StackTrace stackTrace) {
    if (_closed) {
      return;
    }
    _events.addError(WebSocketException(_formatError(error)), stackTrace);
  }

  void _throwIfClosed() {
    if (_closed) {
      throw WebSocketConnectionClosed();
    }
  }

  static void _ensureFlutterApiRegistered() {
    if (_flutterApiRegistered) {
      return;
    }
    NativeHttpFlutterApiOhos.setUp(_OhosWebSocketFlutterApi());
    _flutterApiRegistered = true;
  }

  static String _formatPlatformException(PlatformException error) {
    final message = error.message;
    final details = error.details?.toString();
    final parts = <String>[error.code];
    if (message != null && message.isNotEmpty) {
      parts.add(message);
    }
    if (details != null && details.isNotEmpty) {
      parts.add(details);
    }
    return parts.join(': ');
  }

  static String _formatError(Object error) {
    if (error is PlatformException) {
      return _formatPlatformException(error);
    }
    return error.toString();
  }

  static void _checkCloseCode(int? code) {
    if (code != null && code != 1000 && !(code >= 3000 && code <= 4999)) {
      throw ArgumentError(
        'Invalid argument: $code, close code must be 1000 or '
        'in the range 3000-4999',
      );
    }
  }

  static void _checkCloseReason(String? reason) {
    if (reason != null && utf8.encode(reason).length > 123) {
      throw ArgumentError.value(
        reason,
        'reason',
        'reason must be <= 123 bytes long when encoded as UTF-8',
      );
    }
  }
}

class _OhosWebSocketFlutterApi extends NativeHttpFlutterApiOhos {
  @override
  Future<void> onStreamHeaders(
    int requestId,
    NativeHttpStreamHeadersOhos response,
  ) async {}

  @override
  Future<void> onStreamData(int requestId, Uint8List chunk) async {}

  @override
  Future<void> onStreamComplete(int requestId, int statusCode) async {}

  @override
  Future<void> onStreamError(
    int requestId,
    String code,
    String message,
  ) async {}

  @override
  Future<void> onUploadProgress(
    int requestId,
    int bytesSent,
    int totalBytes,
  ) async {}

  @override
  Future<void> onWebSocketText(int socketId, String text) async {
    OhosWebSocket._sockets[socketId]?._onText(text);
  }

  @override
  Future<void> onWebSocketBytes(int socketId, Uint8List bytes) async {
    OhosWebSocket._sockets[socketId]?._onBytes(bytes);
  }

  @override
  Future<void> onWebSocketClosed(int socketId, int code, String reason) async {
    OhosWebSocket._sockets[socketId]?._onClosed(code, reason);
  }

  @override
  Future<void> onWebSocketError(
    int socketId,
    String code,
    String message,
  ) async {
    OhosWebSocket._sockets[socketId]?._onError(code, message);
  }
}
