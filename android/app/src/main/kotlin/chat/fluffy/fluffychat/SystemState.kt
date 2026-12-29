package chat.fluffy.fluffychat

import android.app.ActivityManager
import android.app.AppOpsManager
import android.app.ApplicationExitInfo
import android.app.NotificationManager
import android.app.usage.UsageStatsManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.media.AudioManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

// АлХиТех: состояние телефона для технического отчёта и переход в настройки
// автозапуска. Работает и тогда, когда окно чата закрыто (пришёл пуш в фоне),
// поэтому живёт отдельно от MainActivity и пользуется контекстом приложения.
//
// Только состояние системы: экономия батареи, сон, громкость, тип сети,
// почему Android закрывал чат. Имена сетей, контакты и место не читаются.
object SystemState {
    private const val CHANNEL = "ru.alchetech/state"
    private const val STORE = "ru.alchetech.store"

    // Фото звонящего на экране блокировки. Плагин звонка добавляет пропуск к
    // серверу (Authorization) дважды: в сам запрос и в общий загрузчик, который
    // запоминает заголовки первого звонка. Synapse запрос с двумя пропусками
    // отклоняет, и вместо фото всегда была стандартная картинка. Создаём
    // загрузчик заранее без заголовков — остаётся один, из самого запроса.
    // Через reflection, потому что тип загрузчика чату не виден.
    fun prepareCallPhotos(context: Context) {
        try {
            val provider = Class.forName("com.hiennv.flutter_callkit_incoming.ImageLoaderProvider")
            provider.getMethod("get", Context::class.java, java.util.HashMap::class.java)
                .invoke(provider.getField("INSTANCE").get(null), context.applicationContext, null)
        } catch (e: Throwable) {
            android.util.Log.w("AlchetechCall", "call photo loader was not prepared", e)
        }
    }

    // Закрыть экран входящего звонка, когда звонящий положил трубку.
    // Плагин шлёт такую просьбу сам, но указывает в ней точный адрес экрана,
    // а Android просьбы с точным адресом слушателям внутри программы не
    // отдаёт: мелодия замолкала, «пропущенный» появлялся, а экран оставался.
    // Шлём ту же просьбу без адреса, только внутри своего приложения.
    private fun closeCallScreen(context: Context) {
        context.sendBroadcast(
            Intent("${context.packageName}.com.hiennv.flutter_callkit_incoming.ACTION_ENDED_CALL_INCOMING")
                .setPackage(context.packageName)
                .putExtra("ACCEPTED", false)
        )
    }

    fun register(context: Context, messenger: BinaryMessenger) {
        val app = context.applicationContext
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "brief" -> result.success(brief(app))
                    "full" -> result.success(full(app))
                    "closeCallScreen" -> {
                        closeCallScreen(app)
                        result.success(null)
                    }
                    "requestStoreBackground" -> result.success(
                        start(app, Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
                            .setData(Uri.parse("package:$STORE")))
                    )
                    "fixRinger" -> result.success(fixRinger(app))
                    "openAutoStart" -> result.success(openAutoStart(app))
                    "openAppPermissions" -> result.success(openAppPermissions(app))
                    "openSoundSettings" -> result.success(
                        start(app, Intent(Settings.ACTION_SOUND_SETTINGS))
                    )
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("ALCHETECH", e.toString(), null)
            }
        }
    }

    // Включить мелодию звонка и поднять громкость до 70 %, если тише.
    // Из режима «без звука» часть телефонов программе выйти не даёт — тогда
    // чат открывает настройки звука.
    private fun fixRinger(context: Context): Boolean = try {
        val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        if (audio.ringerMode != AudioManager.RINGER_MODE_NORMAL) {
            audio.ringerMode = AudioManager.RINGER_MODE_NORMAL
        }
        val max = audio.getStreamMaxVolume(AudioManager.STREAM_RING)
        val target = (max * 7 + 9) / 10
        if (audio.getStreamVolume(AudioManager.STREAM_RING) < target) {
            audio.setStreamVolume(AudioManager.STREAM_RING, target, 0)
        }
        audio.ringerMode == AudioManager.RINGER_MODE_NORMAL
    } catch (_: Exception) {
        false
    }

    // Каждая проверка отдельно: на части прошивок отдельные вызовы падают,
    // и это не должно портить весь отчёт.
    private fun MutableMap<String, Any?>.read(key: String, block: () -> Any?) {
        try {
            val value = block()
            if (value != null) this[key] = value
        } catch (_: Throwable) {
        }
    }

    /** Коротко, для каждого уведомления: экран, сон, сеть. */
    private fun brief(context: Context): Map<String, Any?> {
        val out = HashMap<String, Any?>()
        val pm = context.getSystemService(Context.POWER_SERVICE) as PowerManager
        out.read("screen") { pm.isInteractive }
        out.read("doze") { pm.isDeviceIdleMode }
        out.read("saver") { pm.isPowerSaveMode }
        out.read("net") { network(context) }
        return out
    }

    private fun full(context: Context): Map<String, Any?> {
        val out = HashMap(brief(context))
        val am = context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val audio = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager

        out.read("vendor") { vendor() }
        out.read("sdk") { Build.VERSION.SDK_INT }
        if (Build.VERSION.SDK_INT >= 28) {
            // true — человек или прошивка запретили чату работать в фоне.
            out.read("bgRestricted") { am.isBackgroundRestricted }
            // Насколько часто Android разрешает чату просыпаться:
            // 10 активный, 20 рабочий, 30 частый, 40 редкий, 45 ограничен.
            out.read("bucket") {
                (context.getSystemService(Context.USAGE_STATS_SERVICE) as UsageStatsManager)
                    .appStandbyBucket
            }
        }
        out.read("microphone") {
            context.checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) ==
                android.content.pm.PackageManager.PERMISSION_GRANTED
        }
        out.read("dataSaver") {
            cm.restrictBackgroundStatus == ConnectivityManager.RESTRICT_BACKGROUND_STATUS_ENABLED
        }
        out.read("ringer") {
            when (audio.ringerMode) {
                AudioManager.RINGER_MODE_SILENT -> "без звука"
                AudioManager.RINGER_MODE_VIBRATE -> "вибрация"
                else -> "обычный"
            }
        }
        out.read("ringVolume") { audio.getStreamVolume(AudioManager.STREAM_RING) }
        out.read("ringVolumeMax") { audio.getStreamMaxVolume(AudioManager.STREAM_RING) }
        out.read("dnd") {
            when (nm.currentInterruptionFilter) {
                NotificationManager.INTERRUPTION_FILTER_ALL -> false
                NotificationManager.INTERRUPTION_FILTER_UNKNOWN -> null
                else -> true
            }
        }
        out.read("gms") {
            context.packageManager.getPackageInfo("com.google.android.gms", 0).versionName
        }
        // Разрешено ли магазину программ компании работать в фоне.
        // Нет ключа — магазин не установлен.
        out.read("storeBackground") {
            context.packageManager.getPackageInfo(STORE, 0)
            (context.getSystemService(Context.POWER_SERVICE) as PowerManager)
                .isIgnoringBatteryOptimizations(STORE)
        }
        if (Build.VERSION.SDK_INT >= 30) {
            // Последние причины, по которым процесс чата был закрыт.
            out.read("exits") {
                am.getHistoricalProcessExitReasons(null, 0, 8).map {
                    mapOf("t" to it.timestamp / 1000, "why" to exitReason(it.reason))
                }
            }
        }
        if (vendor() == "xiaomi") {
            // Отдельные разрешения MIUI/HyperOS, без которых звонок
            // не показывается на заблокированном телефоне.
            out.read("miuiAutoStart") { miuiOp(context, 10008) }
            out.read("miuiLockScreen") { miuiOp(context, 10020) }
            out.read("miuiBackgroundWindow") { miuiOp(context, 10021) }
        }
        return out
    }

    private fun network(context: Context): String {
        val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        val caps = cm.getNetworkCapabilities(cm.activeNetwork) ?: return "нет"
        val base = when {
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "мобильная"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "кабель"
            else -> "другая"
        }
        return if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) "$base+vpn" else base
    }

    private fun exitReason(reason: Int): String =
        if (Build.VERSION.SDK_INT < 30) "$reason" else when (reason) {
            ApplicationExitInfo.REASON_LOW_MEMORY -> "нехватка памяти"
            ApplicationExitInfo.REASON_USER_REQUESTED -> "закрыт человеком или прошивкой"
            ApplicationExitInfo.REASON_CRASH -> "ошибка"
            ApplicationExitInfo.REASON_CRASH_NATIVE -> "ошибка (native)"
            ApplicationExitInfo.REASON_ANR -> "завис"
            ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE -> "много ресурсов"
            ApplicationExitInfo.REASON_SIGNALED -> "закрыт системой (сигнал)"
            ApplicationExitInfo.REASON_EXIT_SELF -> "вышел сам"
            ApplicationExitInfo.REASON_PERMISSION_CHANGE -> "сменили разрешения"
            ApplicationExitInfo.REASON_USER_STOPPED -> "остановлен пользователь"
            ApplicationExitInfo.REASON_DEPENDENCY_DIED -> "закрылась зависимость"
            ApplicationExitInfo.REASON_OTHER -> "закрыт системой"
            else -> "код $reason"
        }

    private fun miuiOp(context: Context, op: Int): Boolean? {
        val ops = context.getSystemService(Context.APP_OPS_SERVICE) as AppOpsManager
        val method = AppOpsManager::class.java.getMethod(
            "checkOpNoThrow",
            Int::class.javaPrimitiveType,
            Int::class.javaPrimitiveType,
            String::class.java
        )
        val mode = method.invoke(ops, op, android.os.Process.myUid(), context.packageName) as? Int
            ?: return null
        return mode == AppOpsManager.MODE_ALLOWED
    }

    /** Марка в одном слове: от неё зависит, где лежит «автозапуск». */
    private fun vendor(): String {
        val name = "${Build.MANUFACTURER} ${Build.BRAND}".lowercase()
        return when {
            "honor" in name -> "honor"
            "huawei" in name -> "huawei"
            listOf("xiaomi", "redmi", "poco", "blackshark").any { it in name } -> "xiaomi"
            listOf("oppo", "realme", "oneplus").any { it in name } -> "oppo"
            listOf("vivo", "iqoo").any { it in name } -> "vivo"
            listOf("tecno", "infinix", "itel", "transsion").any { it in name } -> "transsion"
            "samsung" in name -> "samsung"
            else -> "other"
        }
    }

    // Экраны «автозапуска» у разных марок. Имена меняются от версии к версии,
    // поэтому пробуем по очереди, а в конце открываем обычную страницу чата
    // в настройках — она есть на любом Android.
    private fun autoStartScreens(): List<ComponentName> = when (vendor()) {
        "huawei", "honor" -> listOf("com.huawei.systemmanager", "com.hihonor.systemmanager").flatMap {
            listOf(
                ComponentName(it, "$it.startupmgr.ui.StartupNormalAppListActivity"),
                ComponentName(it, "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity"),
                ComponentName(it, "com.huawei.systemmanager.appcontrol.activity.StartupAppControlActivity"),
                ComponentName(it, "com.huawei.systemmanager.optimize.process.ProtectActivity")
            )
        }
        "xiaomi" -> listOf(
            ComponentName(
                "com.miui.securitycenter",
                "com.miui.permcenter.autostart.AutoStartManagementActivity"
            )
        )
        "oppo" -> listOf(
            ComponentName("com.oplus.battery", "com.oplus.startupapp.view.StartupAppListActivity"),
            ComponentName("com.coloros.safecenter", "com.coloros.safecenter.startupapp.StartupAppListActivity"),
            ComponentName("com.coloros.safecenter", "com.coloros.safecenter.permission.startup.StartupAppListActivity"),
            ComponentName("com.oppo.safe", "com.oppo.safe.permission.startup.StartupAppListActivity")
        )
        "vivo" -> listOf(
            ComponentName("com.vivo.permissionmanager", "com.vivo.permissionmanager.activity.BgStartUpManagerActivity"),
            ComponentName("com.iqoo.secure", "com.iqoo.secure.ui.phoneoptimize.BgStartUpManager")
        )
        "transsion" -> listOf(
            ComponentName("com.transsion.phonemaster", "com.cyin.himgr.autostart.AutoStartActivity"),
            ComponentName("com.transsion.phonemanager", "com.itel.autobootmanager.activity.AutoBootMgrActivity")
        )
        else -> emptyList()
    }

    /** "autostart" — открылся нужный экран, "details" — страница чата, "none" — ничего. */
    private fun openAutoStart(context: Context): String {
        for (screen in autoStartScreens()) {
            if (start(context, Intent().setComponent(screen))) return "autostart"
        }
        return if (openDetails(context)) "details" else "none"
    }

    /** Xiaomi: «Другие разрешения» (экран блокировки, окна в фоне). */
    private fun openAppPermissions(context: Context): String {
        val miui = Intent("miui.intent.action.APP_PERM_EDITOR")
            .setPackage("com.miui.securitycenter")
            .putExtra("extra_pkgname", context.packageName)
        if (vendor() == "xiaomi" && start(context, miui)) return "permissions"
        return if (openDetails(context)) "details" else "none"
    }

    private fun openDetails(context: Context): Boolean = start(
        context,
        Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
            .setData(Uri.parse("package:${context.packageName}"))
    )

    private fun start(context: Context, intent: Intent): Boolean = try {
        context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        true
    } catch (_: Exception) {
        false
    }
}
