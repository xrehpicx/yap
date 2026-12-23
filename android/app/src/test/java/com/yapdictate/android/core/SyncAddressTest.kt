package com.yapdictate.android.core

import org.junit.Assert.assertEquals
import org.junit.Test
import java.net.InetAddress

class SyncAddressTest {
    // Written as addresses, so nothing is looked up.
    private fun assertAll(place: SyncPlace, vararg addresses: String) =
        addresses.forEach { assertEquals(it, place, placeOf(InetAddress.getByName(it))) }

    @Test fun yourOwnNetworks() = assertAll(
        SyncPlace.Lan, "192.168.1.17", "10.0.0.4", "172.16.0.1", "172.20.10.2", "172.31.255.254", "169.254.3.4", "127.0.0.1", "::1", "fe80::1", "fc00::1", "fd7a:115c:a1e0::1",
    )

    @Test fun tailscales() = assertAll(SyncPlace.Tailnet, "100.64.0.1", "100.101.102.103", "100.127.255.254")

    @Test fun everythingElseIsPublic() = assertAll(
        SyncPlace.Public, "8.8.8.8", "18.9.22.7", "172.15.0.1", "172.32.0.1", "100.63.0.1", "100.128.0.1", "192.169.1.1", "2606:4700::1111", "2001:db8::1",
        "0.0.0.0", "::", "224.0.0.251", "255.255.255.255", "ff02::fb", "fec0::1", "64:ff9b::808:808",
    )
}
