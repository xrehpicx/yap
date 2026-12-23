package com.yapdictate.android.ui.screens

import android.Manifest
import android.os.Build
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Smartphone
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import com.yapdictate.android.MainActivity
import com.yapdictate.android.core.LOCAL_NETWORK_PERMISSION
import com.yapdictate.android.meeting.LinkState
import com.yapdictate.android.yap
import kotlinx.coroutines.launch

private val nearbyPermissions: List<String> = when {
    Build.VERSION.SDK_INT >= 33 -> listOf(
        Manifest.permission.BLUETOOTH_ADVERTISE, Manifest.permission.BLUETOOTH_CONNECT,
        Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.NEARBY_WIFI_DEVICES
    ) + if (Build.VERSION.SDK_INT >= 37) listOf(LOCAL_NETWORK_PERMISSION) else emptyList()
    Build.VERSION.SDK_INT >= 31 -> listOf(
        Manifest.permission.BLUETOOTH_ADVERTISE, Manifest.permission.BLUETOOTH_CONNECT,
        Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.ACCESS_FINE_LOCATION
    )
    else -> listOf(Manifest.permission.ACCESS_FINE_LOCATION)
}

/** "Share with another phone" under the capture buttons, and its sheet. */
@Composable
fun SharedMeetingRow(activity: MainActivity) {
    val link = activity.yap.meetingLink
    val state by link.state.collectAsState()
    val colors = MaterialTheme.colorScheme
    var open by remember { mutableStateOf(false) }

    Row(
        Modifier.fillMaxWidth().padding(top = 10.dp).clickable(role = Role.Button) { open = true }.padding(vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Icon(Icons.Rounded.Smartphone, null, Modifier.size(18.dp), tint = colors.onSurfaceVariant)
        Spacer(Modifier.width(8.dp))
        Text(
            (state as? LinkState.Connected)?.let { "Sharing with ${it.name}" } ?: "Share with another phone",
            style = MaterialTheme.typography.labelLarge,
            color = if (state is LinkState.Connected) colors.primary else colors.onSurfaceVariant
        )
    }
    if (open) SharedMeetingSheet(activity) { open = false }
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun SharedMeetingSheet(activity: MainActivity, onClose: () -> Unit) {
    val app = activity.yap
    val link = app.meetingLink
    val state by link.state.collectAsState()
    val colors = MaterialTheme.colorScheme
    val scope = rememberCoroutineScope()
    var name by remember { mutableStateOf(app.repository.settings.value.ownerName) }

    fun dismiss() {
        link.close()
        onClose()
    }

    ModalBottomSheet(onDismissRequest = ::dismiss, containerColor = colors.surfaceContainerHigh) {
        Column(Modifier.fillMaxWidth().navigationBarsPadding().padding(horizontal = 24.dp).padding(bottom = 20.dp)) {
            Text("One meeting, two phones", style = MaterialTheme.typography.headlineSmall, color = colors.onSurface)
            Spacer(Modifier.height(12.dp))
            when (val s = state) {
                LinkState.Off, is LinkState.Failed -> {
                    Text(
                        if (s is LinkState.Failed) s.message
                        else "Put a phone in front of each person. Both write the same notes, and each knows its owner's voice.",
                        style = MaterialTheme.typography.bodyLarge,
                        color = if (s is LinkState.Failed) colors.error else colors.onSurfaceVariant
                    )
                    Spacer(Modifier.height(16.dp))
                    OutlinedTextField(
                        name, { name = it }, label = { Text("Your name") }, singleLine = true,
                        shape = RoundedCornerShape(20.dp), modifier = Modifier.fillMaxWidth()
                    )
                    Spacer(Modifier.height(8.dp))
                    Text(
                        "During a meeting, the other phone gets what this one hears and your voiceprint, to label you. It doesn't save the voiceprint.",
                        style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant
                    )
                    Spacer(Modifier.height(16.dp))
                    Button(
                        onClick = {
                            app.repository.updateSettings { it.copy(ownerName = name.trim()) }
                            scope.launch {
                                if (activity.ensurePermissions(nearbyPermissions)) link.open()
                                else app.emit("Allow nearby devices to share a meeting")
                            }
                        },
                        enabled = name.isNotBlank(), shapes = ButtonDefaults.shapes(), modifier = Modifier.fillMaxWidth()
                    ) { Text("Find the other phone") }
                }
                is LinkState.Searching -> {
                    Text("Open this screen on the other phone too.", style = MaterialTheme.typography.bodyLarge, color = colors.onSurfaceVariant)
                    Spacer(Modifier.height(16.dp))
                    LinearWavyProgressIndicator(Modifier.fillMaxWidth())
                    Spacer(Modifier.height(12.dp))
                    s.phones.forEach { phone ->
                        Surface(
                            onClick = { link.connect(phone) }, shape = RoundedCornerShape(20.dp),
                            color = colors.secondaryContainer, modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp)
                        ) {
                            Row(Modifier.padding(16.dp), verticalAlignment = Alignment.CenterVertically) {
                                Icon(Icons.Rounded.Smartphone, null, tint = colors.onSecondaryContainer)
                                Spacer(Modifier.width(12.dp))
                                Text(phone.name, style = MaterialTheme.typography.titleMedium, color = colors.onSecondaryContainer)
                            }
                        }
                    }
                }
                is LinkState.Connecting -> {
                    Text("Connecting to ${s.name}…", style = MaterialTheme.typography.bodyLarge, color = colors.onSurfaceVariant)
                    Spacer(Modifier.height(16.dp))
                    LinearWavyProgressIndicator(Modifier.fillMaxWidth())
                }
                is LinkState.Confirm -> {
                    Text("Does ${s.name}'s phone show the same code?", style = MaterialTheme.typography.bodyLarge, color = colors.onSurfaceVariant)
                    Text(
                        s.digits, style = MaterialTheme.typography.displayLarge, color = colors.primary,
                        modifier = Modifier.align(Alignment.CenterHorizontally).padding(vertical = 16.dp)
                    )
                    if (s.accepted) {
                        Text("Waiting for ${s.name}…", style = MaterialTheme.typography.bodyMedium, color = colors.onSurfaceVariant)
                    } else Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Button(onClick = { link.confirm(true) }, shapes = ButtonDefaults.shapes(), modifier = Modifier.weight(1f)) { Text("It matches") }
                        FilledTonalButton(onClick = { link.confirm(false) }, shapes = ButtonDefaults.shapes()) { Text("No") }
                    }
                }
                is LinkState.Connected -> {
                    Text(
                        "Connected to ${s.name}. Tap Meeting on both phones to start; notes merge as people talk.",
                        style = MaterialTheme.typography.bodyLarge, color = colors.onSurfaceVariant
                    )
                    Spacer(Modifier.height(16.dp))
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Button(onClick = ::dismiss, shapes = ButtonDefaults.shapes(), modifier = Modifier.weight(1f)) { Text("Done") }
                        TextButton(onClick = { link.disconnect() }) { Text("Disconnect") }
                    }
                }
            }
        }
    }
}
