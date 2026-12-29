import 'package:flutter/foundation.dart';
import 'package:go_router/go_router.dart';
import '../core/modo_app.dart';
import '../screens/grabaciones/grabaciones_screen.dart';
import '../providers/auth_provider.dart';
import '../screens/splash_screen.dart';
import '../screens/auth/login_screen.dart';
import '../screens/auth/register_screen.dart';
import '../screens/auth/reset_password_screen.dart';
import '../screens/auth/accept_invitation_screen.dart';
import '../screens/settings/users_screen.dart';
import '../screens/main_shell.dart';
import '../screens/dashboard/dashboard_screen.dart';
import '../screens/camera/camera_screen.dart';
import '../screens/history/history_screen.dart';
import '../screens/history/event_detail_screen.dart';
import '../screens/settings/settings_screen.dart';
import '../screens/settings/profile_screen.dart';
import '../screens/settings/developer_screen.dart';
import '../screens/settings/mis_camaras_screen.dart';
import '../screens/settings/camera_setup_screen.dart';
import '../screens/settings/elegir_camara_screen.dart';
import '../screens/settings/zone_editor_screen.dart';
import '../screens/settings/faces_screen.dart';
import '../screens/settings/face_enrollment_screen.dart';

GoRouter createRouter(AuthProvider authProvider) => GoRouter(
      initialLocation: '/splash',
      refreshListenable: Listenable.merge([authProvider, ModoApp.instance]),
      redirect: (context, state) {
        final auth = authProvider.state;
        final path = state.uri.path;

        if (auth == AuthState.initial || path == '/splash') return null;

        // Restablecer contraseña y aceptar invitación llegan por enlace de correo
        // y deben abrirse SIN sesión: es justo cuando no se puede iniciar sesión.
        // Tampoco se expulsa de ellas a quien sí la tenga (puede estar aceptando
        // una invitación a otra vivienda desde un teléfono ya usado).
        const linkPaths = ['/reset-password', '/invitacion'];
        if (linkPaths.contains(path)) return null;

        final publicPaths = ['/login', '/register'];
        final isAuth = auth == AuthState.authenticated;

        if (!isAuth && !publicPaths.contains(path)) return '/login';
        if (isAuth && publicPaths.contains(path)) return '/dashboard';
        // Modo simple (familia, sin IA): sin Inicio ni Historial; la primera es Cámara.
        if (isAuth && ModoApp.instance.soloVideo && (path == '/dashboard' || path.startsWith('/history'))) {
          return '/camera';
        }

        return null;
      },
      routes: [
        GoRoute(path: '/splash', builder: (ctx, st) => const SplashScreen()),
        GoRoute(path: '/login', builder: (ctx, st) => const LoginScreen()),
        GoRoute(path: '/register', builder: (ctx, st) => const RegisterScreen()),

        // Destinos de los enlaces que enviamos por correo.
        GoRoute(
          path: '/reset-password',
          builder: (ctx, st) =>
              ResetPasswordScreen(token: st.uri.queryParameters['token'] ?? ''),
        ),
        GoRoute(
          path: '/invitacion',
          builder: (ctx, st) =>
              AcceptInvitationScreen(token: st.uri.queryParameters['token'] ?? ''),
        ),

        GoRoute(
          path: '/settings/users',
          builder: (ctx, st) => const UsersScreen(),
        ),

        // Profile + hidden developer tools (outside shell — full-screen pages)
        GoRoute(path: '/profile', builder: (ctx, st) => const ProfileScreen()),
        GoRoute(
          path: '/settings/developer',
          builder: (ctx, st) => const DeveloperScreen(),
        ),

        // Camera management (outside shell so the app bar works independently)
        GoRoute(
          path: '/settings/cameras',
          builder: (ctx, st) => const MisCamarasScreen(), // antes: CamerasListScreen
        ),
        GoRoute(
          path: '/settings/cameras/add',
          builder: (ctx, st) => const CameraSetupScreen(),
        ),
        // Elegir qué cámara agregar (IP o este celular). Antes de '/:id'.
        GoRoute(
          path: ElegirCamaraScreen.ruta,
          builder: (ctx, st) => const ElegirCamaraScreen(),
        ),
        GoRoute(
          path: '/settings/cameras/:id',
          builder: (ctx, st) =>
              CameraSetupScreen(cameraId: st.pathParameters['id']),
        ),
        GoRoute(
          path: '/settings/cameras/:id/zones',
          builder: (ctx, st) => ZoneEditorScreen(
              cameraId: st.pathParameters['id']!,
              // ?intro=1: recién creada; explica para qué sirven las zonas.
              intro: st.uri.queryParameters['intro'] == '1'),
        ),
        GoRoute(
          path: '/settings/faces',
          builder: (ctx, st) => const FacesScreen(),
        ),
        GoRoute(
          path: '/settings/faces/enroll',
          builder: (ctx, st) =>
              FaceEnrollmentScreen(personName: st.extra as String? ?? ''),
        ),

        StatefulShellRoute.indexedStack(
          builder: (ctx, st, nav) => MainShell(navigationShell: nav),
          branches: [
            StatefulShellBranch(routes: [
              GoRoute(
                  path: '/dashboard',
                  builder: (ctx, st) => const DashboardScreen()),
            ]),
            StatefulShellBranch(routes: [
              GoRoute(
                  path: '/camera',
                  builder: (ctx, st) => const CameraScreen()),
            ]),
            StatefulShellBranch(routes: [
              GoRoute(
                path: '/history',
                builder: (ctx, st) => const HistoryScreen(),
                routes: [
                  GoRoute(
                    path: ':id',
                    builder: (ctx, st) =>
                        EventDetailScreen(eventId: st.pathParameters['id']!),
                  ),
                ],
              ),
            ]),
            StatefulShellBranch(routes: [
              GoRoute(
                  path: '/settings',
                  builder: (ctx, st) => const SettingsScreen()),
            ]),
            // Índice 4: solo se muestra si el hogar va por Oracle (ver ModoApp).
            StatefulShellBranch(routes: [
              GoRoute(
                  path: '/grabaciones',
                  builder: (ctx, st) => const GrabacionesScreen()),
            ]),
          ],
        ),
      ],
    );
