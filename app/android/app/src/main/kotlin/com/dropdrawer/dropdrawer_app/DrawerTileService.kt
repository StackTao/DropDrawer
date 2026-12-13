package com.dropdrawer.dropdrawer_app

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.ShortcutInfo
import android.content.pm.ShortcutManager
import android.graphics.drawable.Icon
import android.os.Build
import android.service.quicksettings.TileService
import android.widget.Toast
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.codescanner.GmsBarcodeScannerOptions
import com.google.mlkit.vision.codescanner.GmsBarcodeScanning

private fun Context.drawerIntent(action: String = Intent.ACTION_MAIN) =
    Intent(this, MainActivity::class.java).setAction(action)
        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)

class DrawerTileService : TileService() {
    @Suppress("DEPRECATION")
    override fun onClick() {
        super.onClick()
        if (Build.VERSION.SDK_INT >= 34) {
            startActivityAndCollapse(
                PendingIntent.getActivity(this, 0, drawerIntent(), PendingIntent.FLAG_IMMUTABLE)
            )
        } else {
            startActivityAndCollapse(drawerIntent())
        }
    }
}

internal const val SCAN_PAIR = "com.dropdrawer.action.SCAN_PAIR"

internal fun Context.publishDrawerShortcuts() {
    if (Build.VERSION.SDK_INT < 25) return
    val manager = getSystemService(ShortcutManager::class.java) ?: return
    try {
        val icon = Icon.createWithResource(this, R.mipmap.ic_launcher)
        val drawer = ShortcutInfo.Builder(this, "drawer")
            .setShortLabel(getString(R.string.open_drawer))
            .setIcon(icon)
            .setIntent(drawerIntent())
            .setCategories(setOf("com.dropdrawer.category.DRAWER"))
            .apply { if (Build.VERSION.SDK_INT >= 29) setLongLived(true) }
            .build()
        val scan = ShortcutInfo.Builder(this, "scan")
            .setShortLabel(getString(R.string.scan_sign_in))
            .setIcon(icon)
            .setIntent(drawerIntent(SCAN_PAIR))
            .build()
        manager.setDynamicShortcuts(listOf(drawer, scan).take(manager.maxShortcutCountPerActivity))
    } catch (_: IllegalStateException) {
        // The user profile is locked. Try again on next launch.
    }
}

internal fun MainActivity.scanPairCode(onLink: (String) -> Unit) {
    fun unavailable() = Toast.makeText(this, R.string.scan_failed, Toast.LENGTH_LONG).show()
    val options = GmsBarcodeScannerOptions.Builder().setBarcodeFormats(Barcode.FORMAT_QR_CODE).build()
    GmsBarcodeScanning.getClient(this, options).startScan()
        .addOnSuccessListener { barcode ->
            val link = barcode.rawValue
            if (link != null && link.startsWith("dropdrawer://pair?")) onLink(link)
            else unavailable()
        }
        .addOnFailureListener { unavailable() }
}
