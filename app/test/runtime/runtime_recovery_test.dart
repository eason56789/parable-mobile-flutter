import 'dart:async';

import 'package:dsh_app/runtime/runtime_bridge.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Bridge extends RuntimeBridge {
  _Bridge(MethodChannel methods) : super(methods: methods);
  @override
  Stream<RuntimeEvent> get events => const Stream.empty();
  @override
  Future<RuntimeStatus> status() async => const RuntimeStatus(phase: RuntimePhase.notInstalled);
  @override
  Future<RuntimeLogSnapshot> logSnapshot({int lines = 300}) async => const RuntimeLogSnapshot([], 0);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/runtime-recovery');
  final calls = <MethodCall>[];
  var resetCode = 'ohos_reset_committed';
  Object? reopenError;
  late ProviderContainer container;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls.clear();
    resetCode = 'ohos_reset_committed';
    reopenError = PlatformException(code: 'ohos_restart_failed');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'reset' && resetCode.isNotEmpty) throw PlatformException(code: resetCode);
      if (call.method == 'reopenApp' && reopenError != null) throw reopenError!;
      return null;
    });
    container = ProviderContainer(overrides: [runtimeBridgeProvider.overrideWithValue(_Bridge(channel))]);
    container.read(localRuntimeProvider);
  });
  tearDown(() {
    container.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  });

  test('a committed reset requests reopen and propagates its failure, not a false completed reset', () async {
    Object? failure;
    try {
      await container.read(localRuntimeProvider.notifier).resetKeeping(const ResetKeep());
    } catch (error) {
      failure = error;
    }
    expect(calls.map((call) => call.method), ['reset', 'reopenApp']);
    expect(failure, isA<RuntimeResetPending>().having((error) => error.committed, 'committed', isTrue)
        .having((error) => error.reopenError, 'reopenError', isA<PlatformException>()));
  });
  test('a failed or conflicting reset never claims a committed marker and never reopens', () async {
    resetCode = 'ohos_reset_pending';
    await expectLater(container.read(localRuntimeProvider.notifier).resetKeeping(const ResetKeep()),
        throwsA(isA<RuntimeResetFailure>().having((error) => error.commitState, 'state', RuntimeResetCommitState.notCommitted)
            .having((error) => (error.cause as PlatformException).code, 'cause code', resetCode)));
    expect(calls.map((call) => call.method), ['reset']);
  });
  test('explicit reinstall keeps all options and returns pending after restart acknowledgement', () async {
    reopenError = null;
    final outcome = await container.read(localRuntimeProvider.notifier).resetAndReinstall(
        const ResetKeep(uiAndSkills: true, pluginsAndSettings: true));
    expect(outcome, RuntimeResetOutcome.pendingReopen);
    expect(calls.first.arguments, {'keep': ['uiAndSkills', 'pluginsAndSettings'], 'reinstall': true});
    expect(calls.map((call) => call.method), ['reset', 'reopenApp']);
  });
  test('legacy reset leaves Android wire and its void API unchanged after a normal native reply', () async {
    resetCode = '';
    await container.read(localRuntimeProvider.notifier).resetKeeping(ResetKeep.suggested);
    expect(calls.single.arguments, {'keep': ['uiAndSkills']});
  });
  test('a missing restart channel is also typed pending, without losing the durable acknowledgement', () async {
    reopenError = MissingPluginException('no ability bridge');
    await expectLater(container.read(localRuntimeProvider.notifier).resetAndReinstall(const ResetKeep()),
        throwsA(isA<RuntimeResetPending>().having((error) => error.reopenError, 'cause', isA<MissingPluginException>())));
  });

}
