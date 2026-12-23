package com.yapdictate.android.core

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class LocalNetworkTest {
    @Test fun knowsWhichMacAddressesNeedLocalNetworkPermission() {
        listOf("192.168.1.17", "10.0.0.4", "172.20.10.2", "169.254.3.4", "my-macbook-pro.local", "fe80::1")
            .forEach { assertTrue(it, isLocalNetworkHost(it)) }
        listOf("100.101.102.103", "mac.tail1234.ts.net", "172.32.0.1", "8.8.8.8", "localhost", "127.0.0.1", "fdmac.example.com")
            .forEach { assertFalse(it, isLocalNetworkHost(it)) }
    }
}
