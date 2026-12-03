package com.carriez.flutter_hbb

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.nio.ByteBuffer
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong

private const val LUME_DECODE_ERROR = -1
private const val LUME_DECODE_NEED_MORE = 0
private const val LUME_DECODE_RENDERED = 1
private const val LUME_DECODE_NEED_KEYFRAME = 2

private const val LUME_CODEC_H264 = 1
private const val LUME_CODEC_H265 = 2

private fun packDecodeResult(status: Int, width: Int, height: Int): Long {
    if (status < 0) return -1L
    return ((status.toLong() and 0xFFFFL) shl 48) or
        ((width.toLong() and 0xFFFFL) shl 16) or
        (height.toLong() and 0xFFFFL)
}

private data class SelectedHwDecoder(
    val name: String,
    val supportsLowLatency: Boolean,
    val supportsAdaptivePlayback: Boolean,
    val maxWidth: Int,
    val maxHeight: Int
)

private class LumeAndroidVideoSurface(
    val handle: Long,
    private val producer: TextureRegistry.SurfaceProducer
) {
    private val logTag = "LumeVideoSurface"
    private val lock = Any()

    private var disposed = false
    private var surfaceReady = true
    private var activeCodecType = 0
    private var codec: MediaCodec? = null
    private var activeVps: ByteArray? = null
    private var activeSps: ByteArray? = null
    private var activePps: ByteArray? = null
    private var needsKeyframe = true
    private var awaitingFirstFrame = true
    private var outputWidth = 1920
    private var outputHeight = 1080
    private var presentationTimeUs = 0L
    private val bufferInfo = MediaCodec.BufferInfo()
    private var packetScratch = ByteArray(0)

    val textureId: Long
        get() = producer.id()

    init {
        try {
            producer.setSize(outputWidth, outputHeight)
        } catch (e: Exception) {
            Log.w(logTag, "Initial setSize failed: ${e.message}")
        }
        producer.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
            override fun onSurfaceCreated() {
                synchronized(lock) {
                    surfaceReady = true
                    needsKeyframe = true
                    awaitingFirstFrame = true
                }
            }

            override fun onSurfaceDestroyed() {
                synchronized(lock) {
                    surfaceReady = false
                    releaseCodecLocked()
                    needsKeyframe = true
                    awaitingFirstFrame = true
                }
            }
        })
    }

    fun reset() {
        synchronized(lock) {
            releaseCodecLocked()
            activeVps = null
            activeSps = null
            activePps = null
            activeCodecType = 0
            needsKeyframe = true
            awaitingFirstFrame = true
        }
    }

    fun dispose() {
        synchronized(lock) {
            if (disposed) return
            disposed = true
            surfaceReady = false
            releaseCodecLocked()
            try {
                producer.setCallback(null)
            } catch (_: Exception) {
            }
            try {
                producer.release()
            } catch (e: Exception) {
                Log.w(logTag, "SurfaceProducer.release failed: ${e.message}")
            }
        }
    }

    fun decodeFrame(codecType: Int, directBuffer: ByteBuffer): Long {
        synchronized(lock) {
            if (disposed || !surfaceReady) {
                return packDecodeResult(LUME_DECODE_NEED_KEYFRAME, 0, 0)
            }
            val length = directBuffer.remaining()
            if (length <= 0) {
                return packDecodeResult(LUME_DECODE_NEED_MORE, 0, 0)
            }

            if (packetScratch.size < length) {
                packetScratch = ByteArray(length)
            }
            directBuffer.get(packetScratch, 0, length)

            if (activeCodecType != codecType) {
                releaseCodecLocked()
                activeVps = null
                activeSps = null
                activePps = null
                activeCodecType = codecType
                needsKeyframe = true
            }

            val nalRanges = parseAnnexBNalRanges(packetScratch, length)
            if (nalRanges.isEmpty()) {
                return packDecodeResult(LUME_DECODE_NEED_MORE, 0, 0)
            }

            var newVps: ByteArray? = null
            var newSps: ByteArray? = null
            var newPps: ByteArray? = null
            var hasIdr = false
            var hasVclSlice = false

            for (idx in nalRanges.indices step 2) {
                val start = nalRanges[idx]
                val end = nalRanges[idx + 1]
                if (start >= end) continue
                val firstByte = packetScratch[start].toInt() and 0xFF
                if (codecType == LUME_CODEC_H264) {
                    when (firstByte and 0x1F) {
                        7 -> newSps = packetScratch.copyOfRange(start, end)
                        8 -> newPps = packetScratch.copyOfRange(start, end)
                        5 -> {
                            hasIdr = true
                            hasVclSlice = true
                        }
                        in 1..4 -> hasVclSlice = true
                    }
                } else if (codecType == LUME_CODEC_H265) {
                    when ((firstByte shr 1) and 0x3F) {
                        32 -> newVps = packetScratch.copyOfRange(start, end)
                        33 -> newSps = packetScratch.copyOfRange(start, end)
                        34 -> newPps = packetScratch.copyOfRange(start, end)
                        19, 20, 21 -> {
                            hasIdr = true
                            hasVclSlice = true
                        }
                        in 0..31 -> hasVclSlice = true
                    }
                } else {
                    return -1L
                }
            }

            var paramsChanged = false
            if (newVps != null && !newVps.contentEquals(activeVps)) {
                activeVps = newVps
                paramsChanged = true
            }
            if (newSps != null && !newSps.contentEquals(activeSps)) {
                activeSps = newSps
                paramsChanged = true
            }
            if (newPps != null && !newPps.contentEquals(activePps)) {
                activePps = newPps
                paramsChanged = true
            }

            if (paramsChanged || codec == null) {
                if (hasRequiredParameterSetsLocked(codecType)) {
                    if (!configureCodecLocked(codecType)) {
                        return -1L
                    }
                    needsKeyframe = true
                    awaitingFirstFrame = true
                }
            }

            if (!hasVclSlice) {
                return packDecodeResult(LUME_DECODE_NEED_MORE, 0, 0)
            }

            val activeCodec = codec ?: return packDecodeResult(LUME_DECODE_NEED_KEYFRAME, 0, 0)
            if (needsKeyframe && !hasIdr) {
                // Drain any already-decoded output frame before requesting a new keyframe.
                if (drainOutputsLocked(activeCodec, 0L)) {
                    awaitingFirstFrame = false
                    return packDecodeResult(LUME_DECODE_RENDERED, outputWidth, outputHeight)
                }
                return packDecodeResult(LUME_DECODE_NEED_KEYFRAME, 0, 0)
            }

            try {
                val inputIndex = activeCodec.dequeueInputBuffer(10_000L)
                if (inputIndex < 0) {
                    // Drain any backed-up output before retrying input dequeue once.
                    drainOutputsLocked(activeCodec, 0L)
                    val retryIndex = activeCodec.dequeueInputBuffer(5_000L)
                    if (retryIndex < 0) {
                        return packDecodeResult(LUME_DECODE_NEED_MORE, 0, 0)
                    }
                    queueInputLocked(activeCodec, retryIndex, length, hasIdr)
                } else {
                    queueInputLocked(activeCodec, inputIndex, length, hasIdr)
                }

                // Once an IDR is queued into MediaCodec, subsequent P-frames are valid even if
                // the hardware decoder takes a few extra milliseconds to emit output buffer #0.
                if (hasIdr) {
                    needsKeyframe = false
                }

                // Cold-start MediaCodec emits INFO_OUTPUT_FORMAT_CHANGED before the first decoded
                // frame; give the first frame a larger budget so static desktops never stall.
                val drainBudgetUs = if (awaitingFirstFrame) 150_000L else 15_000L
                val rendered = drainOutputsLocked(activeCodec, drainBudgetUs)
                if (rendered) {
                    awaitingFirstFrame = false
                    return packDecodeResult(LUME_DECODE_RENDERED, outputWidth, outputHeight)
                }
                return packDecodeResult(LUME_DECODE_NEED_MORE, 0, 0)
            } catch (e: Exception) {
                Log.w(logTag, "MediaCodec decode exception: ${e.message}")
                releaseCodecLocked()
                needsKeyframe = true
                awaitingFirstFrame = true
                return -1L
            }
        }
    }

    private fun queueInputLocked(
        activeCodec: MediaCodec,
        inputIndex: Int,
        length: Int,
        hasIdr: Boolean
    ) {
        val inputBuffer = activeCodec.getInputBuffer(inputIndex)
            ?: throw IllegalStateException("MediaCodec input buffer $inputIndex is null")
        inputBuffer.clear()
        if (inputBuffer.remaining() < length) {
            throw IllegalStateException("Packet ($length) exceeds MediaCodec input buffer (${inputBuffer.remaining()})")
        }
        inputBuffer.put(packetScratch, 0, length)
        presentationTimeUs += 16_666L
        val flags = if (hasIdr) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
        activeCodec.queueInputBuffer(inputIndex, 0, length, presentationTimeUs, flags)
    }

    private fun drainOutputsLocked(activeCodec: MediaCodec, budgetUs: Long): Boolean {
        val deadlineNs = if (budgetUs > 0L) System.nanoTime() + budgetUs * 1_000L else 0L
        var latestIndex = -1
        while (true) {
            val pollTimeoutUs = if (latestIndex >= 0 || budgetUs <= 0L) {
                // Already have a frame ready (or non-blocking poll): drain backlog without waiting.
                0L
            } else {
                val remainingUs = (deadlineNs - System.nanoTime()) / 1_000L
                if (remainingUs <= 0L) {
                    0L
                } else {
                    minOf(remainingUs, 15_000L)
                }
            }
            val outIndex = activeCodec.dequeueOutputBuffer(bufferInfo, pollTimeoutUs)
            when {
                outIndex >= 0 -> {
                    if (latestIndex >= 0) {
                        // Drop stale queued frame to minimize display latency.
                        activeCodec.releaseOutputBuffer(latestIndex, false)
                    }
                    latestIndex = outIndex
                }
                outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    // Keep waiting up to deadlineNs for the actual first decoded frame.
                    applyOutputFormatLocked(activeCodec.outputFormat)
                }
                outIndex == MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED -> {
                    // Deprecated status on older APIs; continue polling within budget.
                }
                outIndex == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                    if (latestIndex >= 0 || budgetUs <= 0L || System.nanoTime() >= deadlineNs) {
                        break
                    }
                }
                else -> break
            }
        }
        if (latestIndex >= 0) {
            activeCodec.releaseOutputBuffer(latestIndex, true)
            return true
        }
        return false
    }

    private fun applyOutputFormatLocked(format: MediaFormat) {
        var w = if (format.containsKey(MediaFormat.KEY_WIDTH)) {
            format.getInteger(MediaFormat.KEY_WIDTH)
        } else {
            outputWidth
        }
        var h = if (format.containsKey(MediaFormat.KEY_HEIGHT)) {
            format.getInteger(MediaFormat.KEY_HEIGHT)
        } else {
            outputHeight
        }
        if (format.containsKey("crop-left") && format.containsKey("crop-right")) {
            w = format.getInteger("crop-right") - format.getInteger("crop-left") + 1
        }
        if (format.containsKey("crop-top") && format.containsKey("crop-bottom")) {
            h = format.getInteger("crop-bottom") - format.getInteger("crop-top") + 1
        }
        if (w > 0 && h > 0 && (w != outputWidth || h != outputHeight)) {
            outputWidth = w
            outputHeight = h
            try {
                producer.setSize(w, h)
            } catch (e: Exception) {
                Log.w(logTag, "SurfaceProducer.setSize($w, $h) failed: ${e.message}")
            }
        }
    }

    private fun hasRequiredParameterSetsLocked(codecType: Int): Boolean {
        return when (codecType) {
            LUME_CODEC_H264 -> activeSps != null && activePps != null
            LUME_CODEC_H265 -> activeVps != null && activeSps != null && activePps != null
            else -> false
        }
    }

    private fun configureCodecLocked(codecType: Int): Boolean {
        releaseCodecLocked()
        val mime = when (codecType) {
            LUME_CODEC_H264 -> MediaFormat.MIMETYPE_VIDEO_AVC
            LUME_CODEC_H265 -> MediaFormat.MIMETYPE_VIDEO_HEVC
            else -> return false
        }
        val selected = selectHardwareDecoder(mime)
        if (selected == null) {
            Log.w(logTag, "No hardware MediaCodec decoder available for $mime")
            return false
        }
        val surface = try {
            producer.surface
        } catch (e: Exception) {
            Log.w(logTag, "SurfaceProducer.getSurface failed: ${e.message}")
            return false
        }
        if (!surface.isValid) {
            Log.w(logTag, "SurfaceProducer surface is invalid")
            return false
        }

        val formatWithExtras = buildMediaFormatLocked(codecType, mime, selected, includeLowLatency = true)
        if (tryStartCodecLocked(selected.name, formatWithExtras, surface)) {
            Log.i(logTag, "Started HW decoder ${selected.name} ($mime, lowLatency=${selected.supportsLowLatency})")
            return true
        }
        val minimalFormat = buildMediaFormatLocked(codecType, mime, selected, includeLowLatency = false)
        if (tryStartCodecLocked(selected.name, minimalFormat, surface)) {
            Log.i(logTag, "Started HW decoder ${selected.name} ($mime, minimal format fallback)")
            return true
        }
        return false
    }

    private fun buildMediaFormatLocked(
        codecType: Int,
        mime: String,
        selected: SelectedHwDecoder,
        includeLowLatency: Boolean
    ): MediaFormat {
        val format = MediaFormat.createVideoFormat(mime, outputWidth.coerceAtLeast(64), outputHeight.coerceAtLeast(64))
        if (codecType == LUME_CODEC_H264) {
            activeSps?.let { format.setByteBuffer("csd-0", wrapWithStartCode(it)) }
            activePps?.let { format.setByteBuffer("csd-1", wrapWithStartCode(it)) }
        } else if (codecType == LUME_CODEC_H265) {
            val vps = activeVps
            val sps = activeSps
            val pps = activePps
            if (vps != null && sps != null && pps != null) {
                format.setByteBuffer("csd-0", wrapMultipleWithStartCode(vps, sps, pps))
            }
        }
        if (includeLowLatency) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && selected.supportsLowLatency) {
                format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                format.setInteger(MediaFormat.KEY_PRIORITY, 0)
            }
            if (selected.supportsAdaptivePlayback) {
                format.setInteger(MediaFormat.KEY_MAX_WIDTH, minOf(3840, selected.maxWidth))
                format.setInteger(MediaFormat.KEY_MAX_HEIGHT, minOf(2160, selected.maxHeight))
            }
        }
        return format
    }

    private fun tryStartCodecLocked(
        decoderName: String,
        format: MediaFormat,
        surface: android.view.Surface
    ): Boolean {
        var instance: MediaCodec? = null
        return try {
            instance = MediaCodec.createByCodecName(decoderName)
            instance.configure(format, surface, null, 0)
            instance.start()
            codec = instance
            true
        } catch (e: Exception) {
            Log.w(logTag, "Failed to start $decoderName: ${e.message}")
            try {
                instance?.release()
            } catch (_: Exception) {
            }
            false
        }
    }

    private fun releaseCodecLocked() {
        val c = codec
        codec = null
        if (c != null) {
            try {
                c.stop()
            } catch (_: Exception) {
            }
            try {
                c.release()
            } catch (_: Exception) {
            }
        }
    }

    private fun wrapWithStartCode(nal: ByteArray): ByteBuffer {
        val buf = ByteBuffer.allocate(4 + nal.size)
        buf.put(0).put(0).put(0).put(1).put(nal)
        buf.flip()
        return buf
    }

    private fun wrapMultipleWithStartCode(vararg nals: ByteArray): ByteBuffer {
        var total = 0
        for (n in nals) total += 4 + n.size
        val buf = ByteBuffer.allocate(total)
        for (n in nals) {
            buf.put(0).put(0).put(0).put(1).put(n)
        }
        buf.flip()
        return buf
    }

    private fun parseAnnexBNalRanges(data: ByteArray, length: Int): IntArray {
        if (length < 4) return IntArray(0)
        val result = ArrayList<Int>(8)
        var i = 0
        var nalStart = -1
        while (i + 2 < length) {
            var scLen = 0
            if (data[i].toInt() == 0 && data[i + 1].toInt() == 0) {
                if (data[i + 2].toInt() == 1) {
                    scLen = 3
                } else if (i + 3 < length && data[i + 2].toInt() == 0 && data[i + 3].toInt() == 1) {
                    scLen = 4
                }
            }
            if (scLen > 0) {
                if (nalStart >= 0 && i > nalStart) {
                    result.add(nalStart)
                    result.add(i)
                }
                i += scLen
                nalStart = i
            } else {
                i += 1
            }
        }
        if (nalStart >= 0 && length > nalStart) {
            result.add(nalStart)
            result.add(length)
        }
        val out = IntArray(result.size)
        for (idx in result.indices) {
            out[idx] = result[idx]
        }
        return out
    }

    private fun selectHardwareDecoder(mime: String): SelectedHwDecoder? {
        val list = MediaCodecList(MediaCodecList.REGULAR_CODECS)
        var best: SelectedHwDecoder? = null
        for (info in list.codecInfos) {
            if (info.isEncoder) continue
            if (!info.supportedTypes.any { it.equals(mime, ignoreCase = true) }) continue
            val isHw = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                info.isHardwareAccelerated
            } else {
                val lower = info.name.lowercase()
                !lower.startsWith("omx.google.") && !lower.startsWith("c2.android.")
            }
            if (!isHw) continue
            val caps = try {
                info.getCapabilitiesForType(mime)
            } catch (_: Exception) {
                continue
            }
            val videoCaps = caps.videoCapabilities ?: continue
            val lowLatency = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R &&
                caps.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)
            val adaptive = caps.isFeatureSupported(
                MediaCodecInfo.CodecCapabilities.FEATURE_AdaptivePlayback
            )
            val candidate = SelectedHwDecoder(
                name = info.name,
                supportsLowLatency = lowLatency,
                supportsAdaptivePlayback = adaptive,
                maxWidth = videoCaps.supportedWidths.upper,
                maxHeight = videoCaps.supportedHeights.upper
            )
            if (best == null || (candidate.supportsLowLatency && !best.supportsLowLatency)) {
                best = candidate
            }
        }
        return best
    }
}

class LumeVideoTextureManager(
    private val textureRegistry: TextureRegistry,
    binaryMessenger: BinaryMessenger
) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(binaryMessenger, "com.orbilume.lumedesk/video_texture")
    private val nextHandle = AtomicLong(1L)
    private val surfaces = ConcurrentHashMap<Long, LumeAndroidVideoSurface>()

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "createTexture" -> {
                try {
                    val producer = textureRegistry.createSurfaceProducer()
                    var handle = nextHandle.getAndIncrement()
                    if (handle == 0L) handle = nextHandle.getAndIncrement()
                    val surface = LumeAndroidVideoSurface(handle, producer)
                    surfaces[handle] = surface
                    result.success(
                        mapOf(
                            "textureId" to surface.textureId,
                            "handle" to handle
                        )
                    )
                } catch (e: Exception) {
                    result.error("create_texture_failed", e.message, null)
                }
            }
            "disposeTexture" -> {
                val handle = (call.argument<Number>("handle"))?.toLong() ?: 0L
                if (handle != 0L) {
                    surfaces.remove(handle)?.dispose()
                }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    // Invoked from Rust via JNI (`libs/scrap/src/android/ffi.rs`)
    fun decodeFrame(handle: Long, codecType: Int, buffer: ByteBuffer): Long {
        val surface = surfaces[handle] ?: return -1L
        return surface.decodeFrame(codecType, buffer)
    }

    // Invoked from Rust via JNI (`libs/scrap/src/android/ffi.rs`)
    fun resetDecoder(handle: Long) {
        surfaces[handle]?.reset()
    }

    fun disposeAll() {
        channel.setMethodCallHandler(null)
        val values = surfaces.values.toList()
        surfaces.clear()
        for (surface in values) {
            surface.dispose()
        }
    }
}
