package com.carriez.flutter_hbb

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.atomic.AtomicInteger

/**
 * Monitors Android OS network path readiness via [ConnectivityManager] and reports
 * monotonic path-change snapshots to Dart over [CHANNEL_NAME].
 */
class NetworkPathMonitor(
    context: Context,
    binaryMessenger: BinaryMessenger
) : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL_NAME = "com.orbilume.lumedesk/network_readiness"
        private const val TAG = "NetworkPathMonitor"
        private val globalEpoch = AtomicInteger(0)
    }

    private val appContext: Context = context.applicationContext
    private val connectivityManager: ConnectivityManager? =
        appContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
    private val channel = MethodChannel(binaryMessenger, CHANNEL_NAME)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val lock = Any()

    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var activeDefaultNetwork: Network? = null
    private val availableNetworks = LinkedHashMap<Network, NetworkCapabilities?>()

    private data class Path(val satisfied: Boolean, val localReachable: Boolean, val iface: String)
    private val monitorId = SystemClock.elapsedRealtimeNanos()
    private var path: Path? = null
    private var epoch = globalEpoch.incrementAndGet()
    @Volatile
    private var disposed = false

    fun start() {
        synchronized(lock) {
            if (disposed) return
            channel.setMethodCallHandler(this)
            if (networkCallback != null) return
        }

        val cm = connectivityManager ?: return
        val callback = createCallback(cm)
        val registered = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                cm.registerDefaultNetworkCallback(callback)
            } else {
                val request = NetworkRequest.Builder().build()
                cm.registerNetworkCallback(request, callback)
            }
            true
        } catch (e: SecurityException) {
            Log.w(TAG, "Unable to register network callback: ${e.message}")
            false
        } catch (e: RuntimeException) {
            Log.w(TAG, "Unable to register network callback: ${e.message}")
            false
        }

        if (!registered) return

        synchronized(lock) {
            if (disposed) {
                runCatching { cm.unregisterNetworkCallback(callback) }
                return
            }
            networkCallback = callback
        }

        refreshInitialSnapshot(cm)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getSnapshot" -> result.success(currentSnapshotMap())
            else -> result.notImplemented()
        }
    }

    fun dispose() {
        val callbackToUnregister: ConnectivityManager.NetworkCallback?
        synchronized(lock) {
            if (disposed) return
            disposed = true
            callbackToUnregister = networkCallback
            networkCallback = null
            activeDefaultNetwork = null
            availableNetworks.clear()
        }
        channel.setMethodCallHandler(null)
        val cm = connectivityManager
        if (cm != null && callbackToUnregister != null) {
            try {
                cm.unregisterNetworkCallback(callbackToUnregister)
            } catch (e: RuntimeException) {
                Log.w(TAG, "Failed to unregister network callback: ${e.message}")
            }
        }
    }

    private fun refreshInitialSnapshot(cm: ConnectivityManager) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        val (net, caps) = try {
            val active = cm.activeNetwork
            active to active?.let { cm.getNetworkCapabilities(it) }
        } catch (e: SecurityException) {
            Log.w(TAG, "Unable to read initial active network: ${e.message}")
            return
        } catch (e: RuntimeException) {
            Log.w(TAG, "Unable to read initial active network: ${e.message}")
            return
        }

        val payload: Map<String, Any>? = synchronized(lock) {
            if (disposed || path != null) return@synchronized null
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N && net != null) {
                availableNetworks[net] = caps
            }
            updateStateLocked(net, evaluateCapabilities(caps))
        }
        if (payload != null) {
            postPathChanged(payload)
        }
    }

    private fun createCallback(cm: ConnectivityManager): ConnectivityManager.NetworkCallback {
        val isDefaultCallback = Build.VERSION.SDK_INT >= Build.VERSION_CODES.N
        return object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                // Android O+ delivers ordered capabilities immediately after onAvailable.
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) return
                val caps = safeGetCapabilities(cm, network)
                handleNetworkUpdate(isDefaultCallback, network, caps)
            }

            override fun onCapabilitiesChanged(
                network: Network,
                networkCapabilities: NetworkCapabilities
            ) {
                handleNetworkUpdate(isDefaultCallback, network, networkCapabilities)
            }

            override fun onLost(network: Network) {
                val payload: Map<String, Any>? = synchronized(lock) {
                    if (disposed) return@synchronized null
                    if (isDefaultCallback) {
                        if (activeDefaultNetwork == null || activeDefaultNetwork == network) {
                            updateStateLocked(null, evaluateCapabilities(null))
                        } else {
                            null
                        }
                    } else {
                        availableNetworks.remove(network)
                        updateBestAvailableLocked()
                    }
                }
                if (payload != null) {
                    postPathChanged(payload)
                }
            }

            override fun onUnavailable() {
                val payload: Map<String, Any>? = synchronized(lock) {
                    if (disposed) return@synchronized null
                    availableNetworks.clear()
                    updateStateLocked(null, evaluateCapabilities(null))
                }
                if (payload != null) {
                    postPathChanged(payload)
                }
            }
        }
    }

    private fun handleNetworkUpdate(
        isDefaultCallback: Boolean,
        network: Network,
        caps: NetworkCapabilities?
    ) {
        val payload: Map<String, Any>? = synchronized(lock) {
            if (disposed) return@synchronized null
            if (isDefaultCallback) {
                updateStateLocked(network, evaluateCapabilities(caps))
            } else {
                availableNetworks[network] = caps
                updateBestAvailableLocked()
            }
        }
        if (payload != null) {
            postPathChanged(payload)
        }
    }

    private fun safeGetCapabilities(
        cm: ConnectivityManager,
        network: Network
    ): NetworkCapabilities? {
        return try {
            cm.getNetworkCapabilities(network)
        } catch (_: SecurityException) {
            null
        } catch (_: RuntimeException) {
            null
        }
    }

    private fun updateBestAvailableLocked(): Map<String, Any>? {
        var bestNetwork: Network? = null
        var best = evaluateCapabilities(null)
        for ((network, caps) in availableNetworks) {
            val candidate = evaluateCapabilities(caps)
            if ((candidate.satisfied && !best.satisfied) ||
                (candidate.satisfied == best.satisfied &&
                    interfacePriority(candidate.iface) > interfacePriority(best.iface))) {
                bestNetwork = network
                best = candidate
            }
        }
        return updateStateLocked(bestNetwork, best)
    }

    private fun interfacePriority(iface: String): Int = when (iface) {
        "wired" -> 4
        "wifi" -> 3
        "cellular" -> 2
        "other" -> 1
        else -> 0
    }

    private fun evaluateCapabilities(caps: NetworkCapabilities?): Path {
        if (caps == null) return Path(false, false, "none")
        val satisfied = caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
            (Build.VERSION.SDK_INT < Build.VERSION_CODES.M ||
                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED))
        val wifi = caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
        val wired = caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) ||
            (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                caps.hasTransport(NetworkCapabilities.TRANSPORT_USB))
        val localReachable = satisfied || ((wifi || wired) &&
            (Build.VERSION.SDK_INT < Build.VERSION_CODES.P ||
                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_SUSPENDED)))
        val iface = when {
            !localReachable -> "none"
            wifi -> "wifi"
            wired -> "wired"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
            else -> "other"
        }
        return Path(satisfied, localReachable, iface)
    }

    private fun updateStateLocked(network: Network?, next: Path): Map<String, Any>? {
        if (activeDefaultNetwork == network && path == next) return null
        activeDefaultNetwork = network
        path = next
        epoch = globalEpoch.incrementAndGet()
        return currentSnapshotMap()
    }

    private fun currentSnapshotMap(): Map<String, Any> = synchronized(lock) {
        mapOf(
            "satisfied" to (path?.satisfied ?: true),
            "localReachable" to (path?.localReachable ?: true),
            "interface" to (path?.iface ?: "unknown"),
            "epoch" to epoch,
            "monitorId" to monitorId
        )
    }

    private fun postPathChanged(payload: Map<String, Any>) {
        mainHandler.post {
            if (disposed) return@post
            channel.invokeMethod("onPathChanged", payload)
        }
    }
}
