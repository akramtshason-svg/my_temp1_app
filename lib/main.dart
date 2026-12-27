import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MyTempObdApp());
}

class MyTempObdApp extends StatelessWidget {
  const MyTempObdApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'OBD2 Wi-Fi',
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF0E1116),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF2563EB),
          secondary: Color(0xFF10B981),
        ),
      ),
      home: const ObdDashboardPage(),
    );
  }
}

class DiscoveredObdSim {
  final String ip;
  final int port;
  final DateTime lastSeen;

  const DiscoveredObdSim({
    required this.ip,
    required this.port,
    required this.lastSeen,
  });
}

class ObdBeaconDiscovery {
  RawDatagramSocket? _socket;
  final _controller = StreamController<DiscoveredObdSim>.broadcast();

  Stream<DiscoveredObdSim> get stream => _controller.stream;

  Future<void> start({int udpPort = 35001}) async {
    await stop();
    _socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, udpPort);
    _socket!.broadcastEnabled = true;

    _socket!.listen((event) {
      if (event != RawSocketEvent.read) return;
      final datagram = _socket?.receive();
      if (datagram == null) return;

      final text = utf8.decode(datagram.data, allowMalformed: true).trim();
      if (!text.startsWith('OBD_SIM')) return;

      String ip = datagram.address.address;
      int port = 35000;

      for (final part in text.split('|')) {
        if (part.startsWith('IP=')) {
          final parsedIp = part.substring(3).trim();
          if (parsedIp.isNotEmpty && parsedIp != '0.0.0.0') {
            ip = parsedIp;
          }
        } else if (part.startsWith('PORT=')) {
          port = int.tryParse(part.substring(5).trim()) ?? 35000;
        }
      }

      if (!_controller.isClosed) {
        _controller.add(
          DiscoveredObdSim(ip: ip, port: port, lastSeen: DateTime.now()),
        );
      }
    });
  }

  Future<void> stop() async {
    _socket?.close();
    _socket = null;
  }

  Future<void> dispose() async {
    await stop();
    await _controller.close();
  }
}

class ObdDashboardPage extends StatefulWidget {
  const ObdDashboardPage({super.key});

  @override
  State<ObdDashboardPage> createState() => _ObdDashboardPageState();
}

class _ObdDashboardPageState extends State<ObdDashboardPage> {
  static const _prefsLastIpKey = 'obd_last_success_ip';
  static const _prefsLastPortKey = 'obd_last_success_port';

  Socket? _tcpSocket;
  final _socketLock = _AsyncMutex();

  bool _demoMode = false;
  bool _isConnected = false;
  bool _isBusy = false;

  String _activeIp = 'غير محدد';
  int _activePort = 35000;
  String? _savedLastIp;
  int _savedLastPort = 35000;

  double _tempC = 0;
  int _speedKmh = 0;
  List<String> _dtcs = [];
  String _statusText = 'جاهز للاتصال';

  Timer? _pollTimer;
  int _demoTemp = 86;
  int _demoSpeed = 0;
  List<String> _demoDtcs = ['P0300', 'P0420'];

  @override
  void initState() {
    super.initState();
    _bootstrapConnection();
  }

  Future<void> _bootstrapConnection() async {
    final prefs = await SharedPreferences.getInstance();
    final lastIp = prefs.getString(_prefsLastIpKey);
    final lastPort = prefs.getInt(_prefsLastPortKey) ?? 35000;

    if (!mounted) return;
    setState(() {
      _savedLastIp = lastIp;
      _savedLastPort = lastPort;
      _activePort = lastPort;
    });

    if (_demoMode) {
      _startDemoLoop();
      return;
    }

    if (lastIp != null && lastIp.isNotEmpty) {
      final ok = await _connectTcp(lastIp, lastPort, saveOnSuccess: true);
      if (ok || !mounted) return;
    }

    if (mounted) {
      await _openConnectDialog(initialIp: lastIp, initialPort: lastPort);
    }
  }

  Future<void> _saveLastSuccess(String ip, int port) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsLastIpKey, ip);
    await prefs.setInt(_prefsLastPortKey, port);
    _savedLastIp = ip;
    _savedLastPort = port;
  }

  Future<bool> _connectTcp(
    String ip,
    int port, {
    bool saveOnSuccess = true,
  }) async {
    await _disconnectTcp(updateUi: false);
    try {
      final socket = await Socket.connect(
        ip,
        port,
        timeout: const Duration(seconds: 3),
      );
      socket.setOption(SocketOption.tcpNoDelay, true);
      _tcpSocket = socket;

      final probe = await _sendRawCommand('ATZ', timeout: const Duration(seconds: 2));
      if (probe == null || probe.isEmpty) {
        await _disconnectTcp(updateUi: false);
        return false;
      }

      if (saveOnSuccess) {
        await _saveLastSuccess(ip, port);
      }

      if (!mounted) return true;
      setState(() {
        _isConnected = true;
        _activeIp = ip;
        _activePort = port;
        _statusText = 'متصل: $probe';
      });

      _startPolling();
      await _scanDtcs();
      return true;
    } catch (e) {
      await _disconnectTcp(updateUi: false);
      if (mounted) {
        setState(() {
          _statusText = 'فشل الاتصال: $e';
        });
      }
      return false;
    }
  }

  Future<void> _disconnectTcp({bool updateUi = true}) async {
    _pollTimer?.cancel();
    _pollTimer = null;
    try {
      await _tcpSocket?.close();
      _tcpSocket?.destroy();
    } catch (_) {}
    _tcpSocket = null;

    if (updateUi && mounted) {
      setState(() {
        _isConnected = false;
        _statusText = 'غير متصل';
      });
    }
  }

  Future<String?> _sendRawCommand(
    String cmd, {
    Duration timeout = const Duration(seconds: 2),
  }) async {
    final socket = _tcpSocket;
    if (socket == null) return null;

    return _socketLock.run(() async {
      final completer = Completer<String?>();
      final buffer = StringBuffer();
      late StreamSubscription<List<int>> sub;

      Timer? timer = Timer(timeout, () {
        if (!completer.isCompleted) {
          completer.complete(buffer.toString().trim().isEmpty ? null : buffer.toString().trim());
        }
      });

      sub = socket.listen(
        (data) {
          final chunk = ascii.decode(data, allowInvalid: true);
          buffer.write(chunk);
          if (chunk.contains('>') && !completer.isCompleted) {
            completer.complete(buffer.toString());
          }
        },
        onError: (_) {
          if (!completer.isCompleted) completer.complete(null);
        },
        onDone: () {
          if (!completer.isCompleted) {
            completer.complete(buffer.toString().trim().isEmpty ? null : buffer.toString().trim());
          }
        },
        cancelOnError: true,
      );

      try {
        socket.add(ascii.encode('$cmd\r'));
        await socket.flush();
      } catch (_) {
        timer.cancel();
        await sub.cancel();
        return null;
      }

      final result = await completer.future;
      timer.cancel();
      await sub.cancel();
      if (result == null) return null;
      return result.replaceAll('>', '').replaceAll('\r', ' ').replaceAll('\n', ' ').trim();
    });
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
      if (!_isConnected || _demoMode) return;
      final tempResp = await _sendRawCommand('0105');
      final speedResp = await _sendRawCommand('010D');
      if (!mounted) return;

      setState(() {
        final parsedTemp = _parseTemp(tempResp);
        final parsedSpeed = _parseSpeed(speedResp);
        if (parsedTemp != null) _tempC = parsedTemp;
        if (parsedSpeed != null) _speedKmh = parsedSpeed;
      });
    });
  }

  void _startDemoLoop() {
    _disconnectTcp(updateUi: false);
    setState(() {
      _isConnected = true;
      _activeIp = 'DEMO';
      _activePort = 35000;
      _tempC = _demoTemp.toDouble();
      _speedKmh = _demoSpeed;
      _dtcs = List<String>.from(_demoDtcs);
      _statusText = 'وضع تجريبي نشط';
    });

    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (!_demoMode || !mounted) return;
      _demoTemp = _demoTemp >= 109 ? 86 : _demoTemp + 1;
      _demoSpeed = _demoSpeed >= 160 ? 0 : _demoSpeed + 5;
      setState(() {
        _tempC = _demoTemp.toDouble();
        _speedKmh = _demoSpeed;
      });
    });
  }

  double? _parseTemp(String? raw) {
    if (raw == null) return null;
    final parts = raw.trim().split(RegExp(r'\s+'));
    for (var i = 0; i < parts.length - 2; i++) {
      if (parts[i] == '41' && parts[i + 1] == '05') {
        final value = int.tryParse(parts[i + 2], radix: 16);
        if (value != null) return (value - 40).toDouble();
      }
    }
    return null;
  }

  int? _parseSpeed(String? raw) {
    if (raw == null) return null;
    final parts = raw.trim().split(RegExp(r'\s+'));
    for (var i = 0; i < parts.length - 1; i++) {
      if (parts[i] == '41' && parts[i + 1] == '0D') {
        return int.tryParse(parts[i + 2], radix: 16);
      }
    }
    return null;
  }

  Future<void> _scanDtcs() async {
    if (_demoMode) {
      setState(() => _dtcs = List<String>.from(_demoDtcs));
      return;
    }
    if (!_isConnected) return;

    setState(() => _isBusy = true);
    final resp = await _sendRawCommand('03');
    if (!mounted) return;

    final parsed = _parseDtcs(resp);
    setState(() {
      _dtcs = parsed;
      _isBusy = false;
      _statusText = parsed.isEmpty ? 'لا توجد أعطال مسجلة' : 'تم فحص الأعطال (${parsed.length})';
    });
  }

  Future<void> _clearDtcs() async {
    if (_demoMode) {
      _demoDtcs = [];
      setState(() {
        _dtcs = [];
        _statusText = 'تم مسح الأعطال (تجريبي)';
      });
      return;
    }
    if (!_isConnected) return;

    setState(() => _isBusy = true);
    final resp = await _sendRawCommand('04');
    if (!mounted) return;

    setState(() {
      _dtcs = [];
      _isBusy = false;
      _statusText = (resp ?? '').contains('44') ? 'تم مسح الأعطال بنجاح' : 'تم إرسال أمر المسح';
    });
  }

  List<String> _parseDtcs(String? raw) {
    if (raw == null) return [];
    final hexBytes = raw
        .split(RegExp(r'\s+'))
        .map((e) => e.trim())
        .where((e) => RegExp(r'^[0-9A-Fa-f]{2}$').hasMatch(e))
        .toList();

    if (hexBytes.isEmpty || hexBytes.first.toUpperCase() != '43') return [];

    final codes = <String>[];
    for (var i = 1; i + 1 < hexBytes.length; i += 2) {
      final b1 = int.parse(hexBytes[i], radix: 16);
      final b2 = int.parse(hexBytes[i + 1], radix: 16);
      if (b1 == 0 && b2 == 0) continue;

      const prefixes = ['P', 'C', 'B', 'U'];
      final prefix = prefixes[(b1 >> 6) & 0x03];
      final codeNum = ((b1 & 0x3F) << 8) | b2;
      codes.add('$prefix${codeNum.toRadixString(16).toUpperCase().padLeft(4, '0')}');
    }
    return codes;
  }

  Future<void> _openConnectDialog({String? initialIp, int? initialPort}) async {
    final result = await showDialog<({String ip, int port})>(
      context: context,
      builder: (_) => _WifiConnectDialog(
        initialIp: initialIp ?? _savedLastIp ?? '192.168.0.113',
        initialPort: initialPort ?? _savedLastPort,
        savedLastIp: _savedLastIp,
        savedLastPort: _savedLastPort,
        onConnect: (ip, port) => _connectTcp(ip, port, saveOnSuccess: true),
      ),
    );

    if (result != null && mounted) {
      setState(() {
        _activeIp = result.ip;
        _activePort = result.port;
      });
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _tcpSocket?.destroy();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dotColor = _demoMode
        ? Colors.amber
        : (_isConnected ? Colors.greenAccent : Colors.redAccent);

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(
          title: Row(
            children: [
              Icon(Icons.circle, size: 12, color: dotColor),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _demoMode
                          ? 'وضع تجريبي'
                          : (_isConnected ? 'متصل عبر Wi-Fi' : 'غير متصل'),
                      style: const TextStyle(fontSize: 15),
                    ),
                    Text(
                      'IP: $_activeIp:$_activePort',
                      style: const TextStyle(fontSize: 11, color: Colors.white70),
                    ),
                  ],
                ),
              ),
              IconButton(
                icon: const Icon(Icons.wifi_find),
                tooltip: 'إعدادات Wi-Fi',
                onPressed: () => _openConnectDialog(),
              ),
            ],
          ),
          actions: [
            Row(
              children: [
                const Text('تجريبي', style: TextStyle(fontSize: 12)),
                Switch(
                  value: _demoMode,
                  onChanged: (val) {
                    setState(() => _demoMode = val);
                    if (val) {
                      _startDemoLoop();
                    } else {
                      _bootstrapConnection();
                    }
                  },
                ),
              ],
            ),
          ],
        ),
        body: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            children: [
              Row(
                children: [
                  Expanded(
                    child: _MetricCard(
                      title: 'حرارة المحرك',
                      value: '${_tempC.toStringAsFixed(0)} °C',
                      icon: Icons.thermostat,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _MetricCard(
                      title: 'السرعة',
                      value: '$_speedKmh km/h',
                      icon: Icons.speed,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Expanded(
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: const Color(0xFF161B22),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: Colors.white12),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _statusText,
                        style: const TextStyle(fontSize: 13, color: Colors.white70),
                      ),
                      const Divider(height: 18),
                      Expanded(
                        child: _dtcs.isEmpty
                            ? const Center(child: Text('لا توجد أكواد أعطال معروضة'))
                            : ListView.builder(
                                itemCount: _dtcs.length,
                                itemBuilder: (_, i) => ListTile(
                                  leading: const Icon(Icons.warning_amber, color: Colors.orange),
                                  title: Text(_dtcs[i]),
                                ),
                              ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: ElevatedButton.icon(
                      onPressed: _isBusy ? null : _clearDtcs,
                      icon: const Icon(Icons.delete_outline),
                      label: const Text('مسح الأعطال'),
                      style: ElevatedButton.styleFrom(
                        minimumSize: const Size.fromHeight(48),
                        backgroundColor: Colors.red.shade700,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: ElevatedButton.icon(
                      onPressed: _isBusy ? null : _scanDtcs,
                      icon: const Icon(Icons.search),
                      label: const Text('فحص الأعطال'),
                      style: ElevatedButton.styleFrom(
                        minimumSize: const Size.fromHeight(48),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MetricCard extends StatelessWidget {
  final String title;
  final String value;
  final IconData icon;

  const _MetricCard({
    required this.title,
    required this.value,
    required this.icon,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF161B22),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.white12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: Colors.lightBlueAccent),
          const SizedBox(height: 8),
          Text(title, style: const TextStyle(color: Colors.white70, fontSize: 12)),
          const SizedBox(height: 4),
          Text(value, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
        ],
      ),
    );
  }
}

class _WifiConnectDialog extends StatefulWidget {
  final String initialIp;
  final int initialPort;
  final String? savedLastIp;
  final int savedLastPort;
  final Future<bool> Function(String ip, int port) onConnect;

  const _WifiConnectDialog({
    required this.initialIp,
    required this.initialPort,
    required this.savedLastIp,
    required this.savedLastPort,
    required this.onConnect,
  });

  @override
  State<_WifiConnectDialog> createState() => _WifiConnectDialogState();
}

class _WifiConnectDialogState extends State<_WifiConnectDialog> {
  late final TextEditingController _ipCtrl;
  late final TextEditingController _portCtrl;
  final _discovery = ObdBeaconDiscovery();

  StreamSubscription<DiscoveredObdSim>? _sub;
  DiscoveredObdSim? _beacon;
  bool _connecting = false;
  bool _autoFilled = false;
  String? _msg;

  @override
  void initState() {
    super.initState();
    _ipCtrl = TextEditingController(text: widget.initialIp);
    _portCtrl = TextEditingController(text: widget.initialPort.toString());
    _startBeacon();
  }

  Future<void> _startBeacon() async {
    try {
      await _discovery.start(udpPort: 35001);
      _sub = _discovery.stream.listen((sim) {
        if (!mounted) return;
        setState(() {
          _beacon = sim;
          if (!_autoFilled &&
              (_ipCtrl.text.trim().isEmpty ||
                  _ipCtrl.text.trim() == '192.168.0.113' ||
                  _ipCtrl.text.trim() == widget.savedLastIp)) {
            _ipCtrl.text = sim.ip;
            _portCtrl.text = sim.port.toString();
            _autoFilled = true;
            _msg = 'تم التقاط البث تلقائياً: ${sim.ip}:${sim.port}';
          }
        });
      });
    } catch (_) {
      if (mounted) {
        setState(() => _msg = 'تعذر تشغيل البث التلقائي، استخدم الإدخال اليدوي.');
      }
    }
  }

  Future<void> _tryConnect(String ip, int port) async {
    final cleanIp = ip.trim();
    if (InternetAddress.tryParse(cleanIp) == null) {
      setState(() => _msg = 'صيغة الـ IP غير صحيحة.');
      return;
    }
    setState(() {
      _connecting = true;
      _msg = 'جاري الاتصال بـ $cleanIp:$port...';
    });

    final ok = await widget.onConnect(cleanIp, port);
    if (!mounted) return;

    if (ok) {
      Navigator.of(context).pop((ip: cleanIp, port: port));
    } else {
      setState(() {
        _connecting = false;
        _msg = 'فشل الاتصال بـ $cleanIp:$port';
      });
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    _discovery.dispose();
    _ipCtrl.dispose();
    _portCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final port = int.tryParse(_portCtrl.text.trim()) ?? 35000;

    return Directionality(
      textDirection: TextDirection.rtl,
      child: AlertDialog(
        title: const Text('اختيار قطعة OBD2 عبر Wi-Fi'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (widget.savedLastIp != null && widget.savedLastIp!.isNotEmpty) ...[
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.history),
                  title: const Text('آخر IP ناجح'),
                  subtitle: Text('${widget.savedLastIp}:${widget.savedLastPort}'),
                  trailing: TextButton(
                    onPressed: _connecting
                        ? null
                        : () => _tryConnect(widget.savedLastIp!, widget.savedLastPort),
                    child: const Text('اتصال سريع'),
                  ),
                ),
                const Divider(),
              ],
              if (_beacon != null) ...[
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Colors.green.withOpacity(0.15),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.wifi_tethering, color: Colors.green, size: 18),
                      const SizedBox(width: 8),
                      Expanded(child: Text('مكتشف: ${_beacon!.ip}:${_beacon!.port}')),
                      TextButton(
                        onPressed: _connecting
                            ? null
                            : () => _tryConnect(_beacon!.ip, _beacon!.port),
                        child: const Text('استخدام'),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
              ],
              const Text('إدخال يدوي (احتياطي):', style: TextStyle(fontSize: 12)),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    flex: 3,
                    child: TextField(
                      controller: _ipCtrl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(labelText: 'IP', border: OutlineInputBorder()),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 2,
                    child: TextField(
                      controller: _portCtrl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(labelText: 'Port', border: OutlineInputBorder()),
                    ),
                  ),
                ],
              ),
              if (_msg != null) ...[
                const SizedBox(height: 10),
                Text(_msg!, style: const TextStyle(fontSize: 12)),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _connecting ? null : () => Navigator.of(context).pop(),
            child: const Text('إلغاء'),
          ),
          ElevatedButton(
            onPressed: _connecting ? null : () => _tryConnect(_ipCtrl.text, port),
            child: _connecting
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Text('اتصال'),
          ),
        ],
      ),
    );
  }
}

class _AsyncMutex {
  Future<void> _tail = Future.value();

  Future<T> run<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }
}
