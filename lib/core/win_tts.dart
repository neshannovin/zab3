import 'dart:async';
import 'dart:ffi';
import 'package:ffi/ffi.dart';
import 'applog.dart';

/// Windows text-to-speech through SAPI 5 (ISpVoice) using plain dart:ffi.
/// No plugin DLL is involved, so nothing can crash the app at start-up and
/// no native thread ever talks to Flutter channels.
///
/// ISpVoice vtable (sapi.h): IUnknown 0-2, ISpNotifySource 3-9,
/// ISpEventSource 10-12, then SetOutput 13 ... Speak 20, SetRate 28,
/// SetVolume 30, WaitUntilDone 32.
class WinTts {
  static Pointer<Void> _voice = nullptr;
  static bool _tried = false;
  static int _token = 0;
  static Pointer<Utf16> _buf = nullptr;

  static const _spfAsync = 1, _spfPurge = 2, _spfXml = 8;

  static Pointer<Uint8> _guid(int d1, int d2, int d3, List<int> d4) {
    final p = calloc<Uint8>(16);
    final bd = p.cast<Uint32>();
    bd[0] = d1;
    final w = (p + 4).cast<Uint16>();
    w[0] = d2;
    w[1] = d3;
    for (var i = 0; i < 8; i++) {
      p[8 + i] = d4[i];
    }
    return p;
  }

  static Pointer<Void> _fn(int index) {
    final vtbl = _voice.cast<Pointer<Pointer<Void>>>().value;
    return vtbl[index];
  }

  static bool get available => _ensure();

  static bool _ensure() {
    if (_voice != nullptr) return true;
    if (_tried) return false;
    _tried = true;
    try {
      final ole = DynamicLibrary.open('ole32.dll');
      final coInit = ole.lookupFunction<Int32 Function(Pointer<Void>, Uint32), int Function(Pointer<Void>, int)>('CoInitializeEx');
      final coCreate = ole.lookupFunction<
          Int32 Function(Pointer<Uint8>, Pointer<Void>, Uint32, Pointer<Uint8>, Pointer<Pointer<Void>>),
          int Function(Pointer<Uint8>, Pointer<Void>, int, Pointer<Uint8>, Pointer<Pointer<Void>>)>('CoCreateInstance');
      final hr0 = coInit(nullptr, 0x2); // COINIT_APARTMENTTHREADED (S_FALSE / RPC_E_CHANGED_MODE are fine)
      // CLSID_SpVoice {96749377-3391-11D2-9EE3-00C04F797396}
      final clsid = _guid(0x96749377, 0x3391, 0x11D2, [0x9E, 0xE3, 0x00, 0xC0, 0x4F, 0x79, 0x73, 0x96]);
      // IID_ISpVoice {6C44DF74-72B9-4992-A1EC-EF996E0422D4}
      final iid = _guid(0x6C44DF74, 0x72B9, 0x4992, [0xA1, 0xEC, 0xEF, 0x99, 0x6E, 0x04, 0x22, 0xD4]);
      final out = calloc<Pointer<Void>>();
      final hr = coCreate(clsid, nullptr, 0x17 /* CLSCTX_ALL */, iid, out);
      if (hr == 0 && out.value != nullptr) _voice = out.value;
      calloc.free(clsid);
      calloc.free(iid);
      calloc.free(out);
      AppLog.w('WinTts init: CoInitializeEx=0x${(hr0 & 0xFFFFFFFF).toRadixString(16)} CoCreateInstance=0x${(hr & 0xFFFFFFFF).toRadixString(16)}');
    } catch (e) {
      AppLog.w('WinTts init failed: $e');
    }
    return _voice != nullptr;
  }

  static int _speakRaw(Pointer<Utf16> text, int flags) {
    final f = _fn(20).cast<NativeFunction<Int32 Function(Pointer<Void>, Pointer<Utf16>, Uint32, Pointer<Uint32>)>>().asFunction<
        int Function(Pointer<Void>, Pointer<Utf16>, int, Pointer<Uint32>)>();
    return f(_voice, text, flags, nullptr);
  }

  static void _setRate(int r) {
    final f = _fn(28).cast<NativeFunction<Int32 Function(Pointer<Void>, Int32)>>().asFunction<int Function(Pointer<Void>, int)>();
    f(_voice, r);
  }

  static int _waitDone(int ms) {
    final f = _fn(32).cast<NativeFunction<Int32 Function(Pointer<Void>, Uint32)>>().asFunction<int Function(Pointer<Void>, int)>();
    return f(_voice, ms);
  }

  static String _xmlEscape(String s) => s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;');

  static void _freeBuf() {
    if (_buf != nullptr) {
      calloc.free(_buf);
      _buf = nullptr;
    }
  }

  /// Speaks [text] and completes when speech ends (or is interrupted).
  /// [rate] uses the app scale (0.45 = normal, 0.25 = slow).
  static Future<bool> speak(String text, {double rate = 0.45, bool british = false}) async {
    if (!_ensure()) return false;
    final my = ++_token;
    try {
      _speakRaw(nullptr, _spfAsync | _spfPurge);
      _freeBuf();
      _setRate(((rate - 0.45) * 20).round().clamp(-10, 10));
      final lang = british ? '809' : '409';
      final xml = '<voice optional="Language=$lang">${_xmlEscape(text)}</voice>';
      _buf = xml.toNativeUtf16(allocator: calloc);
      var hr = _speakRaw(_buf, _spfAsync | _spfPurge | _spfXml);
      if (hr < 0) {
        _freeBuf();
        _buf = text.toNativeUtf16(allocator: calloc);
        hr = _speakRaw(_buf, _spfAsync | _spfPurge);
      }
      if (hr < 0) {
        AppLog.w('WinTts speak failed 0x${(hr & 0xFFFFFFFF).toRadixString(16)}');
        return false;
      }
      final deadline = DateTime.now().add(Duration(seconds: 8 + text.length ~/ 6));
      while (my == _token && DateTime.now().isBefore(deadline)) {
        await Future.delayed(const Duration(milliseconds: 90));
        if (my != _token) break;
        if (_waitDone(0) == 0) break; // S_OK = finished, S_FALSE = still speaking
      }
      return true;
    } catch (e) {
      AppLog.w('WinTts speak error: $e');
      return false;
    } finally {
      if (my == _token) _freeBuf();
    }
  }

  static void stop() {
    _token++;
    if (_voice == nullptr) return;
    try {
      _speakRaw(nullptr, _spfAsync | _spfPurge);
    } catch (_) {}
  }
}
