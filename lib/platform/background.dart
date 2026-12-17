import 'dart:io';

import 'package:flutter/services.dart';

/// Android: EteroTV coming to the front by itself, to receive «Seguir viendo
/// en…» while it is in the background (2.6.1). Android only allows it with
/// the «Display over other apps» permission.
class Background {
  static const _ch = MethodChannel('eterotv/vlc');

  /// EteroTV may come to the front (always true outside Android).
  static Future<bool> canOverlay() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _ch.invokeMethod<bool>('canOverlay') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Opens Android's screen for the permission. False when the device has
  /// none (some TVs, like the Fire TV: the install script grants it by ADB).
  static Future<bool> askOverlay() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _ch.invokeMethod<bool>('askOverlay') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Brings EteroTV to the front.
  static Future<bool> toFront() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _ch.invokeMethod<bool>('toFront') ?? false;
    } catch (_) {
      return false;
    }
  }
}
