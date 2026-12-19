import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';

class BleConstants {
  static const String targetDeviceName = 'ESP32-RC-Receiver';
  // Nordic UART Service UUIDs matching ble_LX7.ino
  static final Guid serviceUuid = Guid('6e400001-b5a3-f393-e0a9-e50e24dcca9e');
  static final Guid rxCharacteristicUuid = Guid('6e400002-b5a3-f393-e0a9-e50e24dcca9e');
  static final Guid txCharacteristicUuid = Guid('6e400003-b5a3-f393-e0a9-e50e24dcca9e');
}

/// Live hardware readiness reported by STM32 over the BLE bridge ('HW:' line, 2 Hz).
class HardwareStatus {
  static const Duration staleAfter = Duration(milliseconds: 2500);

  final bool esp32Connected;
  final bool stm32Alive;
  final bool safetyReady;
  final bool imuOk;
  final bool gyroCalDone;
  final bool magOk;
  final bool tofOk;
  final bool npuOk;
  final bool lcdOk;
  final int? headingDeg;
  final int? tofMm;
  final bool autoCaptureOn;
  final DateTime? lastHwAt;
  final DateTime? lastStmAt;

  const HardwareStatus({
    this.esp32Connected = false,
    this.stm32Alive = false,
    this.safetyReady = false,
    this.imuOk = false,
    this.gyroCalDone = false,
    this.magOk = false,
    this.tofOk = false,
    this.npuOk = false,
    this.lcdOk = false,
    this.headingDeg,
    this.tofMm,
    this.autoCaptureOn = false,
    this.lastHwAt,
    this.lastStmAt,
  });

  bool get hasFreshHw =>
      esp32Connected && lastHwAt != null && DateTime.now().difference(lastHwAt!) <= staleAfter;

  bool get hasFreshStm =>
      esp32Connected && lastStmAt != null && DateTime.now().difference(lastStmAt!) <= staleAfter;

  HardwareStatus copyWith({
    bool? esp32Connected,
    bool? stm32Alive,
    bool? safetyReady,
    bool? imuOk,
    bool? gyroCalDone,
    bool? magOk,
    bool? tofOk,
    bool? npuOk,
    bool? lcdOk,
    int? headingDeg,
    int? tofMm,
    bool? autoCaptureOn,
    DateTime? lastHwAt,
    DateTime? lastStmAt,
  }) {
    return HardwareStatus(
      esp32Connected: esp32Connected ?? this.esp32Connected,
      stm32Alive: stm32Alive ?? this.stm32Alive,
      safetyReady: safetyReady ?? this.safetyReady,
      imuOk: imuOk ?? this.imuOk,
      gyroCalDone: gyroCalDone ?? this.gyroCalDone,
      magOk: magOk ?? this.magOk,
      tofOk: tofOk ?? this.tofOk,
      npuOk: npuOk ?? this.npuOk,
      lcdOk: lcdOk ?? this.lcdOk,
      headingDeg: headingDeg ?? this.headingDeg,
      tofMm: tofMm ?? this.tofMm,
      autoCaptureOn: autoCaptureOn ?? this.autoCaptureOn,
      lastHwAt: lastHwAt ?? this.lastHwAt,
      lastStmAt: lastStmAt ?? this.lastStmAt,
    );
  }
}

class Esp32BleService extends ChangeNotifier {
  Esp32BleService() {
    _hwTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      // Re-evaluate freshness so chips go stale when STM32 packets stop
      if (_connectedDevice != null) {
        notifyListeners();
      }
    });
  }

  Timer? _hwTicker;
  HardwareStatus _hwStatus = const HardwareStatus();

  final List<ScanResult> _scanResults = [];
  BluetoothDevice? _connectedDevice;
  BluetoothCharacteristic? _rxCharacteristic;
  BluetoothCharacteristic? _txCharacteristic;
  StreamSubscription<List<ScanResult>>? _scanSub;
  StreamSubscription<BluetoothConnectionState>? _connSub;
  StreamSubscription<List<int>>? _notifySub;

  bool _isScanning = false;
  bool _isConnecting = false;
  int _negotiatedMtu = 23;
  final List<String> _logs = [];
  final List<String> _telemetryLines = [];
  String _rxNotifyBuffer = '';
  Future<void> _bleWriteChain = Future<void>.value();
  String? _pendingOxyPayload;
  bool _pendingOxyAutoStart = false;
  bool _oxyLoopActive = false;
  String? _lastAck;
  String _l2Status = 'STATE:MANUAL';
  bool _autoCaptureOn = false;

  List<ScanResult> get scanResults => List.unmodifiable(_scanResults);
  BluetoothDevice? get connectedDevice => _connectedDevice;
  bool get isConnected => _connectedDevice != null && _rxCharacteristic != null;
  bool get isScanning => _isScanning;
  bool get isConnecting => _isConnecting;
  List<String> get logs => List.unmodifiable(_logs);
  List<String> get telemetryLines => List.unmodifiable(_telemetryLines);
  String? get lastAck => _lastAck;
  String get l2Status => _l2Status;
  bool get autoCaptureOn => _autoCaptureOn;
  HardwareStatus get hwStatus => _hwStatus;

  void _addLog(String message) {
    final now = DateTime.now();
    final ts = '${now.hour.toString().padLeft(2, '0')}:'
        '${now.minute.toString().padLeft(2, '0')}:'
        '${now.second.toString().padLeft(2, '0')}';
    _logs.insert(0, '[$ts] $message');
    if (_logs.length > 80) {
      _logs.removeLast();
    }
    notifyListeners();
  }

  void _appendTelemetryChunk(String text) {
    _rxNotifyBuffer += text;
    while (_rxNotifyBuffer.contains('\n')) {
      final idx = _rxNotifyBuffer.indexOf('\n');
      final line = _rxNotifyBuffer.substring(0, idx).trim();
      _rxNotifyBuffer = _rxNotifyBuffer.substring(idx + 1);
      if (line.isNotEmpty) {
        _recordTelemetryLine(line);
      }
    }
    // Also surface immediate single-line status if no newline was sent
    if (_rxNotifyBuffer.length > 256) {
      final line = _rxNotifyBuffer.trim();
      _rxNotifyBuffer = '';
      if (line.isNotEmpty) _recordTelemetryLine(line);
    }
    notifyListeners();
  }

  void _recordTelemetryLine(String line) {
    if (line.startsWith('HW:')) {
      _hwStatus = _parseHwStatus(line.substring(3), _hwStatus);
      return;
    }
    if (!line.startsWith('ACK:') && !line.startsWith('ERR:')) {
      _hwStatus = _hwStatus.copyWith(stm32Alive: true, lastStmAt: DateTime.now());
    }
    if (line.startsWith('L2:')) {
      final status = line.substring(3);
      if (status != _l2Status) {
        _addLog('L2 -> $status');
      }
      _l2Status = status;
    } else if (line.startsWith('ACK:CAP=')) {
      _autoCaptureOn = line.substring(8).trim() == '1';
      _lastAck = line;
      _addLog('ESP32 -> $line');
    } else if (line.startsWith('STM:CAP=')) {
      _autoCaptureOn = line.substring(8).trim() == '1';
      _telemetryLines.insert(0, line);
      if (_telemetryLines.length > 100) {
        _telemetryLines.removeLast();
      }
      _addLog('STM32 -> $line');
    } else if (line.startsWith('ACK:') || line.startsWith('ERR:') || line.startsWith('STM:')) {
      _lastAck = line;
      _addLog('ESP32 -> $line');
    } else {
      _telemetryLines.insert(0, line);
      if (_telemetryLines.length > 100) {
        _telemetryLines.removeLast();
      }
    }
  }

  HardwareStatus _parseHwStatus(String payload, HardwareStatus prev) {
    final map = <String, int>{};
    for (final pair in payload.split(',')) {
      final eq = pair.indexOf('=');
      if (eq < 0) continue;
      final key = pair.substring(0, eq).trim();
      final val = int.tryParse(pair.substring(eq + 1).trim());
      if (val != null) map[key] = val;
    }
    final now = DateTime.now();
    final bool? parsedCap = map.containsKey('cap') ? (map['cap'] == 1) : null;
    if (parsedCap != null) {
      _autoCaptureOn = parsedCap;
    }
    return prev.copyWith(
      stm32Alive: true,
      safetyReady: map['rdy'] == 1,
      imuOk: map['imu'] == 1,
      gyroCalDone: map['cal'] == 1,
      magOk: map['mag'] == 1,
      tofOk: map['tof'] == 1,
      npuOk: map['npu'] == 1,
      lcdOk: map['lcd'] == 1,
      headingDeg: map['hdg'],
      tofMm: map['d'],
      autoCaptureOn: parsedCap,
      lastHwAt: now,
      lastStmAt: now,
    );
  }

  void clearTelemetry() {
    _telemetryLines.clear();
    _rxNotifyBuffer = '';
    _l2Status = 'STATE:MANUAL';
    notifyListeners();
  }

  Future<bool> ensurePermissions() async {
    if (Platform.isAndroid) {
      final statuses = await [
        Permission.bluetoothScan,
        Permission.bluetoothConnect,
        Permission.locationWhenInUse,
      ].request();

      final scanOk = statuses[Permission.bluetoothScan]?.isGranted ?? false;
      final connOk = statuses[Permission.bluetoothConnect]?.isGranted ?? false;
      final locOk = statuses[Permission.locationWhenInUse]?.isGranted ?? false;

      if (!scanOk || !connOk) {
        if (!locOk) {
          _addLog('BLE/Location permission denied');
          return false;
        }
      }
    }
    return true;
  }

  Future<void> startScan({bool filterByService = false}) async {
    if (_isScanning) return;
    final ok = await ensurePermissions();
    if (!ok) return;

    _scanResults.clear();
    _isScanning = true;
    notifyListeners();
    _addLog('Scanning for ${BleConstants.targetDeviceName}...');

    await _scanSub?.cancel();
    _scanSub = FlutterBluePlus.scanResults.listen((results) {
      _scanResults
        ..clear()
        ..addAll(results);
      _scanResults.sort((a, b) {
        final aMatch = a.device.platformName == BleConstants.targetDeviceName ? 0 : 1;
        final bMatch = b.device.platformName == BleConstants.targetDeviceName ? 0 : 1;
        if (aMatch != bMatch) return aMatch.compareTo(bMatch);
        return b.rssi.compareTo(a.rssi);
      });
      notifyListeners();
    });

    try {
      await FlutterBluePlus.startScan(
        withServices: filterByService ? [BleConstants.serviceUuid] : const [],
        timeout: const Duration(seconds: 8),
      );
    } catch (e) {
      _addLog('Scan error: $e');
    } finally {
      _isScanning = false;
      notifyListeners();
    }
  }

  Future<void> stopScan() async {
    await FlutterBluePlus.stopScan();
    _isScanning = false;
    notifyListeners();
  }

  Future<void> connect(BluetoothDevice device) async {
    if (_isConnecting) return;
    _isConnecting = true;
    notifyListeners();

    try {
      await stopScan();
      _addLog('Connecting to ${device.platformName.isNotEmpty ? device.platformName : device.remoteId}...');
      await device.connect(timeout: const Duration(seconds: 12), autoConnect: false);
      _connectedDevice = device;

      await _connSub?.cancel();
      _connSub = device.connectionState.listen((state) {
        if (state == BluetoothConnectionState.disconnected) {
          _addLog('Disconnected from ESP32');
          _cleanupConnectionState();
        }
      });

      if (Platform.isAndroid) {
        try {
          _negotiatedMtu = await device.requestMtu(256);
          _addLog('Negotiated MTU: $_negotiatedMtu');
        } catch (_) {
          _negotiatedMtu = 23;
        }
      }

      final services = await device.discoverServices();
      BluetoothCharacteristic? foundRx;
      BluetoothCharacteristic? foundTx;

      for (final s in services) {
        if (s.uuid == BleConstants.serviceUuid) {
          for (final c in s.characteristics) {
            if (c.uuid == BleConstants.rxCharacteristicUuid) {
              foundRx = c;
            } else if (c.uuid == BleConstants.txCharacteristicUuid) {
              foundTx = c;
            }
          }
        }
      }

      if (foundRx == null) {
        _addLog('Nordic UART RX UUID not found on device');
        await disconnect();
        return;
      }

      _rxCharacteristic = foundRx;
      _txCharacteristic = foundTx;
      _hwStatus = const HardwareStatus(esp32Connected: true);

      if (foundTx != null && foundTx.properties.notify) {
        await foundTx.setNotifyValue(true);
        await _notifySub?.cancel();
        _notifySub = foundTx.onValueReceived.listen((bytes) {
          final text = utf8.decode(bytes, allowMalformed: true);
          if (text.isNotEmpty) {
            _appendTelemetryChunk(text);
          }
        });
      }

      _addLog('Connected to Nordic UART (Oxy + RC + STM32)');
    } catch (e) {
      _addLog('Connection failed: $e');
      _cleanupConnectionState();
    } finally {
      _isConnecting = false;
      notifyListeners();
    }
  }

  Future<void> disconnect() async {
    try {
      await _connectedDevice?.disconnect();
    } catch (_) {}
    _cleanupConnectionState();
  }

  void _cleanupConnectionState() {
    _notifySub?.cancel();
    _connSub?.cancel();
    _connectedDevice = null;
    _rxCharacteristic = null;
    _txCharacteristic = null;
    _rxNotifyBuffer = '';
    _pendingOxyPayload = null;
    _pendingOxyAutoStart = false;
    _oxyLoopActive = false;
    _negotiatedMtu = 23;
    _autoCaptureOn = false;
    _hwStatus = const HardwareStatus();
    notifyListeners();
  }

  Future<T> _enqueueBleWrite<T>(Future<T> Function() op) {
    final completer = Completer<T>();
    _bleWriteChain = _bleWriteChain.then((_) async {
      try {
        completer.complete(await op());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  /// Sends Bluefruit-compatible RC packet: !B<buttonCode><1|0>
  Future<bool> sendRcCommand(String buttonCode, {required bool pressed}) async {
    if (_rxCharacteristic == null) {
      _addLog('RC skipped: not connected');
      return false;
    }

    final packet = '!B$buttonCode${pressed ? '1' : '0'}';
    try {
      return await _enqueueBleWrite(() async {
        final char = _rxCharacteristic;
        if (char == null) return false;
        final bytes = utf8.encode(packet);
        final withoutResp = buttonCode != 'A' && char.properties.writeWithoutResponse;
        await char.write(bytes, withoutResponse: withoutResp);
        _addLog('RC TX -> $packet');
        return true;
      });
    } catch (e) {
      _addLog('RC TX error: $e');
      return false;
    }
  }

  /// Switches STM32 into latched L2 / OXY autonomous drive mode ('A').
  Future<bool> startAutoMode() => sendRcCommand('A', pressed: true);

  Future<bool> _sendControlPacket(String packet, String label) async {
    if (_rxCharacteristic == null) {
      _addLog('CTRL skipped ($label): not connected');
      return false;
    }
    try {
      return await _enqueueBleWrite(() async {
        final char = _rxCharacteristic;
        if (char == null) return false;
        final bytes = utf8.encode(packet);
        final withoutResp = !char.properties.write && char.properties.writeWithoutResponse;
        await char.write(bytes, withoutResponse: withoutResp);
        _addLog('CTRL TX -> $packet ($label)');
        return true;
      });
    } catch (e) {
      _addLog('CTRL TX error ($label): $e');
      return false;
    }
  }

  /// Pulses ESP32 open-drain NRST pin to reset STM32 ('!BR1').
  Future<bool> sendResetStm32() => _sendControlPacket('!BR1', 'STM32 NRST Reset');

  /// Toggles Luckfox SD Auto Capture recording ('!BC1' / '!BC0').
  Future<bool> setAutoCapture(bool enable) {
    _autoCaptureOn = enable;
    notifyListeners();
    return _sendControlPacket(
      enable ? '!BC1' : '!BC0',
      enable ? 'Auto Capture ON' : 'Auto Capture OFF',
    );
  }

  /// Flips the current Auto Capture state and notifies STM32/Luckfox.
  Future<bool> toggleAutoCapture() => setAutoCapture(!_autoCaptureOn);

  /// Writes Oxy payload in MTU-safe chunks to Nordic UART RX characteristic,
  /// serialized with RC commands and coalescing rapid drags.
  Future<bool> sendOxyPayload(String payload, {bool autoStart = false}) async {
    if (_rxCharacteristic == null) {
      _addLog('Cannot send: not connected');
      return false;
    }

    _pendingOxyPayload = payload;
    _pendingOxyAutoStart = autoStart;
    if (_oxyLoopActive) return true;
    _oxyLoopActive = true;

    try {
      return await _enqueueBleWrite(() async {
        var anyOk = true;
        try {
          while (_pendingOxyPayload != null) {
            final activePayload = _pendingOxyPayload!;
            final shouldAutoStart = _pendingOxyAutoStart;
            _pendingOxyPayload = null;
            _pendingOxyAutoStart = false;
            final char = _rxCharacteristic;
            if (char == null) {
              anyOk = false;
              break;
            }
            final bytes = utf8.encode(activePayload);
            final maxChunk = (_negotiatedMtu - 3).clamp(20, 240);
            final withoutResp = !char.properties.write && char.properties.writeWithoutResponse;

            for (var offset = 0; offset < bytes.length; offset += maxChunk) {
              final end = (offset + maxChunk < bytes.length) ? offset + maxChunk : bytes.length;
              final slice = bytes.sublist(offset, end);
              await char.write(slice, withoutResponse: withoutResp);
              if (end < bytes.length) {
                await Future<void>.delayed(const Duration(milliseconds: 20));
              }
            }
            _addLog('OXY TX (${bytes.length}B) -> ${activePayload.trim()}');

            if (shouldAutoStart && _pendingOxyPayload == null && _rxCharacteristic == char) {
              await Future<void>.delayed(const Duration(milliseconds: 65));
              if (_pendingOxyPayload == null && _rxCharacteristic == char) {
                await char.write(utf8.encode('!BA1'), withoutResponse: withoutResp);
                _addLog('RC TX -> !BA1 (AUTO)');
              }
            }
          }
        } finally {
          _oxyLoopActive = false;
        }
        return anyOk;
      });
    } catch (e) {
      _oxyLoopActive = false;
      _addLog('TX error: $e');
      return false;
    }
  }

  @override
  void dispose() {
    _hwTicker?.cancel();
    _scanSub?.cancel();
    _connSub?.cancel();
    _notifySub?.cancel();
    super.dispose();
  }
}
