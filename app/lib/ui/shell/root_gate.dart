import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../launch/launch_state.dart';
import '../../launch/startup_trace.dart';
import '../../diagnostics/diagnostics_publish.dart';
import '../../diagnostics/automatic_diagnostics.dart';
import '../../runtime/runtime_bridge.dart' show RuntimePhase;
import '../../runtime/runtime_state.dart';
import '../../share_code/guest_fs.dart';
import '../../state/android_features.dart';
import '../../state/engine_control.dart';
import '../../state/hosts_state.dart';
import '../../state/ohos_linux_state.dart';
import '../../state/onboarding_state.dart';
import '../../state/settings_state.dart';
import 'home_shell.dart';
import '../../ui_config/ui_skill.dart';
import '../theme/theme.dart';
import 'brand_mark.dart';
import 'usage_upgrade_notice.dart';

/// App root: waits for settings, the last host and the saved setup state to
/// arrive, then shows the home shell.
///
/// Parable is a desktop agent reached over REST + SSE: the phone runs no engine
/// of its own, so there is no first-run setup here — no engine install, no
/// 「本机 / 远程主机」 choice and no DeepSeek key on the phone.
///
/// It still auto-starts a local engine once per launch when one is available
/// and 设置 › 引擎 › 打开 App 时自动启动 is on, and publishes this launch's
/// diagnostics snapshot for it.
class RootGate extends ConsumerStatefulWidget {
  const RootGate({super.key, this.home});

  /// The home shell (tests pass a stand-in).
  @visibleForTesting
  final Widget? home;

  @override
  ConsumerState<RootGate> createState() => _RootGateState();
}

class _RootGateState extends ConsumerState<RootGate> {
  bool _decided = false;

  /// Published this engine run's diagnostics snapshot (the agent reads it on demand).
  bool _publishedDiagnostics = false;
  bool _launchReady = false;
  bool _autoStartDone = false;

  /// Writes the diagnostics snapshot once per engine run, after the frame that saw it.
  /// Widget tests have no rootfs and must not leave diagnostics timeouts behind.
  void _publishDiagnostics() {
    if (_publishedDiagnostics || Platform.environment.containsKey('FLUTTER_TEST')) return;
    _publishedDiagnostics = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(ref.read(diagnosticsPublisherProvider).publish());
    });
  }

  void _maybeAutoStart() {
    if (_autoStartDone) return;
    _autoStartDone = true;
    final settings = ref.read(settingsProvider);
    if (!settings.autoStartLocal) return;
    final status = ref.read(localRuntimeProvider).status;
    // After repeated crashes with automatic safe mode off, the failure card
    // waits for the user instead of starting again.
    if (EngineControl.startsAtLaunch(status)) {
      unawaited(ref.read(localRuntimeProvider.notifier).start());
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(automaticDiagnosticsProvider);
    final settings = ref.watch(settingsProvider);
    // This build has no on-device engine. Watching localRuntimeProvider here
    // made the splash wait for a native bridge that never answers on a device
    // without it — the app could never leave the launch screen.
    final runtime = ref.watch(localRuntimeProvider.select((s) => (status: s.status, loaded: true)));
    final prefs = ref.watch(onboardingPrefsProvider);
    // The last host comes back while the splash shows.
    ref.read(activeHostProvider);

    // Each start of the on-device engine writes the bundled skills (dsh-go-ui,
    // dsh-go-plugin) into its skills folder, while they are still the app's.
    ref.listen(uiSkillAutoInstallProvider, (_, _) {});
    // The rootfs came or went: files read straight from it look again.
    ref.listen(localRuntimeProvider.select((s) => s.status.installedVersion), (prev, next) {
      if (prev != next) ref.invalidate(guestFsProvider);
    });
    // The engine is up: write this run's diagnostics where its agent can read them
    // (dsh-go-support does). A restart publishes the next snapshot.
    ref.listen(localRuntimeProvider.select((s) => s.status.phase), (_, next) {
      if (next == RuntimePhase.running) {
        _publishDiagnostics();
        // The engine forgets the Linux switch and proxy on every start.
        if (ref.read(operatingSystemProvider) == 'ohos') unawaited(ref.read(ohosLinuxProvider.notifier).restore());
      } else {
        _publishedDiagnostics = false;
      }
    });
    if (runtime.status.phase == RuntimePhase.running) _publishDiagnostics();

    final Widget child;
    if (!settings.loaded || !runtime.loaded || !prefs.loaded) {
      StartupTrace.mark('waiting: settings ${settings.loaded}, engine ${runtime.loaded}, setup ${prefs.loaded}');
      child = const _Splash();
    } else {
      if (!_decided) _decided = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _maybeAutoStart();
      });
      // No onboarding: this build talks to a computer, so the first page
      // after the splash is the shell itself.
      child = UsageUpgradeNotice(child: widget.home ?? const HomeShell());
    }
    if (child is! _Splash && !_launchReady) {
      // 启动画面: the first page is up. The launch screen goes once its motion has played its round.
      _launchReady = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        StartupTrace.mark('first page');
        final launch = LaunchController.active.value;
        if (launch == null) return StartupTrace.finished();
        launch.ready();
      });
    }
    return AnimatedSwitcher(
      duration: AppMotion.of(context, AppMotion.page),
      switchInCurve: AppMotion.enter,
      switchOutCurve: AppMotion.exit,
      child: KeyedSubtree(
        key: ValueKey(child is _Splash ? 'splash' : 'home'),
        child: child,
      ),
    );
  }
}

/// Shown for the few hundred ms before settings and runtime status arrive. Same
/// colour as the Android launch window; the mark fades in only if loading is slow.
class _Splash extends StatefulWidget {
  const _Splash();

  @override
  State<_Splash> createState() => _SplashState();
}

/// HarmonyOS finishes a reset as the app opens, before the first status: a
/// reinstall can take a while under the mark.
class _ResetFinishing extends ConsumerWidget {
  const _ResetFinishing();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (ref.watch(operatingSystemProvider) != 'ohos' ||
        ref.watch(localRuntimeProvider.select((s) => s.progress)) == null) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Text(context.l10n.harmonyResetFinishing, style: Theme.of(context).textTheme.bodySmall),
    );
  }
}

class _SplashState extends State<_Splash> {
  bool _visible = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(const Duration(milliseconds: 400), () {
      if (mounted) setState(() => _visible = true);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: dshSystemOverlay(Theme.of(context).brightness),
      child: AppBackdrop(
        child: Center(
          child: AnimatedOpacity(
            opacity: _visible ? 1 : 0,
            duration: AppMotion.of(context, AppMotion.slow),
            child: const Column(
              mainAxisSize: MainAxisSize.min,
              children: [BrandMark(size: 64, tile: true), _ResetFinishing()],
            ),
          ),
        ),
      ),
    );
  }
}
