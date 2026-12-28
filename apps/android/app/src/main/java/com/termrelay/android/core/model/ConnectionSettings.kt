package com.termrelay.android.core.model

import java.net.URI
import java.net.URISyntaxException

const val DEFAULT_SERVER_ADDRESS = "wss://termrelay.wqyhomes.com/ws/client-public"

data class ConnectionSettings(val deviceName: String, val serverAddress: String)

fun isServerAddress(value: String): Boolean {
    val uri = try {
        URI(value.trim())
    } catch (_: URISyntaxException) {
        return false
    }
    return (uri.scheme.equals("ws", ignoreCase = true) || uri.scheme.equals("wss", ignoreCase = true)) &&
        uri.host != null && uri.userInfo == null && uri.rawFragment == null &&
        uri.rawQuery == null && !uri.rawAuthority.endsWith(":") &&
        (uri.port == -1 || uri.port in 1..65535)
}
