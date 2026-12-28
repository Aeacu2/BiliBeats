package com.bilibeats.app

import android.Manifest
import android.app.Activity
import android.content.pm.PackageManager
import android.media.MediaRecorder
import android.os.Build
import androidx.core.app.ActivityCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

internal class VoiceInput(private val activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "bilibeats/voice_recording")
    private var permission: MethodChannel.Result? = null
    private var recorder: MediaRecorder? = null
    private var path: String? = null
    private var saved = false
    private var visible = false

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "requestPermission" -> requestPermission(result)
                "start" -> start(call.argument<String>("path"), result)
                "stop" -> result.success(finish())
                else -> result.notImplemented()
            }
        }
    }

    private fun hasPermission(): Boolean =
        ActivityCompat.checkSelfPermission(activity, Manifest.permission.RECORD_AUDIO) ==
            PackageManager.PERMISSION_GRANTED

    private fun requestPermission(result: MethodChannel.Result) {
        if (hasPermission()) {
            result.success(true)
        } else if (permission == null && visible) {
            permission = result
            ActivityCompat.requestPermissions(
                activity, arrayOf(Manifest.permission.RECORD_AUDIO), permissionRequest,
            )
        } else {
            result.success(false)
        }
    }

    fun onPermissionResult(requestCode: Int) {
        if (requestCode != permissionRequest) return
        val result = permission
        permission = null
        result?.success(hasPermission())
    }

    @Suppress("DEPRECATION")
    private fun start(output: String?, result: MethodChannel.Result) {
        if (output.isNullOrEmpty() || recorder != null || !visible || !hasPermission()) {
            result.error("voice_start", "Microphone unavailable", null)
            return
        }
        saved = false
        var capture: MediaRecorder? = null
        try {
            val input = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                MediaRecorder(activity)
            } else {
                MediaRecorder()
            }
            capture = input
            // Use the normal microphone route and leave the media route and
            // audio focus to the player, including stereo Bluetooth output.
            input.setAudioSource(MediaRecorder.AudioSource.MIC)
            input.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
            input.setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
            input.setAudioChannels(1)
            input.setAudioEncodingBitRate(96000)
            input.setOutputFile(output)
            input.setOnErrorListener { failed, _, _ ->
                if (recorder === failed) end(usable = false)
            }
            input.prepare()
            input.start()
            path = output
            recorder = input
            result.success(null)
        } catch (error: Exception) {
            capture?.release()
            result.error("voice_start", error.message, null)
        }
    }

    private fun finish(usable: Boolean = true): Boolean {
        val input = recorder ?: return saved
        recorder = null
        saved = try {
            input.stop()
            usable
        } catch (_: RuntimeException) {
            // MediaRecorder throws when stopped before receiving audio.
            false
        } finally {
            input.release()
        }
        return saved
    }

    private fun end(usable: Boolean = true) {
        if (recorder == null) return
        finish(usable)
        channel.invokeMethod("ended", path)
    }

    fun onStart() {
        visible = true
    }

    fun onStop() {
        visible = false
        end()
    }

    fun close() {
        end()
        permission?.success(false)
        permission = null
        channel.setMethodCallHandler(null)
    }

    private companion object {
        const val permissionRequest = 2003
    }
}
