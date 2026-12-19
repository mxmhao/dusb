package dev.dusb.android_fromfd

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbManager
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * UsbManager permission flow + fd handover bridge (the "bridge lives in
 * the application layer" split: device discovery / permission dialog /
 * UsbDeviceConnection lifecycle all stay in this layer; dusb only takes
 * over the handed-over fd via openFromFd).
 *
 * MethodChannel `dusb.example/android_fromfd`:
 * - `listDevices()` -> device list (vid/pid/name — logging/UI only; the
 *   library's enumeration lane is unsupported on Android);
 * - `hasPermission(vid, pid)` -> whether permission is granted (for
 *   step-by-step debugging);
 * - `openDevice(vid, pid)` -> permission request (dialog when not yet
 *   granted) -> openDevice -> `UsbDeviceConnection.getFileDescriptor()`
 *   handed to the Dart side's `UsbDeviceHandle.openFromFd(fd)`. The
 *   connection object is never touched afterwards (closing it would
 *   invalidate the fd — the fd's lifetime belongs to the dusb handle
 *   once handed over, and its close shuts the fd; the connection object
 *   itself is reclaimed with the process).
 */
class MainActivity : FlutterActivity() {
    private val channelName = "dusb.example/android_fromfd"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                val usb = getSystemService(Context.USB_SERVICE) as UsbManager
                val vid = (call.argument<Number>("vid") ?: -1).toInt()
                val pid = (call.argument<Number>("pid") ?: -1).toInt()
                when (call.method) {
                    "listDevices" -> result.success(
                        usb.deviceList.values.map {
                            mapOf(
                                "vid" to it.vendorId,
                                "pid" to it.productId,
                                "name" to it.productName,
                            )
                        }
                    )
                    "hasPermission" -> result.success(findDevice(usb, vid, pid)?.let {
                        usb.hasPermission(it)
                    } ?: false)
                    "openDevice" -> openWithPermission(usb, vid, pid, result)
                    else -> result.notImplemented()
                }
            }
    }

    private fun findDevice(usb: UsbManager, vid: Int, pid: Int): UsbDevice? =
        usb.deviceList.values.firstOrNull { it.vendorId == vid && it.productId == pid }

    /** Permission flow: open directly when already granted; otherwise show the dialog and open in the grant callback. */
    private fun openWithPermission(
        usb: UsbManager,
        vid: Int,
        pid: Int,
        result: MethodChannel.Result,
    ) {
        val device = findDevice(usb, vid, pid)
        if (device == null) {
            result.error("ENODEV", "USB device $vid:$pid not present (not plugged in / no OTG)", null)
            return
        }
        if (usb.hasPermission(device)) {
            openAndHandOver(usb, device, result)
            return
        }
        val action = "$packageName.USB_PERMISSION"
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                if (intent.action != action) return
                unregisterReceiver(this)
                val granted =
                    intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false)
                if (!granted) {
                    result.error("EPERM", "the user denied the USB permission dialog", null)
                    return
                }
                @Suppress("DEPRECATION")
                val still = intent.getParcelableExtra<UsbDevice>(UsbManager.EXTRA_DEVICE)
                if (still == null) {
                    result.error("ENODEV", "the device was unplugged before the grant landed", null)
                    return
                }
                openAndHandOver(usb, still, result)
            }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(receiver, IntentFilter(action), RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            registerReceiver(receiver, IntentFilter(action))
        }
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE
        val pending = PendingIntent.getBroadcast(this, 0, Intent(action), flags)
        usb.requestPermission(device, pending)
    }

    /** Opens the device and hands the fd over (UsbDeviceConnection.getFileDescriptor -> Dart openFromFd). */
    private fun openAndHandOver(
        usb: UsbManager,
        device: UsbDevice,
        result: MethodChannel.Result,
    ) {
        val connection = usb.openDevice(device)
        if (connection == null) {
            result.error("EIO", "openDevice returned null (driver hold / kernel refusal)", null)
            return
        }
        val fd = connection.fileDescriptor
        if (fd < 0) {
            connection.close()
            result.error("EIO", "getFileDescriptor returned $fd", null)
            return
        }
        // fd handover complete: never touch the connection afterwards
        // (closing it would invalidate the fd — the fd's lifetime now
        // belongs to the Dart-side dusb handle, whose close shuts it;
        // the connection object is reclaimed with the process).
        result.success(fd)
    }
}
