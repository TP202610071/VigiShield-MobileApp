#!/bin/sh
# Paso «VigiShield build interno» del target Runner (Build Phases).
#
# Solo con `flutter build ipa|ios --dart-define=VIGISHIELD_INTERNO=true` agrega al
# Info.plist ya compilado lo que necesita la grabadora de audio de pruebas:
#   - UIBackgroundModes = audio: que siga grabando con la app minimizada;
#   - UIFileSharingEnabled / LSSupportsOpeningDocumentsInPlace: ver las
#     grabaciones en la app Archivos (En mi iPhone > VigiShield > utilities > multimedia).
# Sin esa bandera (el build de tienda) no toca nada: Apple rechaza un modo de
# fondo que la app publicada no usa.
#
# Flutter deja las --dart-define en DART_DEFINES (Generated.xcconfig), cada una
# en base64 y separadas por comas. Ojo: archivar desde Xcode usa las de la
# última `flutter build`; para el de tienda, compilar antes sin la bandera.

interno=0
OLDIFS=$IFS
IFS=','
for d in $DART_DEFINES; do
  v=$(printf '%s' "$d" | base64 --decode 2>/dev/null)
  [ "$v" = "VIGISHIELD_INTERNO=true" ] && interno=1
done
IFS=$OLDIFS
[ "$interno" = 1 ] || exit 0

PL="${TARGET_BUILD_DIR}/${INFOPLIST_PATH}"
PB=/usr/libexec/PlistBuddy
[ -f "$PL" ] || { echo "error: no se encontró $PL"; exit 1; }

if ! $PB -c "Print :UIBackgroundModes" "$PL" >/dev/null 2>&1; then
  $PB -c "Add :UIBackgroundModes array" "$PL"
fi
if ! $PB -c "Print :UIBackgroundModes" "$PL" | grep -q "audio"; then
  $PB -c "Add :UIBackgroundModes:0 string audio" "$PL"
fi
$PB -c "Delete :UIFileSharingEnabled" "$PL" >/dev/null 2>&1
$PB -c "Add :UIFileSharingEnabled bool true" "$PL"
$PB -c "Delete :LSSupportsOpeningDocumentsInPlace" "$PL" >/dev/null 2>&1
$PB -c "Add :LSSupportsOpeningDocumentsInPlace bool true" "$PL"
echo "VigiShield: build interno (audio en segundo plano y carpeta visible en Archivos)"
