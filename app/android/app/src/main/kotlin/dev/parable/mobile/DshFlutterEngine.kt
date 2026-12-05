package dev.parable.mobile

import android.content.Context
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import dev.parable.mobile.files.FilesPlugin
import dev.parable.mobile.links.LinksPlugin
import dev.parable.mobile.notify.NotifyPlugin
import dev.parable.mobile.phone.PhonePlugin
import dev.parable.mobile.remote.RemoteBackgroundService
import dev.parable.mobile.runtime.RuntimePlugin
import dev.parable.mobile.share.SharePlugin
import dev.parable.mobile.shortcuts.ShortcutsPlugin
import dev.parable.mobile.update.UpdatePlugin
import dev.parable.mobile.voice.VoicePlugin

/** Activity and the companion service own leases on this same process engine. */
object DshFlutterEngine {
    const val ENGINE_ID = "dsh-main"

    @Synchronized
    fun getOrCreate(context: Context): FlutterEngine {
        val cache = FlutterEngineCache.getInstance()
        cache.get(ENGINE_ID)?.let { return it }
        val appContext = context.applicationContext
        return FlutterEngine(appContext).also { engine ->
            val runtime = RuntimePlugin()
            engine.plugins.add(runtime)
            engine.plugins.add(PhonePlugin())
            engine.plugins.add(NotifyPlugin())
            engine.plugins.add(FilesPlugin())
            engine.plugins.add(LinksPlugin())
            engine.plugins.add(UpdatePlugin())
            engine.plugins.add(VoicePlugin())
            engine.plugins.add(SharePlugin())
            engine.plugins.add(ShortcutsPlugin())
            engine.plugins.add(dev.parable.mobile.diagnostics.DiagnosticsPlugin())
            engine.plugins.add(dev.parable.mobile.media.MediaPlugin())
            engine.plugins.add(dev.parable.mobile.media.MediaVideoPlugin())
            engine.plugins.add(dev.parable.mobile.icons.LauncherIconPlugin())
            engine.plugins.add(dev.parable.mobile.theme.DynamicColorPlugin())
            engine.plugins.add(dev.parable.mobile.feel.FeelPlugin())
            engine.plugins.add(dev.parable.mobile.performance.PerformancePlugin())
            engine.plugins.add(dev.parable.mobile.pet.PetOverlayPlugin())
            engine.plugins.add(dev.parable.mobile.islands.IslandsPlugin())
            engine.plugins.add(dev.parable.mobile.nativemedia.NativeMediaPlugin())
            engine.plugins.add(dev.parable.mobile.nativefiles.NativeFilesPlugin())
            engine.plugins.add(dev.parable.mobile.web.WebFilesPlugin())
            engine.plugins.add(dev.parable.mobile.launch.LaunchPlugin())
            engine.plugins.add(dev.parable.mobile.launch.LaunchClipPlugin())
            engine.plugins.add(dev.parable.mobile.icons.PictureShortcutPlugin())
            engine.plugins.add(dev.parable.mobile.usage.UsagePlugin())
            engine.plugins.add(dev.parable.mobile.companion.CompanionVoicePlugin())
            engine.plugins.add(dev.parable.mobile.speech.SpeechPlugin())
            engine.plugins.add(dev.parable.mobile.companion.CompanionWidgetPlugin())
            engine.plugins.add(dev.parable.mobile.companion.CompanionReminderPlugin())
            engine.plugins.add(dev.parable.mobile.companion.CompanionMapPlugin())
            engine.plugins.add(dev.parable.mobile.companion.CompanionEmbeddingPlugin())
            engine.plugins.add(dev.parable.mobile.companion.CompanionNoticesPlugin())
            engine.plugins.add(dev.parable.mobile.companion.CompanionAlwaysOnPlugin())
            // A disconnect can arrive after MainActivity has detached from this cached engine.
            MethodChannel(
                engine.dartExecutor.binaryMessenger, "dev.parable.mobile/remote_background",
            ).setMethodCallHandler { call, result ->
                when (call.method) {
                    "requestRemoteLocation" -> runtime.requestRemoteLocation(result)
                    "setRemoteActive", "setRemoteAudio", "setRemoteLocation" -> {
                        val enabled = call.arguments as? Boolean
                        if (enabled == null) {
                            result.error("bad_args", "Expected a boolean", null)
                        } else {
                            when (call.method) {
                                "setRemoteActive" -> RemoteBackgroundService.setRemoteActive(appContext, enabled)
                                "setRemoteAudio" -> RemoteBackgroundService.setRemoteAudio(enabled)
                                "setRemoteLocation" -> RemoteBackgroundService.setRemoteLocation(enabled)
                            }
                            result.success(null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
            engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
            cache.put(ENGINE_ID, engine)
        }
    }

}
