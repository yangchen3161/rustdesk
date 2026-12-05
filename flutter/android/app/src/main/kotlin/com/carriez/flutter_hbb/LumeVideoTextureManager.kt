package com.carriez.flutter_hbb

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import android.view.Surface
import ffi.FFI
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.nio.ByteBuffer
import java.util.ArrayDeque
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong

private const val LUME_DECODE_ERROR = -1
private const val LUME_DECODE_NEED_MORE = 0
private const val LUME_DECODE_RENDERED = 1
private const val LUME_DECODE_NEED_KEYFRAME = 2

private const val LUME_CODEC_H264 = 1
private const val LUME_CODEC_H265 = 2

// Async event types pushed back to Rust via FFI.onAndroidVideoEvent
private const val LUME_EVENT_FRAME_RENDERED = 1
private const val LUME_EVENT_NEED_KEYFRAME = 2

private const val MAX_PENDING_PACKETS = 8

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

private data class PendingEncodedPacket(
    val data: ByteArray,
    val isIdr: Boolean,
    val enqueueTimeNs: Long = System.nanoTime()
)

private class LumeAndroidVideoSurface(
    val handle: Long,
    private val producer: TextureRegistry.SurfaceProducer
) {
    private val logTag = "LumeVideoSurface"
    private val lock = Object()

    private val callbackThread = HandlerThread("LumeMediaCodec-$handle").apply { start() }
    private val callbackHandler = Handler(callbackThread.looper)

    private var disposed = false
    private var surfaceReady = true
    private var activeCodecType = 0
    private var codec: MediaCodec? = null
    private var codecGeneration = 0L
    private var boundSurface: Surface? = null
    private var activeVps: ByteArray? = null
    private var activeSps: ByteArray? = null
    private var activePps: ByteArray? = null
    private var needsKeyframe = true
    private var hasRenderedFrame = false
    private var asyncErrorOccurred = false
    private var outputWidth = 0
    private var outputHeight = 0
    private var producerWidth = 0
    private var producerHeight = 0
    private var presentationTimeUs = 0L
    private var renderedSeq = 0L
    private var firstFrameNudgeCount = 0
    private var waitingForSyncFirstFrame = false

    private val availableInputIndices = ArrayDeque<Int>(16)
    private val pendingPackets = ArrayDeque<PendingEncodedPacket>(MAX_PENDING_PACKETS + 2)
    private val inflightEnqueueNs = HashMap<Long, Long>(16)

    val textureId: Long
        get() = producer.id()

    init {
        producer.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
            override fun onSurfaceCreated() {
                var shouldNudgeKeyframe = false
                synchronized(lock) {
                    if (disposed) return
                    surfaceReady = true
                    if (codec == null) {
                        needsKeyframe = true
                        hasRenderedFrame = false
                        shouldNudgeKeyframe = true
                    } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        try {
                            val newSurface = producer.surface
                            if (newSurface.isValid && newSurface !== boundSurface) {
                                codec?.setOutputSurface(newSurface)
                                boundSurface = newSurface
                                shouldNudgeKeyframe = true
                            }
                        } catch (e: Exception) {
                            Log.w(logTag, "setOutputSurface on resume failed: ${e.message}")
                            releaseCodecLocked()
                            needsKeyframe = true
                            hasRenderedFrame = false
                            shouldNudgeKeyframe = true
                        }
                    }
                }
                if (shouldNudgeKeyframe) {
                    dispatchAsyncEvent(LUME_EVENT_NEED_KEYFRAME, 0, 0)
                }
            }

            override fun onSurfaceDestroyed() {
                synchronized(lock) {
                    surfaceReady = false
                    releaseCodecLocked()
                    needsKeyframe = true
                    hasRenderedFrame = false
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
            hasRenderedFrame = false
            asyncErrorOccurred = false
            firstFrameNudgeCount = 0
        }
    }

    fun dispose() {
        synchronized(lock) {
            if (disposed) return
            disposed = true
            surfaceReady = false
            releaseCodecLocked()
            lock.notifyAll()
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
        callbackHandler.removeCallbacksAndMessages(null)
        callbackThread.quitSafely()
    }

    fun decodeFrame(codecType: Int, hintWidth: Int, hintHeight: Int, directBuffer: ByteBuffer): Long {
        val length = directBuffer.remaining()
        if (length <= 0) {
            return packDecodeResult(LUME_DECODE_NEED_MORE, 0, 0)
        }
        val packetBytes = ByteArray(length)
        directBuffer.get(packetBytes)

        synchronized(lock) {
            if (disposed) {
                return -1L
            }
            if (asyncErrorOccurred) {
                asyncErrorOccurred = false
                releaseCodecLocked()
                needsKeyframe = true
                hasRenderedFrame = false
                return -1L
            }
            if (!surfaceReady) {
                return packDecodeResult(LUME_DECODE_NEED_KEYFRAME, 0, 0)
            }

            if (activeCodecType != codecType) {
                releaseCodecLocked()
                activeVps = null
                activeSps = null
                activePps = null
                activeCodecType = codecType
                needsKeyframe = true
                hasRenderedFrame = false
                firstFrameNudgeCount = 0
            }

            val nalRanges = parseAnnexBNalRanges(packetBytes, length)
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
                val firstByte = packetBytes[start].toInt() and 0xFF
                if (codecType == LUME_CODEC_H264) {
                    when (firstByte and 0x1F) {
                        7 -> newSps = packetBytes.copyOfRange(start, end)
                        8 -> newPps = packetBytes.copyOfRange(start, end)
                        5 -> {
                            hasIdr = true
                            hasVclSlice = true
                        }
                        in 1..4 -> hasVclSlice = true
                    }
                } else if (codecType == LUME_CODEC_H265) {
                    when ((firstByte shr 1) and 0x3F) {
                        32 -> newVps = packetBytes.copyOfRange(start, end)
                        33 -> newSps = packetBytes.copyOfRange(start, end)
                        34 -> newPps = packetBytes.copyOfRange(start, end)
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
                    val targetW = when {
                        hintWidth > 0 -> hintWidth
                        outputWidth > 0 -> outputWidth
                        else -> 1920
                    }
                    val targetH = when {
                        hintHeight > 0 -> hintHeight
                        outputHeight > 0 -> outputHeight
                        else -> 1080
                    }
                    if (!configureCodecLocked(codecType, targetW, targetH)) {
                        return -1L
                    }
                    needsKeyframe = true
                    hasRenderedFrame = false
                    firstFrameNudgeCount = 0
                }
            }

            if (!hasVclSlice) {
                return packDecodeResult(LUME_DECODE_NEED_MORE, 0, 0)
            }

            if (codec == null) {
                return packDecodeResult(LUME_DECODE_NEED_KEYFRAME, 0, 0)
            }
            if (needsKeyframe && !hasIdr) {
                return packDecodeResult(LUME_DECODE_NEED_KEYFRAME, 0, 0)
            }

            if (hasIdr) {
                needsKeyframe = false
                if (pendingPackets.size >= 2) {
                    // Fresh keyframe supersedes any backed-up older frames.
                    pendingPackets.clear()
                }
            } else if (pendingPackets.size >= MAX_PENDING_PACKETS) {
                // Keep queue bounded for low latency; request a fresh IDR.
                pendingPackets.clear()
                needsKeyframe = true
                return packDecodeResult(LUME_DECODE_NEED_KEYFRAME, 0, 0)
            }

            val seqBefore = renderedSeq
            pendingPackets.addLast(PendingEncodedPacket(packetBytes, hasIdr, System.nanoTime()))
            try {
                pumpInputsLocked()
            } catch (e: Exception) {
                Log.w(logTag, "Async MediaCodec queueInput exception: ${e.message}")
                releaseCodecLocked()
                needsKeyframe = true
                hasRenderedFrame = false
                return -1L
            }

            if (!hasRenderedFrame && hasIdr) {
                scheduleFirstFrameNudgeLocked(codecGeneration)
            }

            // On cold start (before first rendered frame), briefly wait up to 25ms on the
            // async callback condvar so fast decoders return RENDERED immediately on the
            // very same call. If the decoder takes longer (e.g. 50-300ms), we return
            // NEED_MORE without blocking Rust; onOutputBufferAvailable will push the frame
            // to the Surface and notify Rust/Flutter the exact millisecond it completes.
            if (!hasRenderedFrame) {
                waitingForSyncFirstFrame = true
                val waitDeadlineMs = System.currentTimeMillis() + 25L
                while (!disposed && !asyncErrorOccurred && renderedSeq == seqBefore) {
                    val remaining = waitDeadlineMs - System.currentTimeMillis()
                    if (remaining <= 0L) break
                    try {
                        lock.wait(remaining)
                    } catch (_: InterruptedException) {
                        break
                    }
                }
                waitingForSyncFirstFrame = false
            }

            if (asyncErrorOccurred) {
                asyncErrorOccurred = false
                releaseCodecLocked()
                needsKeyframe = true
                hasRenderedFrame = false
                return -1L
            }

            if (renderedSeq > seqBefore) {
                return packDecodeResult(
                    LUME_DECODE_RENDERED,
                    outputWidth.coerceAtLeast(1),
                    outputHeight.coerceAtLeast(1)
                )
            }
            return packDecodeResult(LUME_DECODE_NEED_MORE, 0, 0)
        }
    }

    private fun scheduleFirstFrameNudgeLocked(expectedGen: Long) {
        if (firstFrameNudgeCount >= 2) return
        val delayMs = if (firstFrameNudgeCount == 0) 350L else 900L
        firstFrameNudgeCount += 1
        callbackHandler.postDelayed({
            var shouldNudge = false
            synchronized(lock) {
                if (!disposed &&
                    surfaceReady &&
                    codec != null &&
                    codecGeneration == expectedGen &&
                    !hasRenderedFrame
                ) {
                    shouldNudge = true
                }
            }
            if (shouldNudge) {
                Log.i(logTag, "No HW output yet for static first frame (gen=$expectedGen); requesting keyframe nudge")
                dispatchAsyncEvent(LUME_EVENT_NEED_KEYFRAME, 0, 0)
            }
        }, delayMs)
    }

    private fun pumpInputsLocked() {
        val activeCodec = codec ?: return
        while (availableInputIndices.isNotEmpty() && pendingPackets.isNotEmpty()) {
            val inputIndex = availableInputIndices.removeFirst()
            val pkt = pendingPackets.removeFirst()
            val inputBuffer = activeCodec.getInputBuffer(inputIndex)
            if (inputBuffer == null) {
                continue
            }
            inputBuffer.clear()
            if (inputBuffer.remaining() < pkt.data.size) {
                throw IllegalStateException(
                    "Packet (${pkt.data.size}) exceeds MediaCodec input buffer (${inputBuffer.remaining()})"
                )
            }
            inputBuffer.put(pkt.data)
            presentationTimeUs += 16_666L
            if (inflightEnqueueNs.size >= 64) {
                inflightEnqueueNs.clear()
            }
            inflightEnqueueNs[presentationTimeUs] = pkt.enqueueTimeNs
            val flags = if (pkt.isIdr) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
            activeCodec.queueInputBuffer(inputIndex, 0, pkt.data.size, presentationTimeUs, flags)
        }
    }

    private fun ensureProducerSizeLocked(w: Int, h: Int): Boolean {
        if (w <= 0 || h <= 0) return false
        if (w == producerWidth && h == producerHeight) return false
        producerWidth = w
        producerHeight = h
        try {
            producer.setSize(w, h)
            return true
        } catch (e: Exception) {
            Log.w(logTag, "SurfaceProducer.setSize($w, $h) failed: ${e.message}")
            return false
        }
    }

    private fun applyOutputFormatLocked(activeCodec: MediaCodec, format: MediaFormat) {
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
        if (w > 0 && h > 0) {
            outputWidth = w
            outputHeight = h
            val sizeChanged = ensureProducerSizeLocked(w, h)
            if (sizeChanged && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                try {
                    val newSurface = producer.surface
                    if (newSurface.isValid && newSurface !== boundSurface) {
                        activeCodec.setOutputSurface(newSurface)
                        boundSurface = newSurface
                    }
                } catch (e: Exception) {
                    Log.w(logTag, "setOutputSurface after format change ($w x $h) failed: ${e.message}")
                }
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

    private fun configureCodecLocked(codecType: Int, targetW: Int, targetH: Int): Boolean {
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

        // Critical for Flutter 3.24+ Android Impeller (ImageReaderSurfaceProducer):
        // Set the real display resolution BEFORE acquiring `producer.surface` and
        // configuring MediaCodec so the underlying ImageReader is created at the
        // target size upfront instead of resizing/recreating mid-frame #0.
        outputWidth = targetW.coerceAtLeast(64)
        outputHeight = targetH.coerceAtLeast(64)
        ensureProducerSizeLocked(outputWidth, outputHeight)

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

        val nextGen = codecGeneration + 1L
        val formatWithExtras =
            buildMediaFormatLocked(codecType, mime, selected, includeLowLatency = true)
        if (tryStartAsyncCodecLocked(selected.name, formatWithExtras, surface, nextGen)) {
            Log.i(
                logTag,
                "Started async HW decoder ${selected.name} ($mime ${outputWidth}x${outputHeight}, lowLatency=${selected.supportsLowLatency})"
            )
            return true
        }
        val minimalFormat =
            buildMediaFormatLocked(codecType, mime, selected, includeLowLatency = false)
        if (tryStartAsyncCodecLocked(selected.name, minimalFormat, surface, nextGen)) {
            Log.i(
                logTag,
                "Started async HW decoder ${selected.name} ($mime ${outputWidth}x${outputHeight}, minimal format fallback)"
            )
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
        val format = MediaFormat.createVideoFormat(
            mime,
            outputWidth.coerceAtLeast(64),
            outputHeight.coerceAtLeast(64)
        )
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
                format.setInteger(MediaFormat.KEY_OPERATING_RATE, Short.MAX_VALUE.toInt())
            }
            if (selected.supportsAdaptivePlayback) {
                format.setInteger(MediaFormat.KEY_MAX_WIDTH, minOf(3840, selected.maxWidth))
                format.setInteger(MediaFormat.KEY_MAX_HEIGHT, minOf(2160, selected.maxHeight))
            }
            // Vendor zero-reorder / low-latency keys (safe: minimalFormat fallback catches any rejection).
            val lowerName = selected.name.lowercase()
            when {
                lowerName.contains("qti") || lowerName.contains("qcom") -> {
                    format.setInteger("vendor.qti-ext-dec-low-latency.enable", 1)
                    format.setInteger("vendor.qti-ext-dec-picture-order.enable", 1)
                }
                lowerName.contains("mtk") -> {
                    format.setInteger("vendor.low-latency.enable", 1)
                }
                lowerName.contains("hisi") -> {
                    format.setInteger(
                        "vendor.hisi-ext-low-latency-video-dec.video-scene-for-low-latency-req",
                        1
                    )
                }
                lowerName.contains("exynos") || lowerName.contains("sec.") -> {
                    format.setInteger("vendor.rtc-ext-dec-low-latency.enable", 1)
                }
            }
        }
        return format
    }

    private fun tryStartAsyncCodecLocked(
        decoderName: String,
        format: MediaFormat,
        surface: Surface,
        gen: Long
    ): Boolean {
        var instance: MediaCodec? = null
        return try {
            instance = MediaCodec.createByCodecName(decoderName)
            val cb = object : MediaCodec.Callback() {
                override fun onInputBufferAvailable(mc: MediaCodec, index: Int) {
                    synchronized(lock) {
                        if (disposed || codec !== mc || codecGeneration != gen) return
                        availableInputIndices.addLast(index)
                        try {
                            pumpInputsLocked()
                        } catch (e: Exception) {
                            Log.w(logTag, "pumpInputs in callback failed: ${e.message}")
                            asyncErrorOccurred = true
                            lock.notifyAll()
                        }
                    }
                }

                override fun onOutputBufferAvailable(
                    mc: MediaCodec,
                    index: Int,
                    info: MediaCodec.BufferInfo
                ) {
                    var decodeUs = -1
                    var shouldNotifyRust = false
                    synchronized(lock) {
                        if (disposed || codec !== mc || codecGeneration != gen) {
                            try {
                                mc.releaseOutputBuffer(index, false)
                            } catch (_: Exception) {
                            }
                            return
                        }
                        try {
                            val enqueueNs = inflightEnqueueNs.remove(info.presentationTimeUs)
                            if (enqueueNs != null) {
                                decodeUs = ((System.nanoTime() - enqueueNs) / 1000L)
                                    .coerceIn(0L, 10_000_000L)
                                    .toInt()
                            }
                            mc.releaseOutputBuffer(index, true)
                            hasRenderedFrame = true
                            renderedSeq += 1L
                            val handledBySyncCaller = waitingForSyncFirstFrame
                            if (handledBySyncCaller) {
                                waitingForSyncFirstFrame = false
                            }
                            shouldNotifyRust = !handledBySyncCaller
                            lock.notifyAll()
                        } catch (e: Exception) {
                            Log.w(logTag, "releaseOutputBuffer failed: ${e.message}")
                            asyncErrorOccurred = true
                            lock.notifyAll()
                        }
                    }
                    if (shouldNotifyRust) {
                        dispatchAsyncEvent(LUME_EVENT_FRAME_RENDERED, decodeUs, 0)
                    }
                }

                override fun onError(mc: MediaCodec, e: MediaCodec.CodecException) {
                    Log.w(logTag, "Async MediaCodec onError: ${e.diagnosticInfo}")
                    synchronized(lock) {
                        if (disposed || codec !== mc || codecGeneration != gen) return
                        asyncErrorOccurred = true
                        lock.notifyAll()
                    }
                }

                override fun onOutputFormatChanged(mc: MediaCodec, newFormat: MediaFormat) {
                    synchronized(lock) {
                        if (disposed || codec !== mc || codecGeneration != gen) return
                        applyOutputFormatLocked(mc, newFormat)
                    }
                }
            }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                instance.setCallback(cb, callbackHandler)
            } else {
                instance.setCallback(cb)
            }
            instance.configure(format, surface, null, 0)
            instance.start()
            codec = instance
            codecGeneration = gen
            boundSurface = surface
            availableInputIndices.clear()
            pendingPackets.clear()
            asyncErrorOccurred = false
            true
        } catch (e: Exception) {
            Log.w(logTag, "Failed to start async $decoderName: ${e.message}")
            try {
                instance?.release()
            } catch (_: Exception) {
            }
            false
        }
    }

    private fun releaseCodecLocked() {
        codecGeneration += 1L
        val c = codec
        codec = null
        boundSurface = null
        waitingForSyncFirstFrame = false
        availableInputIndices.clear()
        pendingPackets.clear()
        inflightEnqueueNs.clear()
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

    private fun dispatchAsyncEvent(eventType: Int, arg1: Int, arg2: Int) {
        try {
            FFI.onAndroidVideoEvent(handle, eventType, arg1, arg2)
        } catch (e: Throwable) {
            Log.w(logTag, "FFI.onAndroidVideoEvent($eventType) failed: ${e.message}")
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
    fun decodeFrame(
        handle: Long,
        codecType: Int,
        hintWidth: Int,
        hintHeight: Int,
        buffer: ByteBuffer
    ): Long {
        val surface = surfaces[handle] ?: return -1L
        return surface.decodeFrame(codecType, hintWidth, hintHeight, buffer)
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
