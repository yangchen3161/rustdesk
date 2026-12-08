package com.carriez.flutter_hbb

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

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

    private var hasObservedPath = false
    private var satisfied = true
    private var interfaceType = "unknown"
    private var epoch = 0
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
                val request = NetworkRequest.Builder()
                    .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                    .build()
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
            if (disposed || hasObservedPath) return@synchronized null
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                activeDefaultNetwork = net
            } else if (net != null) {
                availableNetworks[net] = caps
            }
            val (nextSatisfied, nextInterface) = evaluateCapabilities(caps)
            updateStateLocked(nextSatisfied, nextInterface)
        }
        if (payload != null) {
            postPathChanged(payload)
        }
    }

    private fun createCallback(cm: ConnectivityManager): ConnectivityManager.NetworkCallback {
        val isDefaultCallback = Build.VERSION.SDK_INT >= Build.VERSION_CODES.N
        return object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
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
                val replacement = if (isDefaultCallback && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    val current = runCatching { cm.activeNetwork }.getOrNull()
                    if (current != null && current != network) {
                        current to safeGetCapabilities(cm, current)
                    } else {
                        null
                    }
                } else {
                    null
                }
                val payload: Map<String, Any>? = synchronized(lock) {
                    if (disposed) return@synchronized null
                    if (isDefaultCallback) {
                        if (replacement != null) {
                            activeDefaultNetwork = replacement.first
                            val (nextSat, nextIface) = evaluateCapabilities(replacement.second)
                            updateStateLocked(nextSat, nextIface)
                        } else if (activeDefaultNetwork == null || activeDefaultNetwork == network) {
                            activeDefaultNetwork = null
                            updateStateLocked(false, "none")
                        } else {
                            null
                        }
                    } else {
                        availableNetworks.remove(network)
                        val (nextSat, nextIface) = evaluateBestAvailableLocked()
                        updateStateLocked(nextSat, nextIface)
                    }
                }
                if (payload != null) {
                    postPathChanged(payload)
                }
            }

            override fun onUnavailable() {
                val payload: Map<String, Any>? = synchronized(lock) {
                    if (disposed) return@synchronized null
                    if (isDefaultCallback) {
                        activeDefaultNetwork = null
                    } else {
                        availableNetworks.clear()
                    }
                    updateStateLocked(false, "none")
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
                activeDefaultNetwork = network
                val (nextSat, nextIface) = evaluateCapabilities(caps)
                updateStateLocked(nextSat, nextIface)
            } else {
                availableNetworks[network] = caps
                val (nextSat, nextIface) = evaluateBestAvailableLocked()
                updateStateLocked(nextSat, nextIface)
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

    private fun evaluateBestAvailableLocked(): Pair<Boolean, String> {
        var best: Pair<Boolean, String>? = null
        for (caps in availableNetworks.values) {
            val candidate = evaluateCapabilities(caps)
            if (candidate.first) {
                if (best == null || interfacePriority(candidate.second) > interfacePriority(best.second)) {
                    best = candidate
                }
            }
        }
        return best ?: (false to "none")
    }

    private fun interfacePriority(iface: String): Int = when (iface) {
        "wired" -> 4
        "wifi" -> 3
        "cellular" -> 2
        "other" -> 1
        else -> 0
    }

    private fun evaluateCapabilities(caps: NetworkCapabilities?): Pair<Boolean, String> {
        if (caps == null) return false to "none"
        val hasInternet = caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
        val isValidated = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
        } else {
            true
        }
        val isSatisfied = hasInternet && isValidated
        if (!isSatisfied) return false to "none"
        val iface = when {
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "wired"
            else -> "other"
        }
        return true to iface
    }

    private fun updateStateLocked(
        nextSatisfied: Boolean,
        nextInterface: String
    ): Map<String, Any>? {
        val changed = !hasObservedPath ||
            satisfied != nextSatisfied ||
            interfaceType != nextInterface
        hasObservedPath = true
        if (!changed) return null
        satisfied = nextSatisfied
        interfaceType = nextInterface
        epoch += 1
        return mapOf(
            "satisfied" to satisfied,
            "interface" to interfaceType,
            "epoch" to epoch
        )
    }

    private fun currentSnapshotMap(): Map<String, Any> = synchronized(lock) {
        mapOf(
            "satisfied" to satisfied,
            "interface" to interfaceType,
            "epoch" to epoch
        )
    }

    private fun postPathChanged(payload: Map<String, Any>) {
        mainHandler.post {
            if (disposed) return@post
            channel.invokeMethod("onPathChanged", payload)
        }
    }
}
