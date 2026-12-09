// Copyright (c) 2026 LeafEvans
//
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

package io.github.leafevans.hoshi_gba

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

class MainActivity : FlutterActivity() {
    private var audio: AudioOutput? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        MethodChannel(messenger, "hoshi_gba/storage").setMethodCallHandler { call, result ->
            if (call.method == "saveDirectory") {
                result.success(filesDir.absolutePath)
            } else {
                result.notImplemented()
            }
        }
        MethodChannel(messenger, "hoshi_gba/audio").setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    val rate = call.argument<Int>("sampleRate") ?: 32768
                    val channels = call.argument<Int>("channels") ?: 2
                    audio?.close()
                    audio = AudioOutput(rate, channels).also { it.start() }
                    result.success(null)
                }
                "write" -> {
                    val pcm = call.arguments as? ByteArray
                    if (pcm == null || pcm.isEmpty()) {
                        result.error("bad-buffer", "write expects a byte buffer", null)
                    } else {
                        audio?.write(pcm)
                        result.success(null)
                    }
                }
                "stop" -> {
                    audio?.close()
                    audio = null
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onDestroy() {
        audio?.close()
        audio = null
        super.onDestroy()
    }
}

/// Streaming PCM output: a writer thread drains a small bounded queue into an
/// AudioTrack, so a slow frame drops a chunk instead of piling up latency.
private class AudioOutput(sampleRate: Int, channels: Int) {
    private val channelMask =
        if (channels == 2) AudioFormat.CHANNEL_OUT_STEREO else AudioFormat.CHANNEL_OUT_MONO
    private val bytesPerFrame = channels * 2
    private val queue = LinkedBlockingQueue<ByteArray>(QUEUE_CHUNKS)
    private val track = AudioTrack.Builder()
        .setAudioAttributes(
            AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_GAME)
                .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                .build()
        )
        .setAudioFormat(
            AudioFormat.Builder()
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setSampleRate(sampleRate)
                .setChannelMask(channelMask)
                .build()
        )
        .setTransferMode(AudioTrack.MODE_STREAM)
        .setBufferSizeInBytes(bufferBytes(sampleRate))
        .build()

    @Volatile
    private var running = true
    private val writer = Thread {
        while (running) {
            val chunk = try {
                queue.poll(200, TimeUnit.MILLISECONDS)
            } catch (interrupted: InterruptedException) {
                break
            } ?: continue
            if (running) {
                try {
                    track.write(chunk, 0, chunk.size)
                } catch (closed: IllegalStateException) {
                    break
                }
            }
        }
    }

    fun start() {
        track.play()
        writer.start()
    }

    fun write(pcm: ByteArray) {
        if (!queue.offer(pcm)) {
            // Stale audio is worse than a short gap.
            queue.poll()
            queue.offer(pcm)
        }
    }

    fun close() {
        running = false
        writer.interrupt()
        try {
            writer.join(500)
        } catch (interrupted: InterruptedException) {
            // The writer is already going away.
        }
        track.pause()
        track.flush()
        track.release()
    }

    private fun bufferBytes(sampleRate: Int): Int {
        val min = AudioTrack.getMinBufferSize(
            sampleRate,
            channelMask,
            AudioFormat.ENCODING_PCM_16BIT
        )
        return maxOf(min, sampleRate * bytesPerFrame * BUFFER_MILLIS / 1000)
    }

    private companion object {
        const val QUEUE_CHUNKS = 8
        const val BUFFER_MILLIS = 80
    }
}
