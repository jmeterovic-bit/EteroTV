import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

typedef _FindNative = IntPtr Function(Pointer<Utf16>, Pointer<Utf16>);
typedef _FindDart = int Function(Pointer<Utf16>, Pointer<Utf16>);
typedef _PosNative = Int32 Function(IntPtr, IntPtr, Int32, Int32, Int32, Int32, Uint32);
typedef _PosDart = int Function(int, int, int, int, int, int, int);
typedef _HwndNative = Int32 Function(IntPtr);
typedef _HwndDart = int Function(int);
typedef _ShowNative = Int32 Function(IntPtr, Int32);
typedef _ShowDart = int Function(int, int);
typedef _GetLongNative = IntPtr Function(IntPtr, Int32);
typedef _GetLongDart = int Function(int, int);
typedef _SetLongNative = IntPtr Function(IntPtr, Int32, IntPtr);
typedef _SetLongDart = int Function(int, int, int);
typedef _SendNative = IntPtr Function(IntPtr, Uint32, IntPtr, IntPtr);
typedef _SendDart = int Function(int, int, int, int);
typedef _VoidNative = Int32 Function();
typedef _VoidDart = int Function();
typedef _DwmNative = Int32 Function(IntPtr, Uint32, Pointer<Uint32>, Uint32);
typedef _DwmDart = int Function(int, int, Pointer<Uint32>, int);

/// Windows: puts the EteroTV window above VLC (even in full screen) while
/// the "next episode" message is up, and back to normal afterwards.
class WinWindow {
  static int _hwnd() {
    final user32 = DynamicLibrary.open('user32.dll');
    final find = user32.lookupFunction<_FindNative, _FindDart>('FindWindowW');
    final cls = 'FLUTTER_RUNNER_WIN32_WINDOW'.toNativeUtf16();
    final title = 'EteroTV'.toNativeUtf16();
    try {
      return find(cls, title);
    } finally {
      malloc.free(cls);
      malloc.free(title);
    }
  }

  static void _set({required bool top}) {
    if (!Platform.isWindows) return;
    try {
      final hwnd = _hwnd();
      if (hwnd == 0) return;
      final user32 = DynamicLibrary.open('user32.dll');
      final pos = user32.lookupFunction<_PosNative, _PosDart>('SetWindowPos');
      const noMoveNoSizeShow = 0x0002 | 0x0001 | 0x0040;
      if (top) {
        user32.lookupFunction<_ShowNative, _ShowDart>('ShowWindow')(hwnd, 9); // SW_RESTORE
        pos(hwnd, -1, 0, 0, 0, 0, noMoveNoSizeShow); // HWND_TOPMOST
        user32.lookupFunction<_HwndNative, _HwndDart>('SetForegroundWindow')(hwnd);
      } else if (!WinMini.active) {
        // Not while the player is a small window on top: it stays on top.
        pos(hwnd, -2, 0, 0, 0, 0, noMoveNoSizeShow); // HWND_NOTOPMOST
      }
    } catch (_) {
      // Only a convenience: the message still shows in the app.
    }
  }

  static void bringToFront() => _set(top: true);
  static void release() => _set(top: false);
}

final class _Rect extends Struct {
  @Int32()
  external int left;
  @Int32()
  external int top;
  @Int32()
  external int right;
  @Int32()
  external int bottom;
}

final class _MonitorInfo extends Struct {
  @Uint32()
  external int cbSize;
  external _Rect rcMonitor;
  external _Rect rcWork;
  @Uint32()
  external int dwFlags;
}

typedef _RectNative = Int32 Function(IntPtr, Pointer<_Rect>);
typedef _RectDart = int Function(int, Pointer<_Rect>);
typedef _MonNative = IntPtr Function(IntPtr, Uint32);
typedef _MonDart = int Function(int, int);
typedef _MonInfoNative = Int32 Function(IntPtr, Pointer<_MonitorInfo>);
typedef _MonInfoDart = int Function(int, Pointer<_MonitorInfo>);

/// Windows: the player's «small window on top» (2.4.0, Jose: Windows has no
/// picture in picture of its own). The EteroTV window shrinks to a corner of
/// the screen and stays above the other programs; [restore] puts it back
/// where and how big it was.
///
/// 2.6.0 (Jose): only the picture shows, without the window's title bar and
/// borders. It moves by dragging the video and changes size with the mouse
/// wheel (the borders that were used to resize it are gone).
class WinMini {
  static (int, int, int, int)? _saved;
  static bool _wasMaximized = false;
  static int _savedStyle = 0;

  /// The window is small and on top right now.
  static bool get active => _saved != null;

  /// Width of the small window's picture; the height follows the video.
  static const width = 480;

  /// Smallest and largest width the mouse wheel gives it.
  static const minWidth = 240;
  static const maxWidthShare = 0.9;

  static const _gwlStyle = -16;
  static const _wsCaption = 0x00C00000;
  static const _wsThickFrame = 0x00040000;

  /// The window's style without its title bar and borders.
  static int borderlessStyle(int style) => style & ~(_wsCaption | _wsThickFrame);

  /// The height of the picture for [w] with the shape of the video.
  static int heightFor(int w, int videoW, int videoH) {
    final ratio = videoW > 0 && videoH > 0 ? (videoH / videoW).clamp(0.3, 1.5) : 9 / 16;
    return (w * ratio).round();
  }

  /// The new place of a window ([left], [top], [w], [h]) made [factor] times
  /// bigger, keeping its shape and its bottom right corner, and between
  /// [minWidth] and [maxW] wide.
  static (int, int, int, int) scaled(int left, int top, int w, int h, double factor, int maxW) {
    final nw = (w * factor).round().clamp(minWidth, maxW < minWidth ? minWidth : maxW);
    final nh = w > 0 ? (h * nw / w).round() : h;
    final right = left + w;
    final bottom = top + h;
    return (right - nw, bottom - nh, nw, nh);
  }

  /// Windows 11 draws a thin line around windows; none on the small one.
  static void _border(int hwnd, {required bool none}) {
    final v = calloc<Uint32>();
    try {
      final dwm = DynamicLibrary.open('dwmapi.dll');
      v.value = none ? 0xFFFFFFFE : 0xFFFFFFFF; // DWMWA_COLOR_NONE / DEFAULT
      dwm.lookupFunction<_DwmNative, _DwmDart>('DwmSetWindowAttribute')(hwnd, 34, v, 4); // DWMWA_BORDER_COLOR
    } catch (_) {
      // Windows 10 has no such line.
    } finally {
      calloc.free(v);
    }
  }

  /// Shrinks the window to the bottom right of its screen, [width] wide and
  /// with the shape of the video ([videoW] × [videoH]). False if it could not.
  static bool shrink({int videoW = 16, int videoH = 9}) {
    if (!Platform.isWindows || active) return false;
    final r = calloc<_Rect>();
    final m = calloc<_MonitorInfo>();
    try {
      final hwnd = WinWindow._hwnd();
      if (hwnd == 0) return false;
      final user32 = DynamicLibrary.open('user32.dll');
      final zoomed = user32.lookupFunction<_HwndNative, _HwndDart>('IsZoomed')(hwnd) != 0;
      final show = user32.lookupFunction<_ShowNative, _ShowDart>('ShowWindow');
      if (zoomed) show(hwnd, 9); // SW_RESTORE, so the saved size is the normal one
      user32.lookupFunction<_RectNative, _RectDart>('GetWindowRect')(hwnd, r);
      final mon = user32.lookupFunction<_MonNative, _MonDart>('MonitorFromWindow')(hwnd, 2); // NEAREST
      m.ref.cbSize = sizeOf<_MonitorInfo>();
      user32.lookupFunction<_MonInfoNative, _MonInfoDart>('GetMonitorInfoW')(mon, m);
      final work = m.ref.rcWork;
      // No frame: the whole window is the picture.
      const w = width;
      final h = heightFor(width, videoW, videoH);
      const gap = 16;
      _saved = (r.ref.left, r.ref.top, r.ref.right - r.ref.left, r.ref.bottom - r.ref.top);
      _wasMaximized = zoomed;
      final getLong = user32.lookupFunction<_GetLongNative, _GetLongDart>('GetWindowLongPtrW');
      final setLong = user32.lookupFunction<_SetLongNative, _SetLongDart>('SetWindowLongPtrW');
      _savedStyle = getLong(hwnd, _gwlStyle);
      setLong(hwnd, _gwlStyle, borderlessStyle(_savedStyle));
      _border(hwnd, none: true);
      final pos = user32.lookupFunction<_PosNative, _PosDart>('SetWindowPos');
      // HWND_TOPMOST; SWP_FRAMECHANGED | SWP_SHOWWINDOW (the style change takes effect).
      pos(hwnd, -1, work.right - w - gap, work.bottom - h - gap, w, h, 0x0020 | 0x0040);
      return true;
    } catch (_) {
      return false;
    } finally {
      calloc
        ..free(r)
        ..free(m);
    }
  }

  /// Moves the small window with the mouse, as if its title bar was held
  /// (call it when a drag starts on the video).
  static void startDrag() {
    if (!active) return;
    try {
      final hwnd = WinWindow._hwnd();
      if (hwnd == 0) return;
      final user32 = DynamicLibrary.open('user32.dll');
      user32.lookupFunction<_VoidNative, _VoidDart>('ReleaseCapture')();
      // WM_NCLBUTTONDOWN on HTCAPTION: Windows moves it until the button is let go.
      user32.lookupFunction<_SendNative, _SendDart>('SendMessageW')(hwnd, 0x00A1, 2, 0);
    } catch (_) {}
  }

  /// Makes the small window [factor] times bigger (mouse wheel), keeping
  /// the shape of the video and its bottom right corner.
  static void resizeBy(double factor) {
    if (!active) return;
    final r = calloc<_Rect>();
    final m = calloc<_MonitorInfo>();
    try {
      final hwnd = WinWindow._hwnd();
      if (hwnd == 0) return;
      final user32 = DynamicLibrary.open('user32.dll');
      user32.lookupFunction<_RectNative, _RectDart>('GetWindowRect')(hwnd, r);
      final mon = user32.lookupFunction<_MonNative, _MonDart>('MonitorFromWindow')(hwnd, 2);
      m.ref.cbSize = sizeOf<_MonitorInfo>();
      user32.lookupFunction<_MonInfoNative, _MonInfoDart>('GetMonitorInfoW')(mon, m);
      final work = m.ref.rcWork;
      final maxW = ((work.right - work.left) * maxWidthShare).round();
      final (x, y, w, h) = scaled(
        r.ref.left,
        r.ref.top,
        r.ref.right - r.ref.left,
        r.ref.bottom - r.ref.top,
        factor,
        maxW,
      );
      // HWND_TOPMOST; SWP_NOACTIVATE | SWP_SHOWWINDOW.
      user32.lookupFunction<_PosNative, _PosDart>('SetWindowPos')(hwnd, -1, x, y, w, h, 0x0010 | 0x0040);
    } catch (_) {
    } finally {
      calloc
        ..free(r)
        ..free(m);
    }
  }

  /// Back to the size and place it had, with its borders, and no longer
  /// above everything.
  static void restore() {
    final s = _saved;
    if (s == null) return;
    _saved = null;
    try {
      final hwnd = WinWindow._hwnd();
      if (hwnd == 0) return;
      final user32 = DynamicLibrary.open('user32.dll');
      if (_savedStyle != 0) {
        user32.lookupFunction<_SetLongNative, _SetLongDart>('SetWindowLongPtrW')(hwnd, _gwlStyle, _savedStyle);
      }
      _border(hwnd, none: false);
      final pos = user32.lookupFunction<_PosNative, _PosDart>('SetWindowPos');
      pos(hwnd, -2, s.$1, s.$2, s.$3, s.$4, 0x0020 | 0x0040); // HWND_NOTOPMOST, FRAMECHANGED
      if (_wasMaximized) user32.lookupFunction<_ShowNative, _ShowDart>('ShowWindow')(hwnd, 3); // SW_MAXIMIZE
    } catch (_) {}
  }
}
