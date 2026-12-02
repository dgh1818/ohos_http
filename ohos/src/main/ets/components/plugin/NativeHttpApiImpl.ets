import { common, sendableContextManager } from '@kit.AbilityKit';
import { ErrorEvent, MessageEvents, util, worker } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { BinaryMessenger } from '@ohos/flutter_ohos/src/main/ets/plugin/common/BinaryMessenger';
import webSocket from '@ohos.net.webSocket';
import {
  FlutterError,
  NativeHttpApiOhos,
  NativeHttpFlutterApiOhos,
  NativeHttpMultipartRequestOhos,
  NativeHttpRequestOhos,
  NativeHttpResponseOhos,
  NativeHttpStreamHeadersOhos,
  NativeWebSocketRequestOhos,
  Result,
} from './NativeHttpApiOhos.g';
import { NativeHttpRequestCommand } from './NativeHttpRequestWorkerModels';
import { NativeMultipartUploadCommand } from './NativeMultipartUploadWorkerModels';
import { URLSessionManager } from './URLSessionManager';

const WEBSOCKET_CLOSE_TIMEOUT_MS = 5000;

interface NativeSingleRequestState {
  worker: worker.ThreadWorker;
  result: Result<NativeHttpResponseOhos>;
}

interface NativeStreamRequestState {
  worker: worker.ThreadWorker;
  cancelled: boolean;
}

interface NativeMultipartRequestState {
  worker: worker.ThreadWorker;
  cancelled: boolean;
  result: Result<NativeHttpResponseOhos>;
}

interface NativeWebSocketState {
  socket: webSocket.WebSocket;
  connectResult?: Result<string>;
  connectTimer?: number;
  cleanupCredentials?: () => void;
  protocol: string;
  tlsState: string;
}

export class NativeHttpApiImpl extends NativeHttpApiOhos {
  private readonly context?: common.Context;
  private readonly sendableContext?: sendableContextManager.SendableContext;
  private readonly flutterApi: NativeHttpFlutterApiOhos;
  private readonly singleRequests = new Map<number, NativeSingleRequestState>();
  private readonly streamRequests = new Map<number, NativeStreamRequestState>();
  private readonly multipartRequests = new Map<number, NativeMultipartRequestState>();
  private readonly webSockets = new Map<number, NativeWebSocketState>();
  private nextRequestId = 1;

  constructor(context: common.Context, binaryMessenger: BinaryMessenger) {
    super();
    this.context = context;
    this.sendableContext = sendableContextManager.convertFromContext(context);
    this.flutterApi = new NativeHttpFlutterApiOhos(binaryMessenger);
  }

  override sendRequest(requestData: NativeHttpRequestOhos, result: Result<NativeHttpResponseOhos>): void {
    const url = requestData.getUrl();
    if (!url || url.length === 0) {
      result.error(new FlutterError('INVALID_URL', 'invalid_url', 'Request URL is required.'));
      return;
    }

    if (!this.sendableContext) {
      result.error(new FlutterError('INVALID_CONTEXT', 'invalid_context', 'Application context is required.'));
      return;
    }

    const requestId = this.nextRequestId++;
    const t0 = Date.now();

    const requestWorker = new worker.ThreadWorker('./NativeHttpRequestWorker.ets');
    const state: NativeSingleRequestState = { worker: requestWorker, result: result };
    this.singleRequests.set(requestId, state);

    requestWorker.onmessage = (event: MessageEvents) => {
      this.handleSingleRequestWorkerMessage(requestId, event.data as Object, t0);
    };
    requestWorker.onerror = (error: ErrorEvent) => {
      const message = error?.message ?? 'Unknown worker error';
      console.error(`[NativeHttpApi] sendRequest[${requestId}] WORKER_ERROR: ${message}, +${Date.now() - t0}ms`);
      this.finishSingleRequestError(requestId, 'HTTP_REQUEST_WORKER_FAILED', 'http_request_worker_failed', message);
    };
    requestWorker.onexit = (code: number) => {
      if (!this.singleRequests.has(requestId)) {
        return;
      }
      const message = `Request worker exited with code ${code}.`;
      console.error(`[NativeHttpApi] sendRequest[${requestId}] WORKER_EXIT: ${message}, +${Date.now() - t0}ms`);
      this.finishSingleRequestError(requestId, 'HTTP_REQUEST_WORKER_EXITED', 'http_request_worker_exited', message);
    };

    try {
      requestWorker.postMessageWithSharedSendable(
        new NativeHttpRequestCommand(
          requestId,
          'request',
          this.sendableContext,
          this.buildWorkerRequestJson(requestData),
        ),
      );
    } catch (error) {
      const message = `${error}`;
      console.error(`[NativeHttpApi] sendRequest[${requestId}] WORKER_DISPATCH_FAILED: ${message}, +${Date.now() - t0}ms`);
      this.finishSingleRequestError(
        requestId,
        'HTTP_REQUEST_WORKER_DISPATCH_FAILED',
        'http_request_worker_dispatch_failed',
        message,
      );
      return;
    }
  }

  override sendStreamRequest(requestId: number, requestData: NativeHttpRequestOhos, result: Result<void>): void {
    const url = requestData.getUrl();
    if (!url || url.length === 0) {
      result.error(new FlutterError('INVALID_URL', 'invalid_url', 'Request URL is required.'));
      return;
    }

    if (!this.sendableContext) {
      result.error(new FlutterError('INVALID_CONTEXT', 'invalid_context', 'Application context is required.'));
      return;
    }

    this.cancelStreamRequest(requestId);

    const t0 = Date.now();

    const requestWorker = new worker.ThreadWorker('./NativeHttpRequestWorker.ets');
    const state: NativeStreamRequestState = { worker: requestWorker, cancelled: false };
    this.streamRequests.set(requestId, state);

    requestWorker.onmessage = (event: MessageEvents) => {
      this.handleStreamWorkerMessage(requestId, event.data as Object, t0);
    };
    requestWorker.onerror = (error: ErrorEvent) => {
      const message = error?.message ?? 'Unknown worker error';
      console.error(`[NativeHttpApi] sendStreamRequest[${requestId}] WORKER_ERROR: ${message}, +${Date.now() - t0}ms`);
      this.finishStreamRequestError(requestId, 'HTTP_STREAM_WORKER_FAILED', message);
    };
    requestWorker.onexit = (code: number) => {
      const current = this.streamRequests.get(requestId);
      if (!current) {
        return;
      }
      if (current.cancelled) {
        this.cleanupStreamRequest(requestId, current);
        return;
      }
      const message = `Stream worker exited with code ${code}.`;
      console.error(`[NativeHttpApi] sendStreamRequest[${requestId}] WORKER_EXIT: ${message}, +${Date.now() - t0}ms`);
      this.finishStreamRequestError(requestId, 'HTTP_STREAM_WORKER_EXITED', message);
    };

    try {
      requestWorker.postMessageWithSharedSendable(
        new NativeHttpRequestCommand(
          requestId,
          'stream',
          this.sendableContext,
          this.buildWorkerRequestJson(requestData),
        ),
      );
    } catch (error) {
      const message = `${error}`;
      console.error(`[NativeHttpApi] sendStreamRequest[${requestId}] WORKER_DISPATCH_FAILED: ${message}, +${Date.now() - t0}ms`);
      this.cleanupStreamRequest(requestId, state);
      result.error(new FlutterError('HTTP_STREAM_WORKER_DISPATCH_FAILED', 'http_stream_worker_dispatch_failed', message));
      return;
    }
    result.success();
  }

  override cancelStreamRequest(requestId: number): void {
    const state = this.streamRequests.get(requestId);
    if (!state) {
      return;
    }

    state.cancelled = true;
    this.cleanupStreamRequest(requestId, state);
  }

  override sendMultipartRequest(
    requestId: number,
    requestData: NativeHttpMultipartRequestOhos,
    result: Result<NativeHttpResponseOhos>,
  ): void {
    const t0 = Date.now();

    const url = requestData.getUrl();
    if (!url || url.length === 0) {
      result.error(new FlutterError('INVALID_URL', 'invalid_url', 'Request URL is required.'));
      return;
    }

    const filePath = requestData.getFilePath();
    if (!filePath || filePath.length === 0) {
      result.error(new FlutterError('INVALID_FILE_PATH', 'invalid_file_path', 'File path is required.'));
      return;
    }

    if (!this.sendableContext) {
      result.error(new FlutterError('INVALID_CONTEXT', 'invalid_context', 'Application context is required.'));
      return;
    }

    this.cancelMultipartRequest(requestId);

    const uploadWorker = new worker.ThreadWorker('./NativeMultipartUploadWorker.ets');
    const state: NativeMultipartRequestState = {
      worker: uploadWorker,
      cancelled: false,
      result: result,
    };
    this.multipartRequests.set(requestId, state);

    uploadWorker.onmessage = (event: MessageEvents) => {
      this.handleMultipartWorkerMessage(requestId, event.data as Object, t0);
    };
    uploadWorker.onerror = (error: ErrorEvent) => {
      const message = error?.message ?? 'Unknown worker error';
      console.error(`[NativeHttpApi] sendMultipartRequest[${requestId}] WORKER_ERROR: ${message}, +${Date.now() - t0}ms`);
      this.finishMultipartRequestError(requestId, 'HTTP_MULTIPART_WORKER_FAILED', 'http_multipart_worker_failed', message);
    };
    uploadWorker.onexit = (code: number) => {
      const current = this.multipartRequests.get(requestId);
      if (!current) {
        return;
      }
      if (current.cancelled) {
        this.cleanupMultipartRequest(requestId, current);
        return;
      }
      const message = `Multipart upload worker exited with code ${code}.`;
      console.error(`[NativeHttpApi] sendMultipartRequest[${requestId}] WORKER_EXIT: ${message}, +${Date.now() - t0}ms`);
      this.finishMultipartRequestError(requestId, 'HTTP_MULTIPART_WORKER_EXITED', 'http_multipart_worker_exited', message);
    };

    const command = new NativeMultipartUploadCommand(
      requestId,
      this.sendableContext,
      this.buildMultipartWorkerRequestJson(requestData),
    );
    try {
      uploadWorker.postMessageWithSharedSendable(command);
    } catch (error) {
      const message = `${error}`;
      console.error(`[NativeHttpApi] sendMultipartRequest[${requestId}] WORKER_DISPATCH_FAILED: ${message}, +${Date.now() - t0}ms`);
      this.finishMultipartRequestError(
        requestId,
        'HTTP_MULTIPART_WORKER_DISPATCH_FAILED',
        'http_multipart_worker_dispatch_failed',
        message,
      );
      return;
    }
  }

  override cancelMultipartRequest(requestId: number): void {
    const state = this.multipartRequests.get(requestId);
    if (!state) {
      return;
    }
    state.cancelled = true;
    state.result.error(new FlutterError('CANCELLED', 'cancelled', 'Multipart upload was cancelled.'));
    this.cleanupMultipartRequest(requestId, state);
  }

  override connectWebSocket(
    socketId: number,
    requestData: NativeWebSocketRequestOhos,
    result: Result<string>,
  ): void {
    const url = requestData.getUrl();
    if (!url || url.length === 0) {
      result.error(new FlutterError('INVALID_URL', 'invalid_url', 'WebSocket URL is required.'));
      return;
    }

    const existing = this.webSockets.get(socketId);
    if (existing) {
      result.error(new FlutterError('WEBSOCKET_DUPLICATE', 'websocket_duplicate', 'WebSocket ID is already in use.'));
      return;
    }

    let socket: webSocket.WebSocket;
    try {
      socket = webSocket.createWebSocket();
    } catch (error) {
      result.error(new FlutterError('WEBSOCKET_CONNECT_FAILED', 'websocket_connect_failed', `${error}`));
      return;
    }
    const options: webSocket.WebSocketRequestOptions = {
      header: this.toHeaderRecord(requestData.getHeaders()),
    };
    const protocols = requestData.getProtocols() ?? [];
    if (protocols.length > 0) {
      options.protocol = protocols.join(', ');
    }
    const state: NativeWebSocketState = {
      socket: socket,
      connectResult: result,
      protocol: '',
      tlsState: this.describeWebSocketTlsState(options),
    };
    this.webSockets.set(socketId, state);
    state.connectTimer = setTimeout(() => {
      this.failWebSocket(socketId, state, 'WEBSOCKET_TIMEOUT', 'WebSocket handshake timed out.');
    }, requestData.getConnectTimeoutMs() ?? 30000);

    try {
      this.attachWebSocketHandlers(socketId, state);
      URLSessionManager.applyToWebSocketOptions(this.context, options, url)
        .then(async (cleanup) => {
          if (this.webSockets.get(socketId) !== state) {
            cleanup?.();
            return;
          }
          state.cleanupCredentials = cleanup;
          state.tlsState = this.describeWebSocketTlsState(options);
          const accepted = await socket.connect(url, options);
          if (this.webSockets.get(socketId) !== state) {
            if (accepted) {
              this.abortWebSocket(socket);
            }
          } else if (!accepted && state.connectResult) {
            this.failWebSocket(socketId, state, 'WEBSOCKET_CONNECT_FAILED', 'WebSocket connect returned false.');
          }
        })
        .catch((error: BusinessError) => {
          this.failWebSocket(socketId, state, 'WEBSOCKET_CONNECT_FAILED', this.describeBusinessError(error));
        });
    } catch (error) {
      this.failWebSocket(socketId, state, 'WEBSOCKET_CONNECT_FAILED', `${error}`);
    }
  }

  override sendWebSocketText(socketId: number, text: string, result: Result<void>): void {
    const state = this.webSockets.get(socketId);
    if (!state) {
      result.error(new FlutterError('WEBSOCKET_CLOSED', 'websocket_closed', 'WebSocket is closed.'));
      return;
    }

    try {
      state.socket.send(text)
        .then((sent: boolean) => {
          if (sent) {
            result.success();
            return;
          }
          result.error(new FlutterError('WEBSOCKET_SEND_FAILED', 'websocket_send_failed', 'WebSocket send returned false.'));
        })
        .catch((error: BusinessError) => {
          result.error(new FlutterError(
            'WEBSOCKET_SEND_FAILED',
            'websocket_send_failed',
            this.withWebSocketTlsState(state, this.describeBusinessError(error)),
          ));
        });
    } catch (error) {
      result.error(new FlutterError(
        'WEBSOCKET_SEND_FAILED',
        'websocket_send_failed',
        this.withWebSocketTlsState(state, `${error}`),
      ));
    }
  }

  override sendWebSocketBytes(socketId: number, bytes: Uint8Array, result: Result<void>): void {
    const state = this.webSockets.get(socketId);
    if (!state) {
      result.error(new FlutterError('WEBSOCKET_CLOSED', 'websocket_closed', 'WebSocket is closed.'));
      return;
    }

    const payload = bytes.buffer;
    try {
      state.socket.send(payload)
        .then((sent: boolean) => {
          if (sent) {
            result.success();
            return;
          }
          result.error(new FlutterError('WEBSOCKET_SEND_FAILED', 'websocket_send_failed', 'WebSocket send returned false.'));
        })
        .catch((error: BusinessError) => {
          result.error(new FlutterError(
            'WEBSOCKET_SEND_FAILED',
            'websocket_send_failed',
            this.withWebSocketTlsState(state, this.describeBusinessError(error)),
          ));
        });
    } catch (error) {
      result.error(new FlutterError(
        'WEBSOCKET_SEND_FAILED',
        'websocket_send_failed',
        this.withWebSocketTlsState(state, `${error}`),
      ));
    }
  }

  override closeWebSocket(socketId: number, code: number, reason: string, result: Result<void>): void {
    const state = this.webSockets.get(socketId);
    if (!state) {
      result.error(new FlutterError('WEBSOCKET_CLOSED', 'websocket_closed', 'WebSocket is closed.'));
      return;
    }
    if (state.connectResult) {
      this.failWebSocket(socketId, state, 'WEBSOCKET_CANCELLED', 'WebSocket handshake was cancelled.');
      result.success();
      return;
    }

    this.releaseWebSocket(socketId, state);
    const options: webSocket.WebSocketCloseOptions = {};
    if (code > 0) {
      options.code = code;
    }
    if (reason.length > 0) {
      options.reason = reason;
    }
    let pendingResult: Result<void> | undefined = result;
    const completeClose = (error?: FlutterError): void => {
      const pending = pendingResult;
      if (!pending) {
        return;
      }
      pendingResult = undefined;
      clearTimeout(closeTimer);
      if (error) {
        pending.error(error);
      } else {
        pending.success();
      }
    };
    const closeTimer = setTimeout(() => {
      this.abortWebSocket(state.socket);
      completeClose(new FlutterError('WEBSOCKET_CLOSE_TIMEOUT', 'websocket_close_timeout', 'WebSocket close timed out.'));
    }, WEBSOCKET_CLOSE_TIMEOUT_MS);
    const failClose = (message: string): void => {
      if (pendingResult) {
        this.abortWebSocket(state.socket);
        completeClose(new FlutterError(
          'WEBSOCKET_CLOSE_FAILED', 'websocket_close_failed', this.withWebSocketTlsState(state, message),
        ));
      }
    };
    try {
      const closing = code > 0 || reason.length > 0 ? state.socket.close(options) : state.socket.close();
      closing.then((closed: boolean) => {
        if (closed) {
          completeClose();
        } else {
          failClose('WebSocket close returned false.');
        }
      }).catch((error: BusinessError) => {
        failClose(this.describeBusinessError(error));
      });
    } catch (error) {
      failClose(`${error}`);
    }
  }

  disposeWebSockets(): void {
    this.webSockets.forEach((state, socketId) => {
      if (state.connectResult) {
        this.failWebSocket(socketId, state, 'WEBSOCKET_CANCELLED', 'WebSocket engine detached.');
      } else {
        this.releaseWebSocket(socketId, state);
        this.abortWebSocket(state.socket);
      }
    });
  }

  private attachWebSocketHandlers(socketId: number, state: NativeWebSocketState): void {
    const socket = state.socket;
    socket.on('open', (error: BusinessError, _value: Object) => {
      if (this.webSockets.get(socketId) !== state || !state.connectResult) {
        return;
      }
      if (error && error.code !== 0) {
        this.failWebSocket(socketId, state, 'WEBSOCKET_CONNECT_FAILED', this.describeBusinessError(error));
        return;
      }
      const result = state.connectResult;
      state.connectResult = undefined;
      this.clearWebSocketHandshake(state);
      result.success(state.protocol);
    });

    socket.on('headerReceive', (headers: webSocket.ResponseHeaders) => {
      if (this.webSockets.get(socketId) === state) {
        const protocol = this.extractHeaderValue(headers, 'sec-websocket-protocol');
        if (protocol) {
          state.protocol = protocol;
        }
      }
    });

    socket.on('message', (error: BusinessError, data: string | ArrayBuffer) => {
      if (this.webSockets.get(socketId) !== state) {
        return;
      }
      if (error && error.code !== 0) {
        this.failWebSocket(socketId, state, 'WEBSOCKET_MESSAGE_FAILED', this.describeBusinessError(error));
        return;
      }
      if (typeof data === 'string') {
        this.flutterApi.onWebSocketText(socketId, data, { reply: () => {} });
      } else {
        this.flutterApi.onWebSocketBytes(socketId, new Uint8Array(data), { reply: () => {} });
      }
    });

    socket.on('close', (error: BusinessError, closeResult: webSocket.CloseResult) => {
      if (this.webSockets.get(socketId) !== state) {
        return;
      }
      if (error && error.code !== 0) {
        this.failWebSocket(socketId, state, 'WEBSOCKET_CLOSE_RECEIVE_FAILED', this.describeBusinessError(error));
        return;
      }
      if (state.connectResult) {
        this.failWebSocket(socketId, state, 'WEBSOCKET_CONNECT_FAILED',
          `WebSocket closed before opening (${closeResult.code}): ${closeResult.reason}`, false);
      } else {
        this.releaseWebSocket(socketId, state);
        this.flutterApi.onWebSocketClosed(socketId, closeResult.code, closeResult.reason, { reply: () => {} });
      }
    });

    socket.on('error', (error: BusinessError) => {
      this.failWebSocket(socketId, state, 'WEBSOCKET_ERROR', this.describeBusinessError(error));
    });
  }

  private failWebSocket(
    socketId: number, state: NativeWebSocketState, code: string, message: string, closeSocket: boolean = true,
  ): void {
    if (this.webSockets.get(socketId) !== state) {
      return;
    }
    const result = state.connectResult;
    state.connectResult = undefined;
    const errorMessage = this.withWebSocketTlsState(state, message);
    console.error(`[NativeHttpApi] webSocket[${socketId}] ${code}: ${errorMessage}`);
    this.releaseWebSocket(socketId, state);
    if (closeSocket) {
      this.abortWebSocket(state.socket);
    }
    if (result) {
      result.error(new FlutterError(code, 'websocket_connect_failed', errorMessage));
    } else {
      this.flutterApi.onWebSocketError(socketId, code, errorMessage, { reply: () => {} });
    }
  }

  private releaseWebSocket(socketId: number, state: NativeWebSocketState): void {
    this.webSockets.delete(socketId);
    this.clearWebSocketHandshake(state);
    try {
      state.socket.off('open');
      state.socket.off('headerReceive');
      state.socket.off('message');
      state.socket.off('close');
      state.socket.off('error');
    } catch (_) {}
  }

  private clearWebSocketHandshake(state: NativeWebSocketState): void {
    if (state.connectTimer !== undefined) {
      clearTimeout(state.connectTimer);
      state.connectTimer = undefined;
    }
    state.cleanupCredentials?.();
    state.cleanupCredentials = undefined;
  }

  private abortWebSocket(socket: webSocket.WebSocket): void {
    try {
      socket.close().catch(() => {});
    } catch (_) {}
  }

  private describeWebSocketTlsState(options: webSocket.WebSocketRequestOptions): string {
    const caPathConfigured = options.caPath !== undefined && options.caPath.length > 0;
    const skipServerCertVerification = options.skipServerCertVerification === true;
    const clientCertConfigured = options.clientCert !== undefined;
    return `caPathConfigured=${caPathConfigured},skipServerCertVerification=${skipServerCertVerification},clientCertConfigured=${clientCertConfigured}`;
  }

  private withWebSocketTlsState(state: NativeWebSocketState, message: string): string {
    return `${message}; ${state.tlsState}`;
  }

  private describeBusinessError(error: BusinessError): string {
    const code = error.code !== undefined ? `${error.code}` : '';
    const message = error.message && error.message.length > 0 ? error.message : `${error}`;
    return code.length > 0 ? `${code}:${message}` : message;
  }

  private extractHeaderValue(headers: webSocket.ResponseHeaders, targetHeader: string): string | undefined {
    const target = targetHeader.toLowerCase();
    const keys = Object.keys(headers);
    for (let index = 0; index < keys.length; index++) {
      const key = keys[index];
      if (key.toLowerCase() !== target) {
        continue;
      }
      const value = headers[key];
      if (value === undefined) {
        return undefined;
      }
      if (value instanceof Array) {
        return value.length > 0 ? value[0] : undefined;
      }
      return value;
    }
    return undefined;
  }

  private handleSingleRequestWorkerMessage(requestId: number, payloadObj: Object, t0: number): void {
    const current = this.singleRequests.get(requestId);
    if (!current) {
      return;
    }

    const payload = payloadObj as Record<string, Object>;
    const command = payload['command'] as string | undefined;
    switch (command) {
      case 'requestSuccess': {
        const statusCode = (payload['statusCode'] as number | undefined) ?? 200;
        const headers = this.toHeaderMap(payload['headers'] as Object | undefined);
        const body = payload['body'] as Uint8Array | undefined;
        this.finishSingleRequestSuccess(
          requestId,
          new NativeHttpResponseOhos(statusCode, headers, body ?? new Uint8Array(0)),
        );
        return;
      }
      case 'requestError': {
        const code = (payload['code'] as string | undefined) ?? 'HTTP_REQUEST_FAILED';
        const name = (payload['name'] as string | undefined) ?? 'http_request_failed';
        const message = (payload['message'] as string | undefined) ?? 'Request failed.';
        console.error(`[NativeHttpApi] sendRequest[${requestId}] FAILED: ${message}, +${Date.now() - t0}ms`);
        this.finishSingleRequestError(requestId, code, name, message);
        return;
      }
      default:
        console.error(`[NativeHttpApi] sendRequest[${requestId}] UNKNOWN_WORKER_MESSAGE: ${command ?? 'undefined'}, +${Date.now() - t0}ms`);
        this.finishSingleRequestError(
          requestId,
          'HTTP_REQUEST_WORKER_PROTOCOL_ERROR',
          'http_request_worker_protocol_error',
          'Request worker returned an unknown message.',
        );
    }
  }

  private finishSingleRequestSuccess(requestId: number, response: NativeHttpResponseOhos): void {
    const current = this.singleRequests.get(requestId);
    if (!current) {
      return;
    }

    this.singleRequests.delete(requestId);
    try {
      current.result.success(response);
    } finally {
      try {
        current.worker.terminate();
      } catch (_) {}
    }
  }

  private finishSingleRequestError(requestId: number, code: string, name: string, message: string): void {
    const current = this.singleRequests.get(requestId);
    if (!current) {
      return;
    }

    this.singleRequests.delete(requestId);
    try {
      current.result.error(new FlutterError(code, name, message));
    } finally {
      try {
        current.worker.terminate();
      } catch (_) {}
    }
  }

  private handleStreamWorkerMessage(requestId: number, payloadObj: Object, t0: number): void {
    const current = this.streamRequests.get(requestId);
    if (!current || current.cancelled) {
      return;
    }

    const payload = payloadObj as Record<string, Object>;
    const command = payload['command'] as string | undefined;
    switch (command) {
      case 'streamHeaders': {
        const statusCode = (payload['statusCode'] as number | undefined) ?? -1;
        const headers = this.toHeaderMap(payload['headers'] as Object | undefined);
        this.flutterApi.onStreamHeaders(
          requestId,
          new NativeHttpStreamHeadersOhos(statusCode, headers),
          { reply: () => {} },
        );
        return;
      }
      case 'streamData': {
        const chunk = payload['chunk'] as Uint8Array | undefined;
        if (chunk && chunk.length > 0) {
          this.flutterApi.onStreamData(requestId, chunk, { reply: () => {} });
        }
        return;
      }
      case 'streamComplete': {
        const statusCode = (payload['statusCode'] as number | undefined) ?? 200;
        this.flutterApi.onStreamComplete(requestId, statusCode, { reply: () => {} });
        this.cleanupStreamRequest(requestId, current);
        return;
      }
      case 'streamError': {
        const code = (payload['code'] as string | undefined) ?? 'HTTP_STREAM_FAILED';
        const message = (payload['message'] as string | undefined) ?? 'Stream request failed.';
        console.error(`[NativeHttpApi] sendStreamRequest[${requestId}] FAILED: ${message}, +${Date.now() - t0}ms`);
        this.finishStreamRequestError(requestId, code, message);
        return;
      }
      default:
        console.error(`[NativeHttpApi] sendStreamRequest[${requestId}] UNKNOWN_WORKER_MESSAGE: ${command ?? 'undefined'}, +${Date.now() - t0}ms`);
        this.finishStreamRequestError(
          requestId,
          'HTTP_STREAM_WORKER_PROTOCOL_ERROR',
          'Stream worker returned an unknown message.',
        );
    }
  }

  private finishStreamRequestError(requestId: number, code: string, message: string): void {
    const current = this.streamRequests.get(requestId);
    if (!current || current.cancelled) {
      this.cleanupStreamRequest(requestId, current);
      return;
    }

    this.flutterApi.onStreamError(requestId, code, message, { reply: () => {} });
    this.cleanupStreamRequest(requestId, current);
  }

  private cleanupStreamRequest(requestId: number, state?: NativeStreamRequestState): void {
    const current = state ?? this.streamRequests.get(requestId);
    if (!current) {
      return;
    }

    this.streamRequests.delete(requestId);
    try {
      current.worker.terminate();
    } catch (_) {}
  }

  private cleanupMultipartRequest(requestId: number, state?: NativeMultipartRequestState): void {
    const current = state ?? this.multipartRequests.get(requestId);
    if (!current) {
      return;
    }
    this.multipartRequests.delete(requestId);
    try {
      current.worker.terminate();
    } catch (_) {}
  }

  private handleMultipartWorkerMessage(requestId: number, payloadObj: Object, t0: number): void {
    const current = this.multipartRequests.get(requestId);
    if (!current || current.cancelled) {
      return;
    }

    const payload = payloadObj as Record<string, Object>;
    const command = payload['command'] as string | undefined;
    switch (command) {
      case 'progressUpdate': {
        const bytesSent = (payload['bytesSent'] as number | undefined) ?? 0;
        const totalBytes = (payload['totalBytes'] as number | undefined) ?? 0;
        if (totalBytes > 0) {
          this.flutterApi.onUploadProgress(requestId, bytesSent, totalBytes, { reply: () => {} });
        }
        return;
      }
      case 'success': {
        const statusCode = (payload['statusCode'] as number | undefined) ?? 200;
        const responseHeaders = this.toHeaderMap(payload['headers'] as Object | undefined);
        const bodyStr = payload['body'] as string | undefined;
        const bodyBytes = bodyStr && bodyStr.length > 0
          ? new util.TextEncoder().encodeInto(bodyStr)
          : new Uint8Array(0);
        this.finishMultipartRequestSuccess(
          requestId,
          new NativeHttpResponseOhos(statusCode, responseHeaders, bodyBytes),
        );
        return;
      }
      case 'error': {
        const code = (payload['code'] as string | undefined) ?? 'HTTP_MULTIPART_FAILED';
        const name = (payload['name'] as string | undefined) ?? 'http_multipart_failed';
        const message = (payload['message'] as string | undefined) ?? 'Multipart upload failed.';
        console.error(`[NativeHttpApi] sendMultipartRequest[${requestId}] FAILED: ${message}, +${Date.now() - t0}ms`);
        this.finishMultipartRequestError(requestId, code, name, message);
        return;
      }
      default:
        console.error(`[NativeHttpApi] sendMultipartRequest[${requestId}] UNKNOWN_WORKER_MESSAGE: ${command ?? 'undefined'}, +${Date.now() - t0}ms`);
        this.finishMultipartRequestError(
          requestId,
          'HTTP_MULTIPART_WORKER_PROTOCOL_ERROR',
          'http_multipart_worker_protocol_error',
          'Multipart upload worker returned an unknown message.',
        );
    }
  }

  private finishMultipartRequestSuccess(requestId: number, response: NativeHttpResponseOhos): void {
    const current = this.multipartRequests.get(requestId);
    if (!current) {
      return;
    }

    this.multipartRequests.delete(requestId);
    try {
      current.result.success(response);
    } finally {
      try {
        current.worker.terminate();
      } catch (_) {}
    }
  }

  private finishMultipartRequestError(requestId: number, code: string, name: string, message: string): void {
    const current = this.multipartRequests.get(requestId);
    if (!current) {
      return;
    }

    this.multipartRequests.delete(requestId);
    try {
      current.result.error(new FlutterError(code, name, message));
    } finally {
      try {
        current.worker.terminate();
      } catch (_) {}
    }
  }

  private toHeaderRecord(headers?: Map<string, string>): Record<string, string> {
    const record: Record<string, string> = {};
    if (!headers) {
      return record;
    }

    headers.forEach((value: string, key: string) => {
      if (key) {
        record[key] = value ?? '';
      }
    });

    return record;
  }

  private encodeBodyForWorker(body?: Uint8Array): string | undefined {
    if (!body || body.length === 0) {
      return undefined;
    }
    return new util.Base64Helper().encodeToStringSync(body);
  }

  private buildWorkerRequestJson(requestData: NativeHttpRequestOhos): string {
    return JSON.stringify({
      method: requestData.getMethod() ?? 'GET',
      url: requestData.getUrl() ?? '',
      headers: this.toHeaderRecord(requestData.getHeaders()),
      bodyBase64: this.encodeBodyForWorker(requestData.getBody()),
      connectTimeoutMs: requestData.getConnectTimeoutMs(),
      readTimeoutMs: requestData.getReadTimeoutMs(),
    });
  }

  private buildMultipartWorkerRequestJson(requestData: NativeHttpMultipartRequestOhos): string {
    return JSON.stringify({
      method: requestData.getMethod() ?? 'POST',
      url: requestData.getUrl() ?? '',
      headers: this.toHeaderRecord(requestData.getHeaders()),
      fields: this.toHeaderRecord(requestData.getFields()),
      fileFieldName: requestData.getFileFieldName() ?? '',
      filePath: requestData.getFilePath() ?? '',
      fileName: requestData.getFileName() ?? '',
      contentType: requestData.getContentType() ?? '',
      connectTimeoutMs: requestData.getConnectTimeoutMs(),
      readTimeoutMs: requestData.getReadTimeoutMs(),
    });
  }

  private toHeaderMap(headers?: Object, excludedKeys?: Set<string>): Map<string, string> {
    const result = new Map<string, string>();
    if (!headers || typeof headers !== 'object') {
      return result;
    }

    if (headers instanceof Map) {
      headers.forEach((value: Object, key: string) => {
        if (!key || excludedKeys?.has(key)) {
          return;
        }

        const normalizedValue = this.toHeaderValue(value);
        if (normalizedValue !== undefined) {
          result.set(key, normalizedValue);
        }
      });
      return result;
    }

    const record = headers as Record<string, Object>;
    Object.keys(record).forEach((key) => {
      if (excludedKeys?.has(key)) {
        return;
      }

      const normalizedValue = this.toHeaderValue(record[key]);
      if (normalizedValue !== undefined) {
        result.set(key, normalizedValue);
      }
    });
    return result;
  }

  private toHeaderValue(value?: Object): string | undefined {
    if (value === undefined || value === null) {
      return undefined;
    }

    if (value instanceof Array) {
      return value
        .filter((item: Object) => item !== undefined && item !== null)
        .map((item: Object) => `${item}`)
        .join(', ');
    }

    return `${value}`;
  }
}
