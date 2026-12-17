package com.anwar.nearo.display

import android.os.Build
import android.os.Handler
import android.os.Looper
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaCodecList
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.view.Surface
import java.io.BufferedInputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.io.EOFException
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketException
import java.net.SocketTimeoutException
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLException
import javax.net.ssl.SSLHandshakeException
import javax.net.ssl.SSLSocket
import javax.net.ssl.X509TrustManager

internal data class DisplayOffer(val host: String, val port: Int, val fingerprint: String, val token: String) {
    fun isValid(): Boolean = host.isNotBlank() && port in 1..65535 &&
        fingerprint.replace(":", "").matches(Regex("[0-9a-fA-F]{64}")) &&
        token.matches(Regex("[0-9a-f]{64}"))
}

internal class DisplayClient(
    private val offer: DisplayOffer,
    private val surface: Surface,
    private val onSize: (Int, Int) -> Unit,
    private val onFrame: () -> Unit,
    private val onDisconnect: (String, Boolean) -> Unit
) {
    private val closed = AtomicBoolean()
    private val touchExecutor = ThreadPoolExecutor(1, 1, 0, TimeUnit.SECONDS, ArrayBlockingQueue(16))
    @Volatile private var socket: Socket? = null
    @Volatile private var output: DataOutputStream? = null

    private val videoReady = AtomicBoolean()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val coalescedFrames = AtomicInteger()
    private var presentations = 0
    private var lastPresentation = 0L
    private var longestGap = 0L
    private var reportStart = 0L

    // Read and update presentation timings on the same handler as MediaCodec callbacks.
    private val report = object : Runnable {
        override fun run() {
            if (closed.get()) return
            val now = System.nanoTime()
            val fpsMillis = (presentations * 1_000_000_000_000L / (now - reportStart).coerceAtLeast(1)).coerceIn(0L, 120_000L)
            val gap = (longestGap / 1_000_000).coerceAtMost(65535).toInt()
            val drops = coalescedFrames.getAndSet(0).coerceAtMost(65535)
            presentations = 0
            longestGap = 0
            reportStart = now
            val out = output
            if (out != null) {
                try {
                    touchExecutor.execute {
                        try {
                            out.writeInt(10)
                            out.writeByte(4)
                            out.writeInt(fpsMillis.toInt())
                            out.writeShort(gap)
                            out.writeShort(drops)
                            out.writeByte(0)
                            out.flush()
                        } catch (_: IOException) {
                            runCatching { socket?.close() }
                        }
                    }
                } catch (_: java.util.concurrent.RejectedExecutionException) {
                    // Reports can be skipped when touch traffic fills the queue.
                }
            }
            mainHandler.postDelayed(this, 1000)
        }
    }

    fun start() {
        Thread {
            var decoder: Decoder? = null
            val outputFailure = AtomicReference<Exception>()
            var failure = "The display disconnected."
            var mayReconnect = false
            try {
                require(offer.isValid())
                val raw = Socket()
                socket = raw
                if (closed.get()) return@Thread
                raw.tcpNoDelay = true
                raw.soTimeout = 8000
                raw.connect(InetSocketAddress(offer.host, offer.port), 5000)
                val tls = pinnedContext().socketFactory.createSocket(raw, offer.host, offer.port, true) as SSLSocket
                tls.use { stream ->
                    if (Build.VERSION.SDK_INT >= 29) {
                        val parameters = stream.sslParameters
                        val codecs = MediaCodecList(MediaCodecList.REGULAR_CODECS)
                        val hasHevc = codecs.codecInfos.any { codec ->
                            !codec.isEncoder && codec.supportedTypes.any { it.equals(MediaFormat.MIMETYPE_VIDEO_HEVC, ignoreCase = true) }
                        }
                        parameters.applicationProtocols = if (hasHevc) {
                            arrayOf("nearo-display-hevc/2", "nearo-display-resize/2", "nearo-display-hevc/1", "nearo-display-resize/1")
                        } else {
                            arrayOf("nearo-display-resize/2", "nearo-display-resize/1")
                        }
                        stream.sslParameters = parameters
                    }
                    stream.startHandshake()
                    val protocolName = if (Build.VERSION.SDK_INT >= 29) stream.applicationProtocol.orEmpty() else ""
                    val supportsReports = protocolName == "nearo-display-hevc/2" || protocolName == "nearo-display-resize/2"
                    val mimeType = if (protocolName == "nearo-display-hevc/1" || protocolName == "nearo-display-hevc/2") {
                        MediaFormat.MIMETYPE_VIDEO_HEVC
                    } else {
                        MediaFormat.MIMETYPE_VIDEO_AVC
                    }
                    val out = DataOutputStream(stream.outputStream)
                    out.write(offer.token.toByteArray(Charsets.US_ASCII))
                    out.flush()
                    val input = DataInputStream(BufferedInputStream(stream.inputStream, 128 * 1024))
                    fun openDecoder(): Decoder {
                        val width = input.readInt()
                        val height = input.readInt()
                        if (width !in 1..4096 || height !in 1..4096) throw IOException("Invalid display size.")
                        onSize(width, height)
                        return Decoder(width, height, mimeType, supportsReports) { error ->
                            outputFailure.set(error)
                            try { raw.close() } catch (_: IOException) {}
                        }
                    }
                    decoder = openDecoder()
                    output = out
                    stream.soTimeout = if (supportsReports) 5500 else 0
                    if (supportsReports) {
                        mainHandler.post {
                            if (!closed.get()) {
                                reportStart = System.nanoTime()
                                mainHandler.postDelayed(report, 1000)
                            }
                        }
                    }
                    var audioTrack: AudioTrack? = null

                    try {
                    while (!closed.get()) {
                        val length = input.readInt()
                        if (length !in 1..(8 * 1024 * 1024)) throw IOException("Invalid display packet length.")
                        when (input.readUnsignedByte()) {
                            1 -> {
                                if (length < 10) throw IOException("Invalid video frame.")
                                val timestamp = input.readLong()
                                val frame = ByteArray(length - 9)
                                input.readFully(frame)
                                decoder?.submit(frame, timestamp)
                            }
                            2 -> {
                                val pcm = ByteArray(length - 1)
                                input.readFully(pcm)
                                val track = audioTrack ?: AudioTrack.Builder()
                                    .setAudioAttributes(
                                        AudioAttributes.Builder()
                                            .setUsage(AudioAttributes.USAGE_MEDIA)
                                            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                                            .build()
                                    )
                                    .setAudioFormat(
                                        AudioFormat.Builder()
                                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                                            .setSampleRate(48_000)
                                            .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
                                            .build()
                                    )
                                    .setBufferSizeInBytes(
                                        maxOf(
                                            AudioTrack.getMinBufferSize(
                                                48_000,
                                                AudioFormat.CHANNEL_OUT_STEREO,
                                                AudioFormat.ENCODING_PCM_16BIT
                                            ) * 2,
                                            pcm.size
                                        )
                                    )
                                    .setTransferMode(AudioTrack.MODE_STREAM)
                                    .build()
                                    .also {
                                        it.play()
                                        audioTrack = it
                                    }
                                track.write(pcm, 0, pcm.size, AudioTrack.WRITE_NON_BLOCKING)
                            }
                            3 -> {
                                if (length != 9) throw IOException("Invalid display configuration.")
                                decoder?.close()
                                videoReady.set(false)
                                decoder = null
                                decoder = openDecoder()
                            }
                            5 -> {
                                if (!supportsReports || length != 1) throw IOException("Invalid stop message.")
                                failure = "The Mac ended the display session."
                                break
                            }
                            6 -> if (!supportsReports || length != 1) throw IOException("Invalid heartbeat.")
                            else -> throw IOException("Unsupported display packet.")
                        }
                    }
                    } finally {
                        try { audioTrack?.stop() } catch (_: Exception) {}
                        try { audioTrack?.release() } catch (_: Exception) {}
                    }
                }
            } catch (error: Exception) {
                val cause = outputFailure.get() ?: error
                failure = cause.localizedMessage ?: failure
                mayReconnect = cause is EOFException || cause is SocketTimeoutException || cause is SocketException ||
                    (cause is SSLException && cause !is SSLHandshakeException)
            } finally {
                decoder?.close()
                val notify = !closed.get()
                stop()
                if (notify) onDisconnect(failure, mayReconnect)
            }
        }.start()
    }

    private inner class Decoder(width: Int, height: Int, mimeType: String, supportsReports: Boolean, onError: (Exception) -> Unit) {
        private val done = AtomicBoolean()
        private val presentedFrame = AtomicBoolean()
        private val codec: MediaCodec
        private val drainThread: Thread

        init {
            val format = MediaFormat.createVideoFormat(mimeType, width, height)
            val name = MediaCodecList(MediaCodecList.REGULAR_CODECS).findDecoderForFormat(format)
                ?: throw IOException("This device cannot decode ${width} × ${height}. Choose a lower resolution on your Mac.")
            codec = MediaCodec.createByCodecName(name)
            try {
                if (Build.VERSION.SDK_INT >= 30 &&
                    codec.codecInfo.getCapabilitiesForType(mimeType)
                        .isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)) {
                    format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
                }
                codec.configure(format, surface, null, 0)
                codec.setOnFrameRenderedListener({ _, _, nanoTime ->
                    if (!closed.get() && !done.get()) {
                        if (supportsReports) {
                            presentations += 1
                            if (lastPresentation != 0L && nanoTime > lastPresentation &&
                                nanoTime - lastPresentation < 1_000_000_000) {
                                longestGap = maxOf(longestGap, nanoTime - lastPresentation)
                            }
                            lastPresentation = nanoTime
                        }
                        // Do not reveal the surface until this decoder has
                        // actually rendered a frame from the new connection.
                        if (presentedFrame.compareAndSet(false, true)) {
                            videoReady.set(true)
                            onFrame()
                        }
                    }
                }, mainHandler)
                codec.start()
            } catch (error: Exception) {
                try { codec.release() } catch (_: Exception) {}
                throw error
            }

            // Drain independently of network reads so a static desktop still renders.
            drainThread = Thread({
                val info = MediaCodec.BufferInfo()
                val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(8)
                try {
                    while (!closed.get() && !done.get()) {
                        drain(codec, info, 10_000)
                        if (!presentedFrame.get() && System.nanoTime() >= deadline) {
                            throw IOException("The Mac did not send a decodable video frame.")
                        }
                    }
                } catch (error: Exception) {
                    if (done.compareAndSet(false, true) && !closed.get()) onError(error)
                }
            }, "Interlay video output").apply { start() }
        }

        fun submit(frame: ByteArray, timestamp: Long) {
            var index = codec.dequeueInputBuffer(10_000)
            while (index < 0 && !closed.get() && !done.get()) {
                index = codec.dequeueInputBuffer(10_000)
            }
            if (closed.get()) return
            if (done.get()) throw IOException("The display decoder stopped.")
            val buffer = codec.getInputBuffer(index) ?: throw IOException("No video buffer.")
            if (buffer.remaining() < frame.size) throw IOException("Video frame is too large.")
            buffer.put(frame)
            codec.queueInputBuffer(index, 0, frame.size, timestamp, 0)
        }

        fun close() {
            done.set(true)
            drainThread.join()
            try { codec.stop() } catch (_: Exception) {}
            try { codec.release() } catch (_: Exception) {}
        }
    }

    private fun drain(codec: MediaCodec, info: MediaCodec.BufferInfo, waitMicros: Long) {
        var latest = -1
        var index = codec.dequeueOutputBuffer(info, waitMicros)
        while (index >= 0 || index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
            if (index >= 0) {
                // Present the newest available frame instead of displaying bursts of stale frames.
                if (latest >= 0) {
                    codec.releaseOutputBuffer(latest, false)
                    coalescedFrames.incrementAndGet()
                }
                latest = index
            }
            index = codec.dequeueOutputBuffer(info, 0)
        }
        if (latest >= 0) codec.releaseOutputBuffer(latest, true)
    }

    fun sendTouch(action: Int, x: Float, y: Float) {
        if (!videoReady.get()) return
        val out = output ?: return
        val send = Runnable {
            try {
                out.writeInt(10)
                out.writeByte(2)
                out.writeByte(action)
                out.writeFloat(x)
                out.writeFloat(y)
                out.flush()
            } catch (_: IOException) {
                runCatching { socket?.close() }
            }
        }
        try {
            touchExecutor.execute(send)
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            // A saturated queue may drop motion, but should never leave a drag pressed.
            if (action != 1) runCatching { socket?.close() }
        }
    }

    fun disconnect() {
        val out = output ?: return stop()
        try {
            touchExecutor.execute {
                try {
                    out.writeInt(10)
                    out.writeByte(3)
                    out.write(ByteArray(9))
                    out.flush()
                } catch (_: IOException) {
                } finally {
                    stop()
                }
            }
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            stop()
        }
    }

    fun stop() {
        closed.set(true)
        mainHandler.removeCallbacks(report)
        output = null
        touchExecutor.shutdownNow()
        runCatching { socket?.close() }
    }

    private fun pinnedContext(): SSLContext = SSLContext.getInstance("TLS").apply {
        val expected = offer.fingerprint.replace(":", "").chunked(2).map { it.toInt(16).toByte() }.toByteArray()
        init(null, arrayOf<X509TrustManager>(object : X509TrustManager {
            override fun getAcceptedIssuers() = emptyArray<X509Certificate>()
            override fun checkClientTrusted(chain: Array<X509Certificate>, authType: String) {
                throw CertificateException("Unexpected client certificate.")
            }

            override fun checkServerTrusted(chain: Array<X509Certificate>, authType: String) {
                val leaf = chain.firstOrNull() ?: throw CertificateException("Missing Mac certificate.")
                leaf.checkValidity()
                val actual = MessageDigest.getInstance("SHA-256").digest(leaf.encoded)
                if (!MessageDigest.isEqual(actual, expected)) throw CertificateException("The Mac certificate changed.")
            }
        }), null)
    }
}
