package com.vigishield.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.MediaRecorder
import android.os.Build
import android.os.IBinder
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * Prueba interna (Herramientas de desarrollador): graba audio del micrófono a un
 * .m4a en la carpeta propia de la app, y sigue grabando con la app minimizada.
 *
 * Android solo deja usar el micrófono en segundo plano desde un servicio en
 * primer plano de tipo «microphone», y ese servicio está obligado a tener una
 * notificación. Va en un canal de importancia mínima: sin sonido, sin ícono en la
 * barra de estado y plegada al final del panel (en Android 13+ ni aparece si la
 * app no tiene permiso de notificaciones; en cualquier versión se puede apagar
 * el canal «Grabadora (pruebas)» desde los ajustes de la app). El indicador verde
 * de micrófono del sistema sí aparece siempre: eso no depende de la app.
 *
 * Canal "vigishield/grabadora": iniciar → ruta del archivo, detener → ruta,
 * estado → {grabando, ruta, desdeMs}.
 */
object GrabadoraAudio {
    fun conectar(context: Context, messenger: BinaryMessenger) {
        MethodChannel(messenger, "vigishield/grabadora").setMethodCallHandler { call, result ->
            when (call.method) {
                "iniciar" -> {
                    if (GrabadoraAudioService.grabando) {
                        result.success(GrabadoraAudioService.ruta)
                        return@setMethodCallHandler
                    }
                    val dir = File(context.getExternalFilesDir(null) ?: context.filesDir, "grabaciones_audio")
                    dir.mkdirs()
                    val nombre = "audio_" + SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(Date()) + ".m4a"
                    val archivo = File(dir, nombre)
                    val intent = Intent(context, GrabadoraAudioService::class.java)
                        .putExtra(GrabadoraAudioService.EXTRA_RUTA, archivo.absolutePath)
                    try {
                        context.startForegroundService(intent) // minSdk 26
                        result.success(archivo.absolutePath)
                    } catch (e: Exception) {
                        result.error("no_inicia", e.message, null)
                    }
                }
                "detener" -> {
                    val ruta = GrabadoraAudioService.ruta
                    context.stopService(Intent(context, GrabadoraAudioService::class.java))
                    result.success(ruta)
                }
                "estado" -> result.success(mapOf(
                    "grabando" to GrabadoraAudioService.grabando,
                    "ruta" to GrabadoraAudioService.ruta,
                    "desdeMs" to GrabadoraAudioService.desdeMs,
                    "error" to GrabadoraAudioService.ultimoError,
                ))
                else -> result.notImplemented()
            }
        }
    }
}

class GrabadoraAudioService : Service() {
    companion object {
        const val EXTRA_RUTA = "ruta"
        private const val CANAL = "grabadora_pruebas"
        private const val ID_NOTIF = 7301

        @Volatile var grabando = false
        @Volatile var ruta: String? = null
        /** Inicio de la grabación (epoch ms) para mostrar el tiempo en la app. */
        @Volatile var desdeMs: Long = 0
        @Volatile var ultimoError: String? = null
    }

    private var grabadora: MediaRecorder? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val destino = intent?.getStringExtra(EXTRA_RUTA)
        // El sistema reinició el servicio sin datos (la app murió): no hay nada que seguir.
        if (destino == null || grabadora != null) {
            if (grabadora == null) stopSelf()
            return START_NOT_STICKY
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                startForeground(ID_NOTIF, notificacion(), ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
            } else {
                startForeground(ID_NOTIF, notificacion())
            }
        } catch (e: Exception) {
            ultimoError = "No se pudo usar el micrófono en segundo plano: ${e.message}"
            stopSelf()
            return START_NOT_STICKY
        }
        try {
            val r = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) MediaRecorder(this) else @Suppress("DEPRECATION") MediaRecorder()
            r.setAudioSource(MediaRecorder.AudioSource.MIC)
            r.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
            r.setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
            r.setAudioSamplingRate(44100)
            r.setAudioChannels(1)
            r.setAudioEncodingBitRate(96_000) // ~43 MB por hora
            r.setOutputFile(destino)
            r.prepare()
            r.start()
            grabadora = r
            ruta = destino
            desdeMs = System.currentTimeMillis()
            grabando = true
            ultimoError = null
        } catch (e: Exception) {
            ultimoError = "No se pudo iniciar la grabación: ${e.message}"
            grabando = false
            stopSelf()
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        try {
            grabadora?.stop()
        } catch (_: Exception) {
            // Menos de ~1 s grabado: MediaRecorder no cierra el archivo; se borra.
            ruta?.let { File(it).delete() }
        }
        grabadora?.release()
        grabadora = null
        grabando = false
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }

    private fun notificacion(): Notification {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (nm.getNotificationChannel(CANAL) == null) {
            nm.createNotificationChannel(NotificationChannel(CANAL, "Grabadora (pruebas)", NotificationManager.IMPORTANCE_MIN).apply {
                setSound(null, null)
                enableVibration(false)
                enableLights(false)
                setShowBadge(false)
                lockscreenVisibility = Notification.VISIBILITY_SECRET
            })
        }
        return Notification.Builder(this, CANAL)
            .setSmallIcon(R.drawable.ic_notificacion)
            .setContentTitle("VigiShield")
            .setVisibility(Notification.VISIBILITY_SECRET)
            .setOngoing(true)
            .setShowWhen(false)
            .build()
    }
}
