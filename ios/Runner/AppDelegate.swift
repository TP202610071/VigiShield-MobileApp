import AVFoundation
import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Antes de terminar de arrancar, para no perder la notificación que abrió la app.
    PushNativo.compartido.alArrancar()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "PushNativo") as FlutterPluginRegistrar? {
      PushNativo.register(with: registrar)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "GrabadoraAudio") as FlutterPluginRegistrar? {
      GrabadoraAudio.register(with: registrar)
    }
  }
}

// MARK: - Notificaciones push por APNs directo (sin Firebase)

/// Canal "vigishield/push" con Dart:
/// - pedirPermisoYToken: pide permiso y devuelve el token de APNs en
///   hexadecimal (null si el usuario no lo dio).
/// - estadoPermiso: "concedido", "denegado" o "sin_decidir".
/// - entorno: "sandbox" (compilada desde Xcode) o "produccion" (TestFlight y
///   App Store). APNs tiene un servidor para cada uno.
/// - eventoInicial: el evento de la notificación que abrió la app, si hubo.
/// - Hacia Dart: tokenRenovado(token) y abrirEvento(id).
///
/// Va en este archivo para no tener que agregar uno nuevo al proyecto de Xcode.
final class PushNativo: NSObject, FlutterPlugin, UNUserNotificationCenterDelegate {
  static let compartido = PushNativo()

  private var canal: FlutterMethodChannel?
  private var token: String?
  private var eventoPendiente: String?
  private var esperandoToken: [FlutterResult] = []

  func alArrancar() {
    UNUserNotificationCenter.current().delegate = self
  }

  static func register(with registrar: FlutterPluginRegistrar) {
    let yo = compartido
    let canal = FlutterMethodChannel(name: "vigishield/push", binaryMessenger: registrar.messenger())
    yo.canal = canal
    registrar.addMethodCallDelegate(yo, channel: canal)
    // Así FlutterAppDelegate le reenvía el token de APNs.
    registrar.addApplicationDelegate(yo)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "plataforma":
      result("ios")
    case "entorno":
      result(PushNativo.entorno())
    case "eventoInicial":
      result(eventoPendiente)
      eventoPendiente = nil
    case "estadoPermiso":
      UNUserNotificationCenter.current().getNotificationSettings { ajustes in
        let estado: String
        switch ajustes.authorizationStatus {
        case .authorized, .provisional, .ephemeral: estado = "concedido"
        case .denied: estado = "denegado"
        default: estado = "sin_decidir"
        }
        DispatchQueue.main.async { result(estado) }
      }
    case "pedirPermisoYToken":
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { concedido, _ in
        DispatchQueue.main.async {
          guard concedido else {
            result(nil)
            return
          }
          if let token = self.token {
            result(token)
            return
          }
          self.esperandoToken.append(result)
          UIApplication.shared.registerForRemoteNotifications()
        }
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: Token de APNs (lo reenvía FlutterAppDelegate)

  func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
    let cambio = token != nil && token != hex
    token = hex
    esperandoToken.forEach { $0(hex) }
    esperandoToken.removeAll()
    if cambio { canal?.invokeMethod("tokenRenovado", arguments: hex) }
  }

  func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
    esperandoToken.forEach { $0(FlutterError(code: "apns", message: error.localizedDescription, details: nil)) }
    esperandoToken.removeAll()
  }

  // MARK: UNUserNotificationCenterDelegate

  /// Con la app abierta también se muestra (por defecto iOS la escondería).
  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .list, .sound])
  }

  /// Se tocó la notificación: se abre el evento.
  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    if let id = response.notification.request.content.userInfo["eventId"] as? String {
      // Se guarda por si Dart aún no escucha (app abierta en frío por el toque).
      eventoPendiente = id
      canal?.invokeMethod("abrirEvento", arguments: id)
    }
    completionHandler()
  }

  /// Las apps de TestFlight y App Store no traen embedded.mobileprovision y usan
  /// producción; las instaladas desde Xcode lo traen con aps-environment development.
  private static func entorno() -> String {
    guard let ruta = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
          let datos = try? Data(contentsOf: URL(fileURLWithPath: ruta)),
          let texto = String(data: datos, encoding: .isoLatin1) else { return "produccion" }
    let limpio = texto.components(separatedBy: .whitespacesAndNewlines).joined()
    return limpio.contains("<key>aps-environment</key><string>development</string>") ? "sandbox" : "produccion"
  }
}

// MARK: - Prueba interna: grabación de audio (Herramientas de desarrollador)

/// Canal "vigishield/grabadora" (igual que en Android): iniciar → ruta,
/// detener → ruta, estado → {grabando, ruta, desdeMs, error}.
///
/// Graba .m4a (AAC mono) en Documents/utilities/multimedia dentro del sandbox de la
/// app. Sigue con la app minimizada gracias a UIBackgroundModes=audio y a la
/// sesión de audio activa; iOS no pide notificación, pero muestra su propio
/// indicador de micrófono (punto naranja / isla), que no depende de la app.
final class GrabadoraAudio: NSObject, FlutterPlugin, AVAudioRecorderDelegate {
  static let compartido = GrabadoraAudio()

  private var grabadora: AVAudioRecorder?
  private var ruta: String?
  private var desdeMs: Int64 = 0
  private var ultimoError: String?
  private var categoriaAnterior: AVAudioSession.Category?
  private var modoAnterior: AVAudioSession.Mode?
  private var opcionesAnteriores: AVAudioSession.CategoryOptions = []

  static func register(with registrar: FlutterPluginRegistrar) {
    let canal = FlutterMethodChannel(name: "vigishield/grabadora", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(compartido, channel: canal)
    compartido.observar()
    compartido.moverCarpetaAnterior()
  }

  private var pausadaPorInterrupcion = false

  /// Llamadas, Siri y alarmas interrumpen la sesión de audio: iOS pausa la
  /// grabación y aquí se reanuda al terminar (el archivo sigue siendo uno solo).
  /// Si la app se va a cerrar, se cierra el archivo para que quede reproducible.
  private func observar() {
    let nc = NotificationCenter.default
    nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
      guard let self = self, let g = self.grabadora,
            let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
            let tipo = AVAudioSession.InterruptionType(rawValue: raw) else { return }
      switch tipo {
      case .began:
        self.pausadaPorInterrupcion = true
      case .ended:
        guard self.pausadaPorInterrupcion else { return }
        self.pausadaPorInterrupcion = false
        try? AVAudioSession.sharedInstance().setActive(true)
        if !g.isRecording && !g.record() {
          self.ultimoError = "La grabación no pudo seguir después de una interrupción"
        }
      @unknown default: break
      }
    }
    // Otro reproductor de la app (video, alarma) puede cambiar la categoría de
    // la sesión: se vuelve a poner la de grabar mientras haya una grabación.
    nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
      guard let self = self, let g = self.grabadora else { return }
      let sesion = AVAudioSession.sharedInstance()
      if sesion.category != .playAndRecord {
        try? sesion.setCategory(.playAndRecord, mode: .default,
                                options: [.mixWithOthers, .defaultToSpeaker, .allowBluetooth])
        try? sesion.setActive(true)
      }
      if !g.isRecording && !self.pausadaPorInterrupcion { _ = g.record() }
    }
    nc.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
      self?.detener()
    }
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "iniciar":
      let args = call.arguments as? [String: Any]
      iniciar(maxSegundos: (args?["maxSegundos"] as? NSNumber)?.doubleValue, result)
    case "detener":
      let r = ruta
      detener()
      result(r)
    case "estado":
      let e: [String: Any] = [
        // En pausa por una llamada sigue contando como grabación en curso.
        "grabando": grabadora != nil,
        "ruta": ruta as Any,
        "desdeMs": desdeMs,
        "error": ultimoError as Any,
        "maxSegundos": maxSegundos as Any,
      ]
      result(e)
    default: result(FlutterMethodNotImplemented)
    }
  }

  /// Carpeta dentro de Documents; en Archivos se ve como VigiShield/utilities/multimedia.
  private static let carpeta = "utilities/multimedia"
  private var maxSegundos: Double?
  private var vigilante: Timer?

  /// Detiene la grabación al llegar al máximo. Cuenta el audio grabado
  /// (`currentTime`), así que las pausas por llamadas no consumen tiempo.
  private func vigilarMaximo() {
    vigilante?.invalidate()
    vigilante = nil
    guard let max = maxSegundos else { return }
    let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
      guard let self = self, let g = self.grabadora, g.currentTime >= max else { return }
      self.detener()
    }
    RunLoop.main.add(t, forMode: .common)
    vigilante = t
  }

  /// Los builds anteriores grababan en Documents/grabaciones_audio: pasa esos
  /// archivos a la carpeta nueva y borra la vieja solo si quedó vacía.
  private func moverCarpetaAnterior() {
    let fm = FileManager.default
    let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let vieja = docs.appendingPathComponent("grabaciones_audio", isDirectory: true)
    guard let archivos = try? fm.contentsOfDirectory(at: vieja, includingPropertiesForKeys: nil) else { return }
    let nueva = docs.appendingPathComponent(Self.carpeta, isDirectory: true)
    try? fm.createDirectory(at: nueva, withIntermediateDirectories: true)
    for a in archivos {
      try? fm.moveItem(at: a, to: nueva.appendingPathComponent(a.lastPathComponent))
    }
    if let quedan = try? fm.contentsOfDirectory(atPath: vieja.path), quedan.isEmpty {
      try? fm.removeItem(at: vieja)
    }
  }

  private func iniciar(maxSegundos: Double?, _ result: @escaping FlutterResult) {
    if let g = grabadora, g.isRecording { result(ruta); return }
    let sesion = AVAudioSession.sharedInstance()
    sesion.requestRecordPermission { ok in
      DispatchQueue.main.async {
        guard ok else {
          result(FlutterError(code: "sin_permiso", message: "Sin permiso de micrófono", details: nil))
          return
        }
        do {
          self.categoriaAnterior = sesion.category
          self.modoAnterior = sesion.mode
          self.opcionesAnteriores = sesion.categoryOptions
          try sesion.setCategory(.playAndRecord, mode: .default,
                                 options: [.mixWithOthers, .defaultToSpeaker, .allowBluetooth])
          try sesion.setActive(true)
          let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
          let dir = docs.appendingPathComponent(Self.carpeta, isDirectory: true)
          try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
          let f = DateFormatter()
          f.locale = Locale(identifier: "en_US_POSIX")
          f.dateFormat = "yyyyMMdd_HHmmss"
          let url = dir.appendingPathComponent("audio_\(f.string(from: Date())).m4a")
          let ajustes: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 96000,
          ]
          let g = try AVAudioRecorder(url: url, settings: ajustes)
          g.delegate = self
          guard g.record() else { throw NSError(domain: "grabadora", code: 1) }
          self.grabadora = g
          self.ruta = url.path
          self.desdeMs = Int64(Date().timeIntervalSince1970 * 1000)
          self.ultimoError = nil
          self.maxSegundos = maxSegundos
          self.vigilarMaximo()
          result(url.path)
        } catch {
          self.ultimoError = "No se pudo iniciar la grabación: \(error.localizedDescription)"
          self.restaurarSesion()
          result(FlutterError(code: "no_inicia", message: self.ultimoError, details: nil))
        }
      }
    }
  }

  private func detener() {
    vigilante?.invalidate()
    vigilante = nil
    grabadora?.stop()
    grabadora = nil
    pausadaPorInterrupcion = false
    restaurarSesion()
  }

  private func restaurarSesion() {
    let sesion = AVAudioSession.sharedInstance()
    if let c = categoriaAnterior {
      try? sesion.setCategory(c, mode: modoAnterior ?? .default, options: opcionesAnteriores)
    }
    categoriaAnterior = nil
  }

  func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
    ultimoError = "Error al grabar: \(error?.localizedDescription ?? "desconocido")"
    detener()
  }
}
