import { FlutterPlugin, FlutterPluginBinding } from '@ohos/flutter_ohos';

import { NativeHttpApiOhos } from './NativeHttpApiOhos.g';
import { ensureOhosHttpFfiBootstrap } from './OhosHttpFfiBootstrap';
import { NativeHttpApiImpl } from './NativeHttpApiImpl';
import { URLSessionManager } from './URLSessionManager';

export default class OhosHttpPlugin implements FlutterPlugin {
  private api?: NativeHttpApiImpl;
  getUniqueClassName(): string {
    return 'OhosHttpPlugin';
  }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    ensureOhosHttpFfiBootstrap(binding.getApplicationContext());
    const messenger = binding.getBinaryMessenger();
    const context = binding.getApplicationContext();
    URLSessionManager.removeLegacyWebSocketCredentials(context);
    URLSessionManager.reapAbandonedWebSocketCredentials(context);
    const api = new NativeHttpApiImpl(context, messenger);
    this.api = api;
    NativeHttpApiOhos.setup(messenger, api);
  }

  onDetachedFromEngine(binding: FlutterPluginBinding): void {
    this.api?.disposeWebSockets();
    this.api = undefined;
    NativeHttpApiOhos.setup(binding.getBinaryMessenger(), null);
  }
}
