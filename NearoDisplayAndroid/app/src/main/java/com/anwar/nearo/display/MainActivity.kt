package com.anwar.nearo.display

import android.annotation.SuppressLint
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.view.Gravity
import android.view.MotionEvent
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.WindowManager
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.Switch
import android.widget.TextView
import androidx.appcompat.app.AppCompatActivity
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat

class MainActivity : AppCompatActivity(), SurfaceHolder.Callback {
    private lateinit var surface: SurfaceView
    private lateinit var status: TextView
    private lateinit var viewport: FrameLayout
    private lateinit var controls: LinearLayout
    private lateinit var connectionBackground: View
    private lateinit var reconnectButton: Button
    private lateinit var endButton: Button
    private lateinit var toggleControls: Button
    private var offer: DisplayOffer? = null
    private var receiver: DisplayClient? = null
    private var generation = 0
    private var width = 0
    private var height = 0
    private var touchEnabled = false
    private var dragging = false
    private var showedVideo = false
    private var videoVisible = false
    private var retryDeadline = 0L
    private lateinit var touchSwitch: Switch

    @SuppressLint("ClickableViewAccessibility", "UseSwitchCompatOrMaterialCode")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (intent.hasExtra("token") && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            setTurnScreenOn(true)
        }
        val root = FrameLayout(this).apply { setBackgroundColor(0xFF081929.toInt()) }
        viewport = FrameLayout(this).apply { addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> fitSurface() } }
        root.addView(viewport, FrameLayout.LayoutParams(-1, -1))
        surface = SurfaceView(this).apply {
            holder.addCallback(this@MainActivity)
            setOnTouchListener { view, event ->
                if (!videoVisible || !touchEnabled || receiver == null) return@setOnTouchListener false
                val action = when (event.actionMasked) {
                    MotionEvent.ACTION_DOWN -> { dragging = true; 0 }
                    MotionEvent.ACTION_MOVE -> if (dragging) 1 else return@setOnTouchListener false
                    MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                        if (!dragging) return@setOnTouchListener false
                        dragging = false
                        2
                    }
                    else -> return@setOnTouchListener true
                }
                receiver?.sendTouch(action,
                    (event.x / view.width.coerceAtLeast(1)).coerceIn(0f, 1f),
                    (event.y / view.height.coerceAtLeast(1)).coerceIn(0f, 1f))
                true
            }
        }
        viewport.addView(surface, FrameLayout.LayoutParams(-1, -1, Gravity.CENTER))

        // Keep the Surface available for a new decoder while fully covering
        // the last rendered frame outside an active stream.
        connectionBackground = View(this).apply {
            setBackgroundColor(0xFF081929.toInt())
            isClickable = true
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
        }
        root.addView(connectionBackground, FrameLayout.LayoutParams(-1, -1))

        controls = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            val unit = resources.displayMetrics.density
            val inset = (20 * unit).toInt()
            setPadding(inset, inset, inset, inset)
            background = android.graphics.drawable.GradientDrawable(
                android.graphics.drawable.GradientDrawable.Orientation.TL_BR,
                intArrayOf(0xFA16375A.toInt(), 0xFA0A3039.toInt())
            ).apply {
                cornerRadius = 24 * unit
                setStroke(unit.toInt().coerceAtLeast(1), 0x504BE1CA)
            }
            addView(TextView(context).apply {
                text = "Interlay Display"
                setTextColor(0xFF7CE9D4.toInt())
                textSize = 21f
                setTypeface(typeface, android.graphics.Typeface.BOLD)
                setPadding(0, 0, 0, inset / 2)
            })
        }
        status = TextView(this).apply { setTextColor(0xFFFFFFFF.toInt()); textSize = 16f }
        controls.addView(status)
        touchSwitch = Switch(this).apply {
            setTextColor(0xFFFFFFFF.toInt())
            text = "Touch control"
            setOnCheckedChangeListener { _, checked ->
                if (!checked && dragging) receiver?.sendTouch(2, 0f, 0f)
                dragging = false
                touchEnabled = checked
                offer?.let { getPreferences(MODE_PRIVATE).edit().putBoolean(touchKey(it), checked).apply() }
            }
        }
        controls.addView(touchSwitch)
        reconnectButton = Button(this).apply {
            backgroundTintList = android.content.res.ColorStateList.valueOf(0xFF72E2CD.toInt())
            setTextColor(0xFF08283A.toInt())
            text = "Reconnect"
            setOnClickListener {
                retryDeadline = 0
                connect()
            }
        }
        controls.addView(reconnectButton)
        endButton = Button(this).apply {
            backgroundTintList = android.content.res.ColorStateList.valueOf(0xFF234969.toInt())
            setTextColor(0xFFFFFFFF.toInt())
            text = "Close"
            setOnClickListener {
                if (videoVisible) {
                    val connection = receiver
                    receiver = null
                    setIntent(Intent(this@MainActivity, MainActivity::class.java))
                    acceptOffer(null)
                    connection?.disconnect()
                } else {
                    finish()
                }
            }
        }
        controls.addView(endButton)
        root.addView(controls, FrameLayout.LayoutParams(-2, -2, Gravity.CENTER))

        toggleControls = Button(this).apply {
            text = "Display controls"
            visibility = View.GONE
            setOnClickListener {
                controls.visibility = if (controls.visibility == View.VISIBLE) View.GONE else View.VISIBLE
            }
        }
        root.addView(toggleControls, FrameLayout.LayoutParams(-2, -2, Gravity.BOTTOM or Gravity.END))
        setContentView(root)
        WindowCompat.setDecorFitsSystemWindows(window, false)
        WindowInsetsControllerCompat(window, surface).apply {
            hide(WindowInsetsCompat.Type.systemBars())
            systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        }
        readOffer(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        readOffer(intent)
    }

    private fun readOffer(intent: Intent) {
        val host = intent.getStringExtra("host").orEmpty()
        val port = intent.getIntExtra("port", 0)
        val fingerprint = intent.getStringExtra("fingerprint").orEmpty()
        val token = intent.getStringExtra("token").orEmpty()
        acceptOffer(DisplayOffer(host, port, fingerprint, token).takeIf { it.isValid() })
    }

    private fun acceptOffer(newOffer: DisplayOffer?) {
        if (offer != newOffer) {
            showedVideo = false
            retryDeadline = 0
        }
        offer = newOffer
        restoreTouch()
        if (newOffer == null) {
            stopReceiver()
            showOptions("Connect the tablet to your Mac by USB, then start the display in Interlay.")
        } else if (surface.holder.surface.isValid) {
            connect()
        }
    }

    private fun connect() {
        val currentOffer = offer ?: return
        if (!surface.holder.surface.isValid) return
        stopReceiver()
        val attempt = generation
        showOptions(
            if (retryDeadline == 0L) "Connecting to your Mac…" else "Reconnecting over Wi-Fi…",
            reconnecting = true
        )
        receiver = DisplayClient(currentOffer, surface.holder.surface,
            onSize = { w, h -> runOnUiThread {
                if (attempt == generation) {
                    dragging = false
                    width = w
                    height = h
                    fitSurface()
                }
            } },
            onFrame = { runOnUiThread {
                if (attempt == generation) {
                    showedVideo = true
                    retryDeadline = 0
                    showVideo(if (currentOffer.host == "127.0.0.1") "USB" else "Wi-Fi")
                }
            } },
            onDisconnect = { message, mayReconnect -> runOnUiThread {
                if (attempt == generation && !isFinishing) {
                    receiver = null
                    val now = SystemClock.elapsedRealtime()
                    if (mayReconnect && currentOffer.host != "127.0.0.1" && showedVideo && retryDeadline == 0L) {
                        retryDeadline = now + 38_000
                    }
                    if (mayReconnect && now < retryDeadline && currentOffer == offer) {
                        showOptions("Reconnecting over Wi-Fi…", reconnecting = true)
                        surface.postDelayed({
                            if (attempt == generation && !isFinishing && currentOffer == offer) {
                                connect()
                            }
                        }, 1200)
                    } else {
                        showOptions("Disconnected. $message")
                    }
                }
            } }).also { it.start() }
    }

    private fun showOptions(message: String, reconnecting: Boolean = false) {
        videoVisible = false
        dragging = false
        connectionBackground.visibility = View.VISIBLE
        controls.visibility = View.VISIBLE
        toggleControls.visibility = View.GONE
        status.text = message
        reconnectButton.isEnabled = offer != null && !reconnecting
        endButton.text = "Close"
        if (reconnecting) {
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
    }

    private fun showVideo(transport: String) {
        val wasVisible = videoVisible
        videoVisible = true
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        connectionBackground.visibility = View.GONE
        if (!wasVisible) controls.visibility = View.GONE
        toggleControls.visibility = View.VISIBLE
        status.text = "Connected over $transport"
        reconnectButton.isEnabled = true
        endButton.text = "Disconnect"
    }

    private fun touchKey(current: DisplayOffer) =
        "touch:" + current.fingerprint.replace(":", "").lowercase()

    private fun restoreTouch() {
        touchSwitch.isChecked = offer?.let { getPreferences(MODE_PRIVATE).getBoolean(touchKey(it), false) } ?: false
    }

    private fun fitSurface() {
        if (width <= 0 || height <= 0 || viewport.width <= 0 || viewport.height <= 0) return
        val scale = minOf(viewport.width.toFloat() / width, viewport.height.toFloat() / height)
        val w = (width * scale).toInt()
        val h = (height * scale).toInt()
        if (surface.layoutParams.width != w || surface.layoutParams.height != h) {
            surface.layoutParams = FrameLayout.LayoutParams(w, h, Gravity.CENTER)
        }
    }

    override fun surfaceCreated(holder: SurfaceHolder) = connect()
    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {}
    override fun surfaceDestroyed(holder: SurfaceHolder) {
        stopReceiver()
        showOptions(if (offer == null) "Connect the tablet to your Mac by USB, then start the display in Interlay." else "Display paused.")
    }

    private fun stopReceiver() {
        generation += 1
        dragging = false
        receiver?.stop()
        receiver = null
    }

    override fun onDestroy() {
        stopReceiver()
        super.onDestroy()
    }
}
