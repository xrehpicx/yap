package com.yapdictate.android.core

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.InetAddress

class SyncAddressTest {
    // Written as addresses, so nothing is looked up.
    private fun at(address: String) = InetAddress.getByName(address)

    @Test fun yourOwnNetworksAreTrusted() =
        listOf("192.168.1.17", "10.0.0.4", "172.20.10.2", "169.254.3.4", "127.0.0.1", "100.64.0.1", "100.101.102.103", "100.127.255.254", "::1", "fe80::1", "fd7a:115c:a1e0::1")
            .forEach { assertTrue(it, isTrustedForSync(at(it))) }

    @Test fun theInternetIsNot() =
        listOf("8.8.8.8", "172.32.0.1", "100.63.0.1", "100.128.0.1", "192.169.1.1", "2606:4700::1111", "0.0.0.0", "224.0.0.251")
            .forEach { assertFalse(it, isTrustedForSync(at(it))) }

    @Test fun aPublicAddressOnThePhonesOwnNetworkIs() {
        assertTrue(isTrustedForSync(at("18.9.22.7")) { true })
        assertFalse(isTrustedForSync(at("224.0.0.251")) { true })
    }
}
