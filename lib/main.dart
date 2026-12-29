import 'dart:async';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dtc_iraqi_descriptions.dart';
import 'obd_tcp_client.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MyTsApp());
}

class MyTsApp extends StatelessWidget {
  const MyTsApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'my_temp1_app',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true),
      home: const ObdHomePage(),
    );
  }
}

class ObdHomePage extends StatefulWidget {
  const ObdHomePage({super.key});

  @override
  State<ObdHomePage> createState() => _ObdHomePageState();
}

class _ObdHomePageState extends State<ObdHomePage> {
  static const String _prefIpKey = 'last_obd_ip';
  static const String _prefPortKey = 'last_obd_port';
  static const String _prefHistoryKey = 'obd_ip_history';

  final ObdTcpClient _client = ObdTcpClient();
  Timer? _pollTimer;

  bool _connected = false;
  bool _scanning = false;
  bool _pollingBusy = false;

  String _host = '192.168.0.113';
  int _port = 35000;
  List<String> _savedEndpoints = <String>[
    '192.168.0.113:35000',
    '192.168.0.10:35000',
  ];

  int _speedKmh = 0;
  int _coolantC = 0;
  int _rpm = 0;
  String? _errorText;
  List<String> _dtcs = <String>[];

  @override
  void initState() {
    super.initState();
    _loadSavedEndpoint();
  }

  Future<void> _loadSavedEndpoint() async {
    final prefs = await SharedPreferences.getInstance();
    final history = prefs.getStringList(_prefHistoryKey);
    if (!mounted) return;
    setState(() {
      _host = prefs.getString(_prefIpKey) ?? '192.168.0.113';
      _port = prefs.getInt(_prefPortKey) ?? 35000;
      if (history != null && history.isNotEmpty) {
        _savedEndpoints = history;
      }
    });
  }

  Future<void> _saveEndpoint(String host, int port) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefIpKey, host);
    await prefs.setInt(_prefPortKey, port);

    final entry = '$host:$port';
    final updated = <String>[
      entry,
      ..._savedEndpoints.where((e) => e != entry),
    ].take(6).toList();

    await prefs.setStringList(_prefHistoryKey, updated);
    if (!mounted) return;
    setState(() => _savedEndpoints = updated);
  }

  bool _isValidIpv4(String ip) {
    final parts = ip.split('.');
    if (parts.length != 4) return false;
    for (final p in parts) {
      final n = int.tryParse(p);
      if (n == null || n < 0 || n > 255) return false;
    }
    return true;
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  void _startPolling() {
    _stopPolling();
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
      if (!_connected || _scanning || _pollingBusy) return;
      _pollingBusy = true;
      try {
        final speedReply = await _client.sendCommand('010D');
        final tempReply = await _client.sendCommand('0105');
        final rpmReply = await _client.sendCommand('010C');

        final speed = _parseSpeed(speedReply);
        final temp = _parseTemp(tempReply);
        final rpm = _parseRpm(rpmReply);

        if (!mounted) return;
        setState(() {
          if (speed != null) _speedKmh = speed;
          if (temp != null) _coolantC = temp;
          if (rpm != null) _rpm = rpm;
          _errorText = null;
        });
      } catch (e) {
        if (!mounted) return;
        setState(() => _errorText = e.toString());
      } finally {
        _pollingBusy = false;
      }
    });
  }

  int? _parseSpeed(String raw) {
    final parts = raw.toUpperCase().split(RegExp(r'[^0-9A-F]+'));
    final idx = parts.indexOf('0D');
    if (idx != -1 && idx + 1 < parts.length) {
      return int.tryParse(parts[idx + 1], radix: 16);
    }
    return null;
  }

  int? _parseTemp(String raw) {
    final parts = raw.toUpperCase().split(RegExp(r'[^0-9A-F]+'));
    final idx = parts.indexOf('05');
    if (idx != -1 && idx + 1 < parts.length) {
      final val = int.tryParse(parts[idx + 1], radix: 16);
      return val != null ? val - 40 : null;
    }
    return null;
  }

  int? _parseRpm(String raw) {
    final parts = raw.toUpperCase().split(RegExp(r'[^0-9A-F]+'));
    final idx = parts.indexOf('0C');
    if (idx != -1 && idx + 2 < parts.length) {
      final a = int.tryParse(parts[idx + 1], radix: 16);
      final b = int.tryParse(parts[idx + 2], radix: 16);
      if (a != null && b != null) {
        return ((a * 256) + b) ~/ 4;
      }
    }
    return null;
  }

  Future<void> _connectWiFi(String host, int port) async {
    _stopPolling();
    if (!_isValidIpv4(host) || port < 1 || port > 65535) {
      setState(() {
        _connected = false;
        _errorText = 'صيغة IP أو المنفذ غير صحيحة: $host:$port';
      });
      return;
    }

    setState(() => _errorText = null);
    try {
      await _client.connect(host, port);
      await _client.sendCommand('ATZ');
      await _saveEndpoint(host, port);
      if (!mounted) return;
      setState(() {
        _host = host;
        _port = port;
        _connected = true;
      });
      _startPolling();
    } catch (e) {
      await _client.disconnect();
      if (!mounted) return;
      setState(() {
        _connected = false;
        _errorText = 'فشل الاتصال بـ $host:$port — $e';
      });
    }
  }

  Future<void> _scanDtcs() async {
    if (!_connected || _scanning) return;
    setState(() {
      _scanning = true;
      _errorText = null;
    });
    try {
      final reply = await _client.sendCommand('03');
      final codes = _parseDtcs(reply);
      if (!mounted) return;
      setState(() => _dtcs = codes);
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorText = 'فشل فحص الأعطال: $e');
    } finally {
      if (mounted) setState(() => _scanning = false);
    }
  }

  List<String> _parseDtcs(String raw) {
    final upper = raw.toUpperCase();
    if (upper.contains('NO DATA') || upper.contains('43 00')) {
      return <String>[];
    }
    final hexTokens = RegExp(r'\b[0-9A-F]{2}\b')
        .allMatches(upper)
        .map((m) => m.group(0)!)
        .toList();
    final codes = <String>[];
    for (var i = 0; i + 1 < hexTokens.length; i += 2) {
      if (hexTokens[i] == '43') continue;
      final b1 = int.parse(hexTokens[i], radix: 16);
      final b2 = int.parse(hexTokens[i + 1], radix: 16);
      if (b1 == 0 && b2 == 0) continue;
      const prefixes = ['P', 'C', 'B', 'U'];
      final prefix = prefixes[(b1 >> 6) & 0x03];
      final code =
          '$prefix${((b1 >> 4) & 0x03)}${(b1 & 0x0F).toRadixString(16).toUpperCase()}${b2.toRadixString(16).padLeft(2, '0').toUpperCase()}';
      codes.add(code);
    }
    return codes;
  }

  Future<void> _clearDtcs() async {
    if (!_connected || _scanning) return;
    setState(() {
      _scanning = true;
      _errorText = null;
    });
    try {
      await _client.sendCommand('04');
      if (!mounted) return;
      setState(() => _dtcs = <String>[]);
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorText = 'فشل مسح الأعطال: $e');
    } finally {
      if (mounted) setState(() => _scanning = false);
    }
  }

  Future<void> _openWifiDialog() async {
    final ipCtrl = TextEditingController(text: _host);
    final portCtrl = TextEditingController(text: _port.toString());

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('إعدادات اتصال Wi-Fi'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: ipCtrl,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: 'IP (ELM327 / Termux)'),
              ),
              TextField(
                controller: portCtrl,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: 'Port'),
              ),
              const SizedBox(height: 12),
              const Text('العناوين المحفوظة:'),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: _savedEndpoints.map((item) {
                  return ActionChip(
                    label: Text(item),
                    onPressed: () {
                      final parts = item.split(':');
                      if (parts.length == 2) {
                        ipCtrl.text = parts[0];
                        portCtrl.text = parts[1];
                      }
                    },
                  );
                }).toList(),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              ipCtrl.text = '192.168.0.113';
              portCtrl.text = '35000';
            },
            child: const Text('افتراضي'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () {
              final host = ipCtrl.text.trim();
              final port = int.tryParse(portCtrl.text.trim()) ?? 35000;
              Navigator.pop(ctx);
              _connectWiFi(host, port);
            },
            child: const Text('اتصال'),
          ),
        ],
      ),
    );

    ipCtrl.dispose();
    portCtrl.dispose();
  }

  @override
  void dispose() {
    _stopPolling();
    unawaited(_client.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final statusLabel = _connected
        ? 'متصل عبر Wi-Fi — $_host:$_port'
        : 'غير متصل';

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('my_temp1_app'),
          actions: [
            IconButton(
              onPressed: _openWifiDialog,
              icon: const Icon(Icons.wifi),
              tooltip: 'تغيير IP / Port',
            ),
          ],
        ),
        body: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            children: [
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  Icons.circle,
                  size: 14,
                  color: _connected ? Colors.green : Colors.red,
                ),
                title: Text(statusLabel),
                trailing: TextButton.icon(
                  onPressed: _openWifiDialog,
                  icon: const Icon(Icons.edit, size: 18),
                  label: const Text('تغيير IP'),
                ),
              ),
              Row(
                children: [
                  Expanded(
                    child: Card(
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          children: [
                            const Text('السرعة'),
                            const SizedBox(height: 6),
                            Text(
                              '$_speedKmh km/h',
                              style: Theme.of(context).textTheme.titleLarge,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Card(
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          children: [
                            const Text('RPM'),
                            const SizedBox(height: 6),
                            Text(
                              '$_rpm',
                              style: Theme.of(context).textTheme.titleLarge,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Card(
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          children: [
                            const Text('الحرارة'),
                            const SizedBox(height: 6),
                            Text(
                              '$_coolantC °C',
                              style: Theme.of(context).textTheme.titleLarge,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              if (_errorText != null) ...[
                const SizedBox(height: 8),
                Text(
                  _errorText!,
                  style: const TextStyle(color: Colors.redAccent),
                ),
              ],
              const SizedBox(height: 12),
              Expanded(
                child: Card(
                  child: _dtcs.isEmpty
                      ? const Center(child: Text('لا توجد أعطال معروضة'))
                      : ListView.separated(
                          itemCount: _dtcs.length,
                          separatorBuilder: (_, __) => const Divider(height: 1),
                          itemBuilder: (_, i) {
                            final code = _dtcs[i];
                            return ListTile(
                              leading: const Icon(Icons.warning_amber),
                              title: Text(code),
                              subtitle: Text(
                                DtcIraqiDescriptions.describe(code),
                              ),
                            );
                          },
                        ),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: ElevatedButton.icon(
                      onPressed: (_connected && !_scanning) ? _scanDtcs : null,
                      icon: const Icon(Icons.search),
                      label: const Text('فحص الأعطال'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: ElevatedButton.icon(
                      onPressed: (_connected && !_scanning) ? _clearDtcs : null,
                      icon: const Icon(Icons.delete_outline),
                      label: const Text('مسح الأعطال'),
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
