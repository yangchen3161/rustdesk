package com.carriez.flutter_hbb

import java.nio.ByteBuffer
import java.util.Timer
import java.util.TimerTask

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.os.Parcel
import android.os.SystemClock
import android.util.Log
import androidx.annotation.Keep

import hbb.MessageOuterClass.ClipboardFormat
import hbb.MessageOuterClass.Clipboard
import hbb.MessageOuterClass.MultiClipboards

import ffi.FFI

class RdClipboardManager(private val clipboardManager: ClipboardManager) {
    companion object {
        private const val MAX_CLIPBOARD_PARCEL_BYTES = 800 * 1024
        private const val RECENT_CLIENT_SEND_WINDOW_MS = 420L
    }

    private val logTag = "RdClipboardManager"
    private val supportedMimeTypes = arrayOf(
        ClipDescription.MIMETYPE_TEXT_PLAIN,
        ClipDescription.MIMETYPE_TEXT_HTML
    )

    // 1. Avoid listening to the same clipboard data updated by `rustUpdateClipboard`.
    // 2. Avoid sending the clipboard data before enabling client clipboard.
    //    1) Disable clipboard
    //    2) Copy text "a"
    //    3) Enable clipboard
    //    4) Switch to another app
    //    5) Switch back to the app
    //    6) "a" should not be sent to the client, because it's copied before enabling clipboard
    //
    // It's okay to that `rustEnableClientClipboard(false)` is called after `rustUpdateClipboard`,
    // though the `lastUpdatedClipData` will be set to null once.
    private val stateLock = Any()
    private var lastUpdatedClipData: ClipData? = null
    private var lastClientSendElapsedRealtimeMs: Long = 0L
    private var isClientEnabled = false
    private var _isCaptureStarted = false;

    val isCaptureStarted: Boolean
        get() = _isCaptureStarted

    fun checkPrimaryClip(isClient: Boolean, force: Boolean = false): String {
        val clipData = try {
            clipboardManager.primaryClip
        } catch (e: Exception) {
            Log.e(logTag, "Failed to read primary clip", e)
            return "error"
        }
        if (clipData != null && clipData.itemCount > 0) {
            // Only handle the first item in the clipboard for now.
            val clip = clipData.getItemAt(0)
            // Ignore the `isClipboardDataEqual()` check if it's a host operation or an explicit
            // first-connect/reconnect sync.
            if (isClient && !force) {
                val (prevClip, prevSentMs) = synchronized(stateLock) {
                    Pair(lastUpdatedClipData, lastClientSendElapsedRealtimeMs)
                }
                if (prevClip != null && isClipboardDataEqual(clipData, prevClip)) {
                    val elapsed = SystemClock.elapsedRealtime() - prevSentMs
                    if (prevSentMs > 0L && elapsed in 0 until RECENT_CLIENT_SEND_WINDOW_MS) {
                        val remainingMs = RECENT_CLIENT_SEND_WINDOW_MS - elapsed
                        Log.d(logTag, "Clipboard data was just sent ${elapsed}ms ago")
                        return "sent_recently:$remainingMs"
                    }
                    Log.d(logTag, "Clipboard data is the same as last update, ignore")
                    return "unchanged"
                }
            }
            var text: CharSequence? = null
            var html: String? = null
            try {
                if (isSupportedMimeType(ClipDescription.MIMETYPE_TEXT_PLAIN)) {
                    text = clip?.text
                }
                if (isSupportedMimeType(ClipDescription.MIMETYPE_TEXT_HTML)) {
                    text = clip?.text
                    html = clip?.htmlText
                }
            } catch (e: Exception) {
                Log.e(logTag, "Failed to extract text from clipboard item", e)
                return "error"
            }
            var count = 0
            val clips = MultiClipboards.newBuilder()
            if (text != null) {
                val content = com.google.protobuf.ByteString.copyFromUtf8(text.toString())
                clips.addClipboards(Clipboard.newBuilder().setFormat(ClipboardFormat.Text).setContent(content).build())
                count++
            }
            if (html != null) {
                val content = com.google.protobuf.ByteString.copyFromUtf8(html)
                clips.addClipboards(Clipboard.newBuilder().setFormat(ClipboardFormat.Html).setContent(content).build())
                count++
            }
            if (count > 0) {
                val clipsBytes = clips.build().toByteArray()
                if (clipsBytes.size > MAX_CLIPBOARD_PARCEL_BYTES) {
                    Log.w(logTag, "Local clipboard payload exceeds limit (${clipsBytes.size} bytes), skip")
                    synchronized(stateLock) {
                        lastUpdatedClipData = clipData
                        if (isClient) {
                            lastClientSendElapsedRealtimeMs = 0L
                        }
                    }
                    return "empty"
                }
                val isClientFlag = if (isClient) 1 else 0
                val clipsBuf = ByteBuffer.allocateDirect(clipsBytes.size + 1).apply {
                    put(isClientFlag.toByte())
                    put(clipsBytes)
                }
                clipsBuf.flip()
                try {
                    Log.d(logTag, "${if (isClient) "client" else "host"}, send clipboard data to the remote")
                    FFI.onClipboardUpdate(clipsBuf)
                } catch (e: Exception) {
                    Log.e(logTag, "Failed to dispatch clipboard update to Rust", e)
                    return "error"
                }
                synchronized(stateLock) {
                    lastUpdatedClipData = clipData
                    if (isClient) {
                        lastClientSendElapsedRealtimeMs = SystemClock.elapsedRealtime()
                    }
                }
                return "sent"
            }
        }
        return "empty"
    }

    private fun isSupportedMimeType(mimeType: String): Boolean {
        return supportedMimeTypes.contains(mimeType)
    }

    private fun isClipboardDataEqual(left: ClipData, right: ClipData): Boolean {
        if (left.itemCount != right.itemCount) {
            return false
        }
        if (left.itemCount == 0) {
            return true
        }
        // Match checkPrimaryClip, which serializes item 0's plain text and HTML text.
        // Comparing item 0 directly avoids mis-indexing ClipDescription MIME types
        // (which are a deduplicated set, not 1:1 with ClipData items) and compares
        // normalized String text rather than CharSequence/Spannable identity.
        val leftItem = left.getItemAt(0)
        val rightItem = right.getItemAt(0)
        return leftItem.text?.toString() == rightItem.text?.toString() &&
            leftItem.htmlText == rightItem.htmlText
    }

    fun setCaptureStarted(started: Boolean) {
        _isCaptureStarted = started
    }

    @Keep
    fun rustEnableClientClipboard(enable: Boolean) {
        Log.d(logTag, "rustEnableClientClipboard: enable: $enable")
        synchronized(stateLock) {
            val changed = isClientEnabled != enable
            isClientEnabled = enable
            if (changed || !enable) {
                lastUpdatedClipData = null
                lastClientSendElapsedRealtimeMs = 0L
            }
        }
    }

    fun syncClipboard(isClient: Boolean, force: Boolean = false): String {
        val enabled = synchronized(stateLock) { isClientEnabled }
        Log.d(logTag, "syncClipboard: isClient: $isClient, force: $force, isClientEnabled: $enabled")
        if (isClient && !enabled) {
            return "disabled"
        }
        return checkPrimaryClip(isClient, force)
    }

    @Keep
    fun rustUpdateClipboard(clips: ByteArray) {
        val clips = MultiClipboards.parseFrom(clips)
        var mimeTypes = mutableListOf<String>()
        var text: String? = null
        var html: String? = null
        for (clip in clips.getClipboardsList()) {
            when (clip.format) {
                    ClipboardFormat.Text -> {
                        mimeTypes.add(ClipDescription.MIMETYPE_TEXT_PLAIN)
                    text = String(clip.content.toByteArray(), Charsets.UTF_8)
                }
                ClipboardFormat.Html -> {
                    mimeTypes.add(ClipDescription.MIMETYPE_TEXT_HTML)
                    html = String(clip.content.toByteArray(), Charsets.UTF_8)
                }
                ClipboardFormat.ImageRgba -> {
                }
                ClipboardFormat.ImagePng -> {
                }
                else -> {
                    Log.e(logTag, "Unsupported clipboard format: ${clip.format}")
                }
            }
        }

        val clipDescription = ClipDescription("clipboard", mimeTypes.toTypedArray())
        var item: ClipData.Item? = null
        if (text == null) {
            Log.e(logTag, "No text content in clipboard")
            return
        } else {
            if (html == null) {
                item = ClipData.Item(text)
            } else {
                item = ClipData.Item(text, html)
            }
        }
        if (item == null) {
            Log.e(logTag, "No item in clipboard")
            return
        }
        val clipData = ClipData(clipDescription, item)
        val parcel = Parcel.obtain()
        val isTooLarge = try {
            clipData.writeToParcel(parcel, 0)
            parcel.dataSize() > MAX_CLIPBOARD_PARCEL_BYTES
        } finally {
            parcel.recycle()
        }
        if (isTooLarge) {
            Log.w(logTag, "Remote clipboard text is too large for Android clipboard")
            return
        }

        try {
            clipboardManager.setPrimaryClip(clipData)
            synchronized(stateLock) {
                lastUpdatedClipData = clipData
                lastClientSendElapsedRealtimeMs = 0L
            }
        } catch (e: Exception) {
            Log.e(logTag, "Failed to set primary clip", e)
        }
    }
}
