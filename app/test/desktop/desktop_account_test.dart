import 'dart:async';

import 'package:dsh_app/state/account_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../plugins/support/fake_plugin_host.dart' show FakeMuxLink;

class _NoPhoneEngine extends LocalConnectionController {
  @override
  Future<HostConnection?> build() async => null;
}

class _DesktopConnection extends RemoteConnectionController {
  _DesktopConnection(this.connection) : super(HostRef.thisComputer);

  final HostConnection connection;

  @override
  Future<HostConnection?> build() async => connection;
}

class _AccountLink extends FakeMuxLink {
  _AccountLink(this.signedIn);

  final bool signedIn;
  late DshMuxFrameHandler frame;

  @override
  void start({required DshMuxFrameHandler onFrame, required DshMuxLossHandler onLost}) {
    super.start(onFrame: onFrame, onLost: onLost);
    frame = onFrame;
  }

  @override
  void open(String streamId, String endpoint, Map<String, Object?> payload) {
    super.open(streamId, endpoint, payload);
    if (endpoint == 'account/watch') {
      scheduleMicrotask(
        () => frame({
          'type': 'item',
          'streamId': streamId,
          'value': {'status': signedIn ? 'credential-stored' : 'signed-out'},
        }),
      );
    }
  }
}

class _DesktopCarrier extends DshHttpCarrier {
  _DesktopCarrier(String origin, {this.signedIn = true}) : super(DshConnection(Uri.parse(origin)));

  final bool signedIn;
  Object? callbackOrigin;

  @override
  Future<DshMuxLink> openLink(MuxOptions options) async => _AccountLink(signedIn);

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    if (endpoint == 'account/startSignIn') {
      callbackOrigin = args['callbackOrigin'];
      return RpcOk({'status': 'credential-stored'});
    }
    if (endpoint == 'account/getProfile') {
      return RpcOk({
        'status': 'ready',
        'value': {'id': 'desktop', 'name': 'Desk'},
      });
    }
    throw StateError(endpoint);
  }
}

ProviderContainer _desktop({_DesktopCarrier? carrier, bool hasDsh = true, HostRef host = HostRef.thisComputer}) {
  final client = DshClient.withCarrier(carrier ?? _DesktopCarrier('http://127.0.0.1:53123'));
  final connection = HostConnection(client: client, isLocal: false, kind: host.kind, hostId: host.id, hasDsh: hasDsh);
  final container = ProviderContainer(
    overrides: [
      defaultHostProvider.overrideWithValue(HostRef.thisComputer),
      localConnectionProvider.overrideWith(_NoPhoneEngine.new),
      accountEngineStarterProvider.overrideWithValue(() async {}),
      remoteConnectionProvider(HostRef.thisComputer).overrideWith(() => _DesktopConnection(connection)),
    ],
  );
  addTearDown(() async {
    container.dispose();
    await client.close();
  });
  return container;
}

void main() {
  test('desktop uses the local DSH callback port and restores its signed-in profile', () async {
    final desktop = _desktop();
    final profile = Completer<AccountProfile>();
    desktop.listen(accountProvider, (_, next) {
      if (next.profile case final value? when !profile.isCompleted) profile.complete(value);
    });
    await desktop.read(remoteConnectionProvider(HostRef.thisComputer).future);
    expect(desktop.read(accountApiProvider)?.callbackOrigin, 'http://127.0.0.1:53123');
    expect((await profile.future.timeout(const Duration(seconds: 3))).name, 'Desk');
    expect(desktop.read(accountProvider).signedIn, isTrue);
  });

  test('desktop starts sign-in through its own DSH without a phone runtime', () async {
    final carrier = _DesktopCarrier('http://127.0.0.1:43456', signedIn: false);
    final desktop = _desktop(carrier: carrier);
    desktop.listen(accountProvider, (_, _) {});
    final result = await desktop.read(accountProvider.notifier).signIn().timeout(const Duration(seconds: 3));
    expect(result, SignInResult.success);
    expect(carrier.callbackOrigin, 'http://127.0.0.1:43456');
    expect(desktop.read(accountProvider).signedIn, isTrue);
  });

  test('an agents-only desktop reports a missing engine without waiting for the phone runtime', () async {
    final desktop = _desktop(hasDsh: false);
    desktop.listen(accountProvider, (_, _) {});
    final result = await desktop.read(accountProvider.notifier).signIn().timeout(const Duration(seconds: 3));
    expect(result, SignInResult.failed);
    expect(desktop.read(accountProvider).failure?.kind, SignInFailureKind.engine);
  });

  test('an agent host, paired forward or non-loopback address cannot own the local account', () async {
    for (final desktop in [
      _desktop(hasDsh: false),
      _desktop(host: const HostRef.computer('paired')),
      _desktop(carrier: _DesktopCarrier('http://192.0.2.1:53123')),
    ]) {
      await desktop.read(remoteConnectionProvider(HostRef.thisComputer).future);
      expect(desktop.read(accountApiProvider), isNull);
    }
  });
}
