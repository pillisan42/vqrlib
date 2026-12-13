package org.vqrlib.camera

import android.app.Activity
import androidx.lifecycle.LifecycleOwner
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry

/**
 * Flutter plugin entry point: owns the method/event channels and the preview
 * PlatformView factory, and creates one [VqrCameraSession] per `open`.
 *
 * Activity-aware: CameraX needs a [LifecycleOwner], which arrives via
 * [ActivityAware] (the host FlutterActivity is a ComponentActivity).
 */
class VqrCameraPlugin : FlutterPlugin, MethodChannel.MethodCallHandler, ActivityAware {
    private var methodChannel: MethodChannel? = null
    private var eventChannel: EventChannel? = null
    private var eventSink: EventChannel.EventSink? = null
    private var session: VqrCameraSession? = null
    private var activity: Activity? = null
    private var lifecycleOwner: LifecycleOwner? = null
    private var textureRegistry: TextureRegistry? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val messenger = binding.binaryMessenger
        methodChannel = MethodChannel(messenger, "org.vqrlib.camera/method")
            .also { it.setMethodCallHandler(this) }
        eventChannel = EventChannel(messenger, "org.vqrlib.camera/events")
        eventChannel?.setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(args: Any?, sink: EventChannel.EventSink) {
                eventSink = sink
            }

            override fun onCancel(args: Any?) {
                eventSink = null
            }
        })
        textureRegistry = binding.textureRegistry
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methodChannel?.setMethodCallHandler(null)
        eventChannel?.setStreamHandler(null)
        methodChannel = null
        eventChannel = null
        eventSink = null
        session?.close()
        session = null
        activity = null
        lifecycleOwner = null
        textureRegistry = null
    }

    // --- ActivityAware ------------------------------------------------------

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
        lifecycleOwner = binding.activity as? LifecycleOwner
    }

    override fun onDetachedFromActivityForConfigChanges() {
        // Keep the session; the reattach below refreshes the owner.
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activity = binding.activity
        lifecycleOwner = binding.activity as? LifecycleOwner
    }

    override fun onDetachedFromActivity() {
        session?.close()
        session = null
        activity = null
        lifecycleOwner = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "open" -> {
                if (session != null) {
                    result.error("already-open", "A camera session is already open", null)
                    return
                }
                val act = activity
                val lifecycle = lifecycleOwner
                val registry = textureRegistry
                if (act == null || lifecycle == null || registry == null) {
                    result.error(
                        "no-activity",
                        "No Activity/LifecycleOwner/TextureRegistry attached", null,
                    )
                    return
                }
                val width = (call.argument<Int>("width")) ?: 1920
                val height = (call.argument<Int>("height")) ?: 1080
                val fps = (call.argument<Int>("fps")) ?: 30
                val channels = (call.argument<Int>("channels")) ?: 4
                val scheme = (call.argument<Int>("scheme")) ?: 2
                val scanThreads = (call.argument<Int>("scanThreads")) ?: 3
                val s = VqrCameraSession(act, lifecycle, registry) { event ->
                    eventSink?.success(event)
                }
                s.configure(width, height, fps, channels, scheme, scanThreads)
                session = s
                // The preview renders into a Flutter texture (id handed to
                // Dart, which shows it with a Texture widget — no platform
                // view, so no misplacement bugs).
                val textureId = s.open()
                result.success(mapOf("textureId" to textureId))
            }
            "focus" -> {
                val s = session
                if (s == null) {
                    result.error("not-open", "No camera session open", null)
                } else {
                    val x = (call.argument<Number>("x"))?.toFloat() ?: 0f
                    val y = (call.argument<Number>("y"))?.toFloat() ?: 0f
                    val w = (call.argument<Number>("w"))?.toFloat() ?: 1f
                    val h = (call.argument<Number>("h"))?.toFloat() ?: 1f
                    s.focusAt(x, y, w, h)
                    result.success(true)
                }
            }
            "newSession" -> {
                val s = session
                if (s == null) {
                    result.error("not-open", "No camera session open", null)
                } else {
                    s.newSession()
                    result.success(true)
                }
            }
            "close" -> {
                session?.close()
                session = null
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }
}