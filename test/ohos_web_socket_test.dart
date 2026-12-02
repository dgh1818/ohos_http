import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ohos_http/src/native_http_api_ohos.g.dart';
import 'package:ohos_http/src/ohos_web_socket.dart';
import 'package:web_socket/web_socket.dart';

class _MockNativeWebSocket extends NativeHttpApiOhos {
  final result = Completer<String>();
  int? connectedSocketId;
  int? closedSocketId;

  @override
  Future<String> connectWebSocket(
    int socketId,
    NativeWebSocketRequestOhos request,
  ) {
    connectedSocketId = socketId;
    return result.future;
  }

  @override
  Future<void> closeWebSocket(int socketId, int code, String reason) async {
    closedSocketId = socketId;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final url = Uri.parse('wss://immich.example.test/socket.io');

  test(
    'surfaces the native handshake failure before a stream exists',
    () async {
      final api = _MockNativeWebSocket();
      final connection = OhosWebSocket.connect(url, nativeApi: api);
      api.result.completeError(
        PlatformException(
          code: 'WEBSOCKET_CONNECT_FAILED',
          message: 'websocket_connect_failed',
          details: 'Client certificate changed during the WebSocket handshake.',
        ),
      );

      await expectLater(
        connection.timeout(const Duration(seconds: 1)),
        throwsA(
          isA<WebSocketException>().having(
            (error) => error.toString(),
            'error',
            contains('Client certificate changed'),
          ),
        ),
      );
    },
  );

  test('times out and requests cancellation of the native handshake', () async {
    final api = _MockNativeWebSocket();

    await expectLater(
      OhosWebSocket.connect(
        url,
        nativeApi: api,
        connectTimeout: const Duration(milliseconds: 20),
      ).timeout(const Duration(seconds: 1)),
      throwsA(isA<WebSocketException>()),
    );
    expect(api.connectedSocketId, isNotNull);
    expect(api.closedSocketId, api.connectedSocketId);

    api.result.complete('late');
  });

  test('returns the negotiated protocol on success', () async {
    final api = _MockNativeWebSocket();
    final connection = OhosWebSocket.connect(url, nativeApi: api);
    api.result.complete('immich');

    final socket = await connection;
    expect(socket.protocol, 'immich');
    expect(api.closedSocketId, isNull);
    final sub = socket.events.listen((_) {});
    await socket.close();
    await sub.cancel();
  });

  test('close completes without an events listener', () async {
    final api = _MockNativeWebSocket();
    final connection = OhosWebSocket.connect(url, nativeApi: api);
    api.result.complete('');
    final socket = await connection;

    await socket.close().timeout(const Duration(seconds: 1));
    expect(api.closedSocketId, api.connectedSocketId);
  });
}
