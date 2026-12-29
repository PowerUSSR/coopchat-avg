package chat.fluffy.fluffychat

import io.flutter.embedding.android.FlutterFragment
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor.DartEntrypoint

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import android.telecom.CallAudioState
import com.hiennv.flutter_callkit_incoming.CallkitConnection
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {

    override fun attachBaseContext(base: Context) {
        super.attachBaseContext(base)
    }

    // АлХиТех: экран звонка поверх блокировки — как в Signal и Telegram.
    // Телефон НЕ разблокируется: поверх блокировки разрешён только звонок.
    // Dart получает "overLock" = (окно поверх блокировки И телефон заблокирован)
    // и в это время показывает только экран звонка, без кнопки «свернуть»;
    // если звонка нет — заглушку «Разблокируйте телефон» вместо переписок.
    // Флаг снимается: звонок закончился, звонок не начался за 30 секунд.
    private val lockHandler = android.os.Handler(android.os.Looper.getMainLooper())
    private var callShownOverLock = false
    private var overLockFlag = false
    private var sysChannel: MethodChannel? = null

    // АлХиТех: датчик приближения — экран гаснет, когда телефон у уха.
    private var proximityLock: PowerManager.WakeLock? = null

    private fun setProximity(on: Boolean) {
        try {
            if (on) {
                if (proximityLock == null) {
                    val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
                    if (!pm.isWakeLockLevelSupported(PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK)) return
                    proximityLock = pm.newWakeLock(
                        PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK, "alchetech:call-proximity"
                    )
                }
                // Не дольше 4 часов — страховка, если звонок оборвался без сигнала.
                if (proximityLock?.isHeld != true) proximityLock?.acquire(4 * 60 * 60 * 1000L)
            } else if (proximityLock?.isHeld == true) {
                proximityLock?.release()
            }
        } catch (_: Exception) {}
    }

    // АлХиТех: звонок зарегистрирован в системной службе вызовов Android
    // (Telecom), и пока он идёт, куда выводить звук, решает она. Просьбы через
    // AudioManager система принимает, но тут же возвращает звук к уху. Поэтому
    // громкую связь включаем у самого вызова. Возвращает false, если вызова в
    // системной службе нет: тогда работает обычный путь через AudioManager.
    @Suppress("DEPRECATION")
    private fun setTelecomSpeaker(callId: String?, on: Boolean): Boolean {
        if (callId == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return false
        return try {
            val call = CallkitConnection.find(callId) ?: return false
            val mask = call.callAudioState?.supportedRouteMask ?: 0
            call.setAudioRoute(
                when {
                    on -> CallAudioState.ROUTE_SPEAKER
                    (mask and CallAudioState.ROUTE_BLUETOOTH) != 0 -> CallAudioState.ROUTE_BLUETOOTH
                    else -> CallAudioState.ROUTE_WIRED_OR_EARPIECE
                }
            )
            true
        } catch (_: Exception) {
            false
        }
    }

    @Suppress("DEPRECATION")
    private fun telecomRoute(callId: String?): String {
        if (callId == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return "нет вызова"
        return try {
            val call = CallkitConnection.find(callId) ?: return "нет вызова"
            when (val route = call.callAudioState?.route) {
                null -> "неизвестно"
                CallAudioState.ROUTE_SPEAKER -> "громкий динамик"
                CallAudioState.ROUTE_EARPIECE -> "динамик у уха"
                CallAudioState.ROUTE_BLUETOOTH -> "Bluetooth"
                CallAudioState.ROUTE_WIRED_HEADSET -> "проводные наушники"
                else -> "код $route"
            }
        } catch (e: Exception) {
            "ошибка: $e"
        }
    }

    // АлХиТех: громкая связь через AudioManager — когда системного вызова нет.
    // Возвращает true, если система подтвердила переключение.
    private fun setSpeaker(on: Boolean): Boolean {
        val am = getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
        return try {
            // Переключать звук разговора можно только в режиме разговора.
            // LiveKit обычно ставит его сам, но на части телефонов опаздывает.
            if (am.mode != android.media.AudioManager.MODE_IN_COMMUNICATION) {
                am.mode = android.media.AudioManager.MODE_IN_COMMUNICATION
            }
            if (Build.VERSION.SDK_INT >= 31) {
                if (on) {
                    val speaker = am.availableCommunicationDevices.firstOrNull {
                        it.type == android.media.AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
                    } ?: return false
                    am.setCommunicationDevice(speaker)
                } else {
                    // Вернуть выбор системе: наушники или Bluetooth,
                    // иначе динамик у уха.
                    am.clearCommunicationDevice()
                    true
                }
            } else {
                @Suppress("DEPRECATION")
                am.isSpeakerphoneOn = on
                true
            }
        } catch (e: Exception) {
            false
        }
    }

    // АлХиТех: Bluetooth для разговора: машина, гарнитура, наушники.
    // Часы пропускаем: они тоже умеют принимать звук звонка, но говорить
    // в них никто не собирался. Имя устройства никуда не отправляется.
    private fun bluetoothDevice(am: android.media.AudioManager): android.media.AudioDeviceInfo? {
        return callBluetoothDevices(am).firstOrNull { !isWatch(it) }
    }

    private fun callBluetoothDevices(am: android.media.AudioManager) =
        (if (Build.VERSION.SDK_INT >= 31) am.availableCommunicationDevices
        else am.getDevices(android.media.AudioManager.GET_DEVICES_OUTPUTS).toList())
            .filter { isCallBluetooth(it.type) }

    private fun isWatch(device: android.media.AudioDeviceInfo): Boolean {
        val name = device.productName?.toString()?.lowercase() ?: ""
        return watchNames.any { name.contains(it) }
    }

    private val watchNames = listOf("watch", "часы", "band", "gear s", "gear fit", "amazfit")

    private fun isCallBluetooth(type: Int): Boolean =
        type == android.media.AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
            (Build.VERSION.SDK_INT >= 28 && type == android.media.AudioDeviceInfo.TYPE_HEARING_AID) ||
            (Build.VERSION.SDK_INT >= 31 && type == android.media.AudioDeviceInfo.TYPE_BLE_HEADSET)

    // Канал Bluetooth, который открыли мы сами (Android 11 и старше, когда
    // звонка в системной службе нет). После разговора его надо закрыть.
    private var ownBluetoothChannel = false

    @Suppress("DEPRECATION")
    private fun closeOwnBluetoothChannel() {
        if (!ownBluetoothChannel) return
        ownBluetoothChannel = false
        try {
            val am = getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
            am.isBluetoothScoOn = false
            am.stopBluetoothSco()
        } catch (_: Exception) {}
    }

    // Перевести разговор: "bluetooth" или "phone" (динамик у уха либо
    // проводные наушники, даже если Bluetooth подключён).
    @Suppress("DEPRECATION")
    private fun setAudioRoute(callId: String?, route: String): Boolean {
        val bluetooth = route == "bluetooth"
        val viaTelecom = try {
            val call = if (callId == null || Build.VERSION.SDK_INT < Build.VERSION_CODES.O) null
            else CallkitConnection.find(callId)
            val mask = call?.callAudioState?.supportedRouteMask ?: 0
            if (call == null || (bluetooth && (mask and CallAudioState.ROUTE_BLUETOOTH) == 0)) {
                false
            } else {
                call.setAudioRoute(
                    if (bluetooth) CallAudioState.ROUTE_BLUETOOTH
                    else CallAudioState.ROUTE_WIRED_OR_EARPIECE
                )
                true
            }
        } catch (_: Exception) {
            false
        }
        val viaAudio = try {
            val am = getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
            if (am.mode != android.media.AudioManager.MODE_IN_COMMUNICATION) {
                am.mode = android.media.AudioManager.MODE_IN_COMMUNICATION
            }
            if (Build.VERSION.SDK_INT >= 31) {
                val device = if (bluetooth) bluetoothDevice(am) else {
                    val all = am.availableCommunicationDevices
                    all.firstOrNull {
                        it.type == android.media.AudioDeviceInfo.TYPE_WIRED_HEADSET ||
                            it.type == android.media.AudioDeviceInfo.TYPE_WIRED_HEADPHONES ||
                            it.type == android.media.AudioDeviceInfo.TYPE_USB_HEADSET
                    } ?: all.firstOrNull {
                        it.type == android.media.AudioDeviceInfo.TYPE_BUILTIN_EARPIECE
                    }
                }
                device != null && am.setCommunicationDevice(device)
            } else if (bluetooth) {
                am.isSpeakerphoneOn = false
                // Если звонком управляет системная служба, канал открывает она.
                if (!viaTelecom && bluetoothDevice(am) != null) {
                    ownBluetoothChannel = true
                    am.startBluetoothSco()
                    am.isBluetoothScoOn = true
                }
                !viaTelecom && ownBluetoothChannel
            } else {
                closeOwnBluetoothChannel()
                am.isSpeakerphoneOn = false
                true
            }
        } catch (_: Exception) {
            false
        }
        return viaTelecom || viaAudio
    }

    // Куда идёт звук и подключён ли Bluetooth — для кнопки в звонке.
    @Suppress("DEPRECATION")
    private fun audioRoutes(callId: String?): Map<String, Any?> {
        val am = getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
        val type = if (Build.VERSION.SDK_INT >= 31) am.communicationDevice?.type else null
        val telecom = telecomRoute(callId)
        val route = when {
            type != null && isCallBluetooth(type) -> "bluetooth"
            type == android.media.AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "speaker"
            type != null -> "phone"
            telecom == "Bluetooth" -> "bluetooth"
            telecom == "громкий динамик" -> "speaker"
            am.isBluetoothScoOn -> "bluetooth"
            am.isSpeakerphoneOn -> "speaker"
            else -> "phone"
        }
        val bluetooth = callBluetoothDevices(am)
        return mapOf(
            "route" to route,
            "bluetooth" to bluetooth.any { !isWatch(it) },
            "onlyWatch" to (bluetooth.isNotEmpty() && bluetooth.all { isWatch(it) })
        )
    }

    // АлХиТех: что сейчас на самом деле со звуком. Нужно, чтобы понять,
    // почему на части телефонов громкая связь не включается.
    private fun audioState(): Map<String, Any?> {
        val am = getSystemService(Context.AUDIO_SERVICE) as android.media.AudioManager
        val out = HashMap<String, Any?>()
        try {
            out["mode"] = when (am.mode) {
                android.media.AudioManager.MODE_NORMAL -> "обычный"
                android.media.AudioManager.MODE_RINGTONE -> "звонок"
                android.media.AudioManager.MODE_IN_CALL -> "разговор"
                android.media.AudioManager.MODE_IN_COMMUNICATION -> "разговор (интернет)"
                else -> "код ${am.mode}"
            }
            @Suppress("DEPRECATION")
            out["speakerphoneOn"] = am.isSpeakerphoneOn
            out["ringerMode"] = when (am.ringerMode) {
                android.media.AudioManager.RINGER_MODE_SILENT -> "без звука"
                android.media.AudioManager.RINGER_MODE_VIBRATE -> "вибрация"
                else -> "обычный"
            }
            out["volumeRing"] = am.getStreamVolume(android.media.AudioManager.STREAM_RING)
            out["volumeRingMax"] = am.getStreamMaxVolume(android.media.AudioManager.STREAM_RING)
            out["volumeCall"] = am.getStreamVolume(android.media.AudioManager.STREAM_VOICE_CALL)
            out["volumeCallMax"] = am.getStreamMaxVolume(android.media.AudioManager.STREAM_VOICE_CALL)
            out["bluetoothOn"] = am.isBluetoothScoOn
            out["wiredHeadset"] = am.getDevices(android.media.AudioManager.GET_DEVICES_OUTPUTS).any {
                it.type == android.media.AudioDeviceInfo.TYPE_WIRED_HEADSET ||
                    it.type == android.media.AudioDeviceInfo.TYPE_WIRED_HEADPHONES
            }
            if (Build.VERSION.SDK_INT >= 31) {
                out["device"] = deviceName(am.communicationDevice?.type)
                out["available"] = am.availableCommunicationDevices.map { deviceName(it.type) }
            }
        } catch (e: Exception) {
            out["error"] = e.toString()
        }
        return out
    }

    private fun deviceName(type: Int?): String = when (type) {
        null -> "нет"
        android.media.AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "громкий динамик"
        android.media.AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> "динамик у уха"
        android.media.AudioDeviceInfo.TYPE_WIRED_HEADSET -> "проводная гарнитура"
        android.media.AudioDeviceInfo.TYPE_WIRED_HEADPHONES -> "проводные наушники"
        android.media.AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> "Bluetooth-гарнитура"
        android.media.AudioDeviceInfo.TYPE_BLE_HEADSET -> "Bluetooth-наушники"
        else -> "тип $type"
    }

    private fun keyguardLocked(): Boolean =
        (getSystemService(Context.KEYGUARD_SERVICE) as android.app.KeyguardManager).isKeyguardLocked

    private fun emitLockState() {
        val over = overLockFlag && keyguardLocked()
        try {
            sysChannel?.invokeMethod("overLock", over)
        } catch (_: Exception) {}
    }

    private fun setOverLock(on: Boolean) {
        overLockFlag = on
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            setShowWhenLocked(on)
            setTurnScreenOn(on)
        }
        emitLockState()
    }

    private val screenReceiver = object : android.content.BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action == Intent.ACTION_SCREEN_OFF) {
                // Экран погас: считаем телефон заблокированным сразу, не ждём,
                // пока блокировка сработает (у неё бывает задержка в секундах).
                if (overLockFlag) {
                    try {
                        sysChannel?.invokeMethod("overLock", true)
                    } catch (_: Exception) {}
                }
                return
            }
            // Экран включили или телефон разблокировали — пересчитать сразу.
            emitLockState()
        }
    }

    // Только нажатие «Принять» на звонке. «Перезвонить» из пропущенного
    // и другие уведомления поверх блокировки ничего не открывают.
    private fun isCallAccept(intent: Intent?): Boolean =
        intent?.action?.contains("CALL_ACCEPT") == true

    private fun showOverLockForCall(intent: Intent?) {
        if (!isCallAccept(intent)) return
        callShownOverLock = false
        setOverLock(true)
        lockHandler.removeCallbacksAndMessages(null)
        lockHandler.postDelayed({
            if (!callShownOverLock) setOverLock(false)
        }, 30_000)
    }

    override fun onNewIntent(intent: Intent) {
        showOverLockForCall(intent)
        super.onNewIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        emitLockState()
    }

    override fun onDestroy() {
        setProximity(false)
        try {
            unregisterReceiver(screenReceiver)
        } catch (_: Exception) {}
        super.onDestroy()
    }

    // АлХиТех: системные настройки для звонков (экран блокировки, батарея, уведомления).
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val eng = provideEngine(applicationContext)
        val channel = MethodChannel(eng.dartExecutor.binaryMessenger, "ru.alchetech/system")
        sysChannel = channel
        val screenFilter = android.content.IntentFilter().apply {
            addAction(Intent.ACTION_USER_PRESENT)
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_SCREEN_OFF)
        }
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(screenReceiver, screenFilter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(screenReceiver, screenFilter)
        }
        showOverLockForCall(intent)
        channel
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "setShowWhenLocked" -> {
                            val on = call.arguments as? Boolean ?: false
                            callShownOverLock = on
                            if (on) {
                                // Звонок идёт: окно звонка можно показывать поверх
                                // блокировки (как в Signal). Переписки при этом
                                // закрывает сам Dart, пока телефон заблокирован.
                                setOverLock(true)
                            } else {
                                lockHandler.removeCallbacksAndMessages(null)
                                setOverLock(false)
                                setProximity(false)
                                closeOwnBluetoothChannel()
                            }
                            result.success(null)
                        }
                        "setProximity" -> {
                            setProximity(call.arguments as? Boolean ?: false)
                            // Сработал ли датчик на самом деле — для отчёта.
                            result.success(proximityLock?.isHeld == true)
                        }
                        "audioState" -> result.success(
                            audioState() + ("telecomRoute" to telecomRoute(call.arguments as? String))
                        )
                        "setSpeaker" -> {
                            val on = call.argument<Boolean>("on") ?: false
                            closeOwnBluetoothChannel()
                            val viaTelecom = setTelecomSpeaker(call.argument<String>("callId"), on)
                            val viaAudio = setSpeaker(on)
                            result.success(viaTelecom || viaAudio)
                        }
                        "setAudioRoute" -> result.success(
                            setAudioRoute(
                                call.argument<String>("callId"),
                                call.argument<String>("route") ?: "phone"
                            )
                        )
                        "audioRoutes" -> result.success(audioRoutes(call.arguments as? String))
                        "overLock" -> result.success(overLockFlag && keyguardLocked())
                        "leaveLockScreen" -> {
                            // Разблокировать телефон: Android покажет ввод пароля.
                            val km = getSystemService(Context.KEYGUARD_SERVICE) as android.app.KeyguardManager
                            if (km.isKeyguardLocked && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                                km.requestDismissKeyguard(this, null)
                            }
                            result.success(km.isKeyguardLocked)
                        }
                        "requestPermission" -> {
                            val permission = when (call.arguments as? String) {
                                "microphone" -> android.Manifest.permission.RECORD_AUDIO
                                // Отдельное разрешение появилось в Android 13.
                                "notifications" -> if (Build.VERSION.SDK_INT >= 33) {
                                    android.Manifest.permission.POST_NOTIFICATIONS
                                } else null
                                else -> null
                            }
                            if (permission != null) requestPermissions(arrayOf(permission), 4711)
                            result.success(null)
                        }
                        "isIgnoringBatteryOptimizations" -> {
                            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
                            result.success(pm.isIgnoringBatteryOptimizations(packageName))
                        }
                        "requestIgnoreBatteryOptimizations" -> {
                            val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
                            intent.data = Uri.parse("package:$packageName")
                            startActivity(intent)
                            result.success(null)
                        }
                        "openNotificationSettings" -> {
                            val intent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                            intent.putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                            startActivity(intent)
                            result.success(null)
                        }
                        "isPackageInstalled" -> {
                            val pkg = call.arguments as? String ?: ""
                            val installed = try {
                                packageManager.getPackageInfo(pkg, 0)
                                true
                            } catch (e: Exception) {
                                false
                            }
                            result.success(installed)
                        }
                        "launchPackage" -> {
                            val pkg = call.arguments as? String ?: ""
                            val intent = packageManager.getLaunchIntentForPackage(pkg)
                            if (intent != null) startActivity(intent)
                            result.success(intent != null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (e: Exception) {
                    result.error("ALCHETECH", e.message, null)
                }
            }
    }


    override fun provideFlutterEngine(context: Context): FlutterEngine? {
        return provideEngine(getApplicationContext())
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        // do nothing, because the engine was been configured in provideEngine
    }

    // Prevent Flutter engine gets destroyed on back button close.
    override fun createFlutterFragment(): FlutterFragment =
        super.createFlutterFragment().apply {
            arguments?.putBoolean("destroy_engine_with_fragment", false)
        }

    companion object {
        var engine: FlutterEngine? = null
        fun provideEngine(context: Context): FlutterEngine {
            val eng = engine ?: FlutterEngine(context, emptyArray(), true, false).also {
                // АлХиТех: состояние телефона доступно и без открытого окна.
                SystemState.register(context, it.dartExecutor.binaryMessenger)
                SystemState.prepareCallPhotos(context)
            }
            engine = eng
            return eng
        }

        // Make push services run in the same engine.
        // https://codeberg.org/UnifiedPush/flutter-connector/src/branch/main/unifiedpush_android/android/src/main/kotlin/org/unifiedpush/flutter/connector/UnifiedPushService.kt#L17-L32
        fun provideRunningEngine(context: Context): FlutterEngine {
            var eng = engine
            if (eng == null) {
                eng = provideEngine(context)
                eng.getLocalizationPlugin().sendLocalesToFlutter(
                    context.getResources().getConfiguration())
                eng.getDartExecutor().executeDartEntrypoint(
                    DartEntrypoint.createDefault())
            }
            return eng
        }
    }
}
