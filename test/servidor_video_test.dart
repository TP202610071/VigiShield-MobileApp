import 'package:flutter_test/flutter_test.dart';
import 'package:vigishield_mobile_app/data/models/camera_config_model.dart';

Map<String, dynamic> _json([String? servidor]) => {
      'id': 'c1',
      'name': 'Escritorio',
      'streamMode': 'RtmpRelay',
      'hlsViewUrl': 'https://vigishield.app/live/abc/index.m3u8',
      'mediaMtxRtspUrl': 'rtsp://vigishield.app:8554/abc',
      if (servidor != null) 'servidorVideo': servidor,
    };

void main() {
  test('una cámara de un hogar en Oracle no tiene vista IA', () {
    final c = CameraConfigModel.fromJson(_json('oracle'));
    expect(c.servidorVideo, 'oracle');
    expect(c.sinIa, isTrue);
  });

  test('sin el campo (backend viejo o Azure) la IA sigue disponible', () {
    expect(CameraConfigModel.fromJson(_json()).sinIa, isFalse);
    expect(CameraConfigModel.fromJson(_json('azure')).sinIa, isFalse);
  });
}
