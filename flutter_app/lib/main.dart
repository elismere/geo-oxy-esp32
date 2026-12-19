import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import 'models/oxy_calculation.dart';
import 'services/ble_service.dart';
import 'widgets/oxy_plane_painter.dart';

void main() {
  runApp(const GeoOxyApp());
}

enum MapLayerType {
  googleRoadmap('Google Road', 'https://mt1.google.com/vt/lyrs=m&x={x}&y={y}&z={z}'),
  googleHybrid('Google Hybrid', 'https://mt1.google.com/vt/lyrs=y&x={x}&y={y}&z={z}'),
  googleSatellite('Google Satellite', 'https://mt1.google.com/vt/lyrs=s&x={x}&y={y}&z={z}'),
  googleTerrain('Google Terrain', 'https://mt1.google.com/vt/lyrs=p&x={x}&y={y}&z={z}'),
  openStreetMap('OpenStreetMap', 'https://tile.openstreetmap.org/{z}/{x}/{y}.png');

  final String label;
  final String urlTemplate;
  const MapLayerType(this.label, this.urlTemplate);
}

enum ActivePinTarget { origin, target }

class GeoOxyApp extends StatelessWidget {
  const GeoOxyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Geo-to-Oxy ESP32',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorSchemeSeed: const Color(0xFF22D3EE),
        scaffoldBackgroundColor: const Color(0xFF090D16),
      ),
      home: const GeoOxyHomeScreen(),
    );
  }
}

class GeoOxyHomeScreen extends StatefulWidget {
  const GeoOxyHomeScreen({super.key});

  @override
  State<GeoOxyHomeScreen> createState() => _GeoOxyHomeScreenState();
}

class _GeoOxyHomeScreenState extends State<GeoOxyHomeScreen>
    with SingleTickerProviderStateMixin {
  final MapController _mapController = MapController();
  final Esp32BleService _bleService = Esp32BleService();
  final TextEditingController _searchController = TextEditingController();
  late final TabController _tabController;

  // Default 2 points (Ho Chi Minh City landmark example)
  LatLng _point1Origin = const LatLng(10.762622, 106.660172);
  LatLng _point2Target = const LatLng(10.763450, 106.661210);

  ActivePinTarget _activePin = ActivePinTarget.target;
  MapLayerType _mapLayer = MapLayerType.googleRoadmap;
  ProjectionModel _projectionModel = ProjectionModel.wgs84Enu;
  PayloadFormat _payloadFormat = PayloadFormat.csv;
  bool _autoSendBle = false;
  bool _autoStartOnSend = true;
  bool _isSearching = false;
  String _googleApiKey = '';

  OxyResult get _oxy => OxyCalculator.geotagToOxy(
        _point1Origin,
        _point2Target,
        model: _projectionModel,
      );

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 3, vsync: this);
    _bleService.addListener(_onBleChanged);
  }

  void _onBleChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _bleService.removeListener(_onBleChanged);
    _bleService.dispose();
    _tabController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _updatePoints({LatLng? origin, LatLng? target}) {
    setState(() {
      if (origin != null) _point1Origin = origin;
      if (target != null) _point2Target = target;
    });
    if (_autoSendBle && _bleService.isConnected) {
      _transmitCurrentOxy(autoStart: false);
    }
  }

  Future<void> _transmitCurrentOxy({bool? autoStart}) async {
    final payload = _oxy.formatPayload(_payloadFormat);
    final ok = await _bleService.sendOxyPayload(
      payload,
      autoStart: autoStart ?? _autoStartOnSend,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(ok ? 'Sent Oxy to ESP32' : 'ESP32 send failed (check BLE connection)'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Future<void> _useCurrentGpsForActivePin() async {
    try {
      var perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied) {
        perm = await Geolocator.requestPermission();
      }
      if (perm == LocationPermission.denied || perm == LocationPermission.deniedForever) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Location permission is required to read GPS')),
        );
        return;
      }

      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(accuracy: LocationAccuracy.high),
      );
      final latLng = LatLng(pos.latitude, pos.longitude);
      if (_activePin == ActivePinTarget.origin) {
        _updatePoints(origin: latLng);
      } else {
        _updatePoints(target: latLng);
      }
      _mapController.move(latLng, 17.5);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('GPS error: $e')),
      );
    }
  }

  Future<void> _searchPlace() async {
    final query = _searchController.text.trim();
    if (query.isEmpty) return;

    setState(() => _isSearching = true);
    try {
      LatLng? found;
      if (_googleApiKey.isNotEmpty) {
        final uri = Uri.https('maps.googleapis.com', '/maps/api/geocode/json', {
          'address': query,
          'key': _googleApiKey,
        });
        final resp = await http.get(uri);
        if (resp.statusCode == 200) {
          final data = jsonDecode(resp.body) as Map<String, dynamic>;
          final results = data['results'] as List<dynamic>? ?? [];
          if (results.isNotEmpty) {
            final loc = results.first['geometry']['location'] as Map<String, dynamic>;
            found = LatLng((loc['lat'] as num).toDouble(), (loc['lng'] as num).toDouble());
          }
        }
      } else {
        final uri = Uri.https('nominatim.openstreetmap.org', '/search', {
          'q': query,
          'format': 'json',
          'limit': '1',
        });
        final resp = await http.get(uri, headers: {'User-Agent': 'GeoOxyEsp32App/1.0'});
        if (resp.statusCode == 200) {
          final results = jsonDecode(resp.body) as List<dynamic>;
          if (results.isNotEmpty) {
            final first = results.first as Map<String, dynamic>;
            found = LatLng(
              double.parse(first['lat'] as String),
              double.parse(first['lon'] as String),
            );
          }
        }
      }

      if (found != null) {
        _mapController.move(found, 17.0);
        if (_activePin == ActivePinTarget.origin) {
          _updatePoints(origin: found);
        } else {
          _updatePoints(target: found);
        }
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Location not found')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Search error: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _isSearching = false);
    }
  }

  Future<void> _showGoogleKeyDialog() async {
    final ctrl = TextEditingController(text: _googleApiKey);
    final res = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Optional Google Maps API Key'),
        content: TextField(
          controller: ctrl,
          decoration: const InputDecoration(
            hintText: 'AIza... (leave empty for free Nominatim search)',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (res != null) {
      setState(() => _googleApiKey = res);
    }
  }

  Future<void> _showReverseOxyDialog() async {
    final current = _oxy;
    final xCtrl = TextEditingController(text: current.x.toStringAsFixed(2));
    final yCtrl = TextEditingController(text: current.y.toStringAsFixed(2));

    final updated = await showDialog<(double, double)>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Set Point 2 from Oxy (meters)'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: xCtrl,
              keyboardType: const TextInputType.numberWithOptions(signed: true, decimal: true),
              decoration: const InputDecoration(
                labelText: 'X (East + / West - in meters)',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: yCtrl,
              keyboardType: const TextInputType.numberWithOptions(signed: true, decimal: true),
              decoration: const InputDecoration(
                labelText: 'Y (North + / South - in meters)',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
            onPressed: () {
              final xVal = double.tryParse(xCtrl.text.trim());
              final yVal = double.tryParse(yCtrl.text.trim());
              if (xVal != null && yVal != null) {
                Navigator.pop(ctx, (xVal, yVal));
              }
            },
            child: const Text('Move Point 2'),
          ),
        ],
      ),
    );

    if (updated != null) {
      final newTarget = OxyCalculator.oxyToGeotag(
        _point1Origin,
        updated.$1,
        updated.$2,
        model: _projectionModel,
      );
      _updatePoints(target: newTarget);
      _mapController.move(newTarget, _mapController.camera.zoom);
    }
  }

  @override
  Widget build(BuildContext context) {
    final oxy = _oxy;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Geo-to-Oxy ESP32', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
        backgroundColor: const Color(0xFF0F172A),
        actions: [
          IconButton(
            tooltip: 'BLE Status',
            icon: Icon(
              _bleService.isConnected ? Icons.bluetooth_connected : Icons.bluetooth_disabled,
              color: _bleService.isConnected ? const Color(0xFF10B981) : Colors.white54,
            ),
            onPressed: () => _tabController.animateTo(2),
          ),
          PopupMenuButton<MapLayerType>(
            tooltip: 'Map Layer',
            icon: const Icon(Icons.layers),
            initialValue: _mapLayer,
            onSelected: (layer) => setState(() => _mapLayer = layer),
            itemBuilder: (ctx) => MapLayerType.values
                .map((l) => PopupMenuItem(value: l, child: Text(l.label)))
                .toList(),
          ),
          IconButton(
            tooltip: 'Google API Key',
            icon: const Icon(Icons.vpn_key_outlined),
            onPressed: _showGoogleKeyDialog,
          ),
        ],
      ),
      body: Column(
        children: [
          _buildSearchAndPinBar(),
          _buildHardwareStatusBar(),
          Expanded(flex: 5, child: _buildMap()),
          Expanded(flex: 5, child: _buildBottomPanel(oxy)),
        ],
      ),
    );
  }

  Widget _hwChip(String label, Color color, {bool dim = false}) {
    return Container(
      margin: const EdgeInsets.only(right: 5),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: const Color(0xFF111827),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withOpacity(dim ? 0.35 : 0.7)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
              boxShadow: [BoxShadow(color: color.withOpacity(0.6), blurRadius: 4)],
            ),
          ),
          const SizedBox(width: 5),
          Text(
            label,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: dim ? Colors.white54 : Colors.white,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHardwareStatusBar() {
    const ok = Color(0xFF10B981);
    const warn = Color(0xFFFBBF24);
    const err = Color(0xFFFB7185);
    const off = Color(0xFF64748B);

    final hw = _bleService.hwStatus;
    final bleOk = _bleService.isConnected;
    final stmOk = bleOk && hw.hasFreshStm;
    final fresh = bleOk && hw.hasFreshHw;

    String summary;
    Color summaryColor;
    if (!bleOk) {
      summary = 'CHƯA KẾT NỐI';
      summaryColor = off;
    } else if (!fresh) {
      summary = stmOk ? 'CHỜ TRẠNG THÁI' : 'CHỜ STM32';
      summaryColor = warn;
    } else if (hw.safetyReady && hw.npuOk) {
      summary = 'SẴN SÀNG';
      summaryColor = ok;
    } else if (hw.safetyReady) {
      summary = 'SẴN SÀNG (CHỜ NPU)';
      summaryColor = warn;
    } else {
      summary = 'CHỜ CẢM BIẾN';
      summaryColor = warn;
    }

    final idle = bleOk ? warn : off;
    final tofLabel = !fresh
        ? 'ToF'
        : hw.tofOk
            ? ((hw.tofMm ?? 65535) >= 8190 ? 'ToF CLR' : 'ToF ${((hw.tofMm ?? 0) / 10).round()}cm')
            : 'ToF ✕';
    final hdg = (fresh && hw.headingDeg != null)
        ? 'HDG ${hw.headingDeg!.toString().padLeft(3, '0')}°'
        : 'HDG ---°';

    return Container(
      height: 36,
      width: double.infinity,
      decoration: const BoxDecoration(
        color: Color(0xFF0B1220),
        border: Border(bottom: BorderSide(color: Color(0xFF1E293B))),
      ),
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        children: [
          Container(
            margin: const EdgeInsets.only(right: 6),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
            decoration: BoxDecoration(
              color: summaryColor.withOpacity(0.18),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: summaryColor),
            ),
            child: Text(
              summary,
              style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: summaryColor),
            ),
          ),
          _hwChip('BLE', bleOk ? ok : off),
          _hwChip(stmOk || !bleOk ? 'STM32' : 'STM32 ?', !bleOk ? off : (stmOk ? ok : err)),
          _hwChip(
            !fresh ? 'IMU' : (hw.imuOk ? (hw.gyroCalDone ? 'IMU' : 'IMU CAL') : 'IMU ✕'),
            !fresh ? idle : (hw.imuOk ? (hw.gyroCalDone ? ok : warn) : err),
          ),
          _hwChip(
            !fresh ? 'MAG' : (hw.magOk ? 'MAG' : 'MAG ✕'),
            !fresh ? idle : (hw.magOk ? ok : warn),
          ),
          _hwChip(tofLabel, !fresh ? idle : (hw.tofOk ? ok : err)),
          _hwChip(
            !fresh ? 'NPU' : (hw.npuOk ? 'NPU' : 'NPU ✕'),
            !fresh ? idle : (hw.npuOk ? ok : warn),
          ),
          _hwChip('LCD', (fresh && hw.lcdOk) ? ok : off, dim: !(fresh && hw.lcdOk)),
          Padding(
            padding: const EdgeInsets.only(left: 4, top: 4),
            child: Text(
              hdg,
              style: const TextStyle(fontSize: 10.5, fontFamily: 'monospace', color: Colors.white60),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchAndPinBar() {
    return Container(
      color: const Color(0xFF0F172A),
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 38,
                  child: TextField(
                    controller: _searchController,
                    textInputAction: TextInputAction.search,
                    onSubmitted: (_) => _searchPlace(),
                    style: const TextStyle(fontSize: 13),
                    decoration: InputDecoration(
                      hintText: 'Search address / place...',
                      isDense: true,
                      filled: true,
                      fillColor: const Color(0xFF1E293B),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide.none,
                      ),
                      suffixIcon: _isSearching
                          ? const Padding(
                              padding: EdgeInsets.all(10),
                              child: SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                            )
                          : IconButton(
                              icon: const Icon(Icons.search, size: 18),
                              onPressed: _searchPlace,
                            ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              IconButton.filledTonal(
                tooltip: 'Use Phone GPS for Active Point',
                onPressed: _useCurrentGpsForActivePin,
                icon: const Icon(Icons.my_location, size: 18),
              ),
              const SizedBox(width: 4),
              IconButton.filledTonal(
                tooltip: 'Swap Point 1 & Point 2',
                onPressed: () {
                  final old1 = _point1Origin;
                  _updatePoints(origin: _point2Target, target: old1);
                },
                icon: const Icon(Icons.swap_horiz, size: 18),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: SegmentedButton<ActivePinTarget>(
                  showSelectedIcon: false,
                  segments: const [
                    ButtonSegment(
                      value: ActivePinTarget.origin,
                      label: Text('Tap sets P1: O(0,0)', style: TextStyle(fontSize: 11.5)),
                    ),
                    ButtonSegment(
                      value: ActivePinTarget.target,
                      label: Text('Tap sets P2: Target', style: TextStyle(fontSize: 11.5)),
                    ),
                  ],
                  selected: {_activePin},
                  onSelectionChanged: (s) => setState(() => _activePin = s.first),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildMap() {
    return Stack(
      children: [
        FlutterMap(
          mapController: _mapController,
          options: MapOptions(
            initialCenter: _point1Origin,
            initialZoom: 17.0,
            onTap: (_, latLng) {
              if (_activePin == ActivePinTarget.origin) {
                _updatePoints(origin: latLng);
              } else {
                _updatePoints(target: latLng);
              }
            },
          ),
          children: [
            TileLayer(
              urlTemplate: _mapLayer.urlTemplate,
              userAgentPackageName: 'com.geooxy.esp32',
            ),
            PolylineLayer(
              polylines: [
                Polyline(
                  points: [_point1Origin, _point2Target],
                  color: const Color(0xFF22D3EE),
                  strokeWidth: 3.0,
                ),
              ],
            ),
            MarkerLayer(
              markers: [
                Marker(
                  point: _point1Origin,
                  width: 96,
                  height: 46,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: const Color(0xFF059669),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: const Text('P1 O(0,0)', style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold)),
                      ),
                      const Icon(Icons.location_on, color: Color(0xFF10B981), size: 24),
                    ],
                  ),
                ),
                Marker(
                  point: _point2Target,
                  width: 96,
                  height: 46,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: const Color(0xFFE11D48),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: const Text('P2 Target', style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold)),
                      ),
                      const Icon(Icons.location_on, color: Color(0xFFF43F5E), size: 24),
                    ],
                  ),
                ),
              ],
            ),
          ],
        ),
        Positioned(
          top: 8,
          right: 8,
          child: FloatingActionButton.small(
            heroTag: 'fitBounds',
            tooltip: 'Frame both points',
            onPressed: () {
              final bounds = LatLngBounds(_point1Origin, _point2Target);
              _mapController.fitCamera(
                CameraFit.bounds(bounds: bounds, padding: const EdgeInsets.all(60)),
              );
            },
            child: const Icon(Icons.center_focus_strong, size: 18),
          ),
        ),
      ],
    );
  }

  Widget _buildBottomPanel(OxyResult oxy) {
    return Container(
      decoration: const BoxDecoration(
        color: Color(0xFF0F172A),
        border: Border(top: BorderSide(color: Color(0xFF1E293B))),
      ),
      child: Column(
        children: [
          TabBar(
            controller: _tabController,
            tabs: [
              const Tab(icon: Icon(Icons.grid_on, size: 16), text: 'Oxy & Graph'),
              const Tab(icon: Icon(Icons.gamepad, size: 16), text: 'RC & STM32'),
              Tab(
                icon: Icon(
                  _bleService.isConnected ? Icons.bluetooth_connected : Icons.bluetooth,
                  size: 16,
                ),
                text: 'ESP32 BLE',
              ),
            ],
          ),
          Expanded(
            child: TabBarView(
              controller: _tabController,
              children: [
                _buildOxyTab(oxy),
                _buildRcAndTelemetryTab(oxy),
                _buildBleTab(oxy),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildOxyTab(OxyResult oxy) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(10),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                flex: 5,
                child: Column(
                  children: [
                    Row(
                      children: [
                        _metricTile('X (East)', '${oxy.x.toStringAsFixed(2)} m', const Color(0xFF22D3EE)),
                        const SizedBox(width: 6),
                        _metricTile('Y (North)', '${oxy.y.toStringAsFixed(2)} m', const Color(0xFF34D399)),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        _metricTile('Distance', '${oxy.planarDistance.toStringAsFixed(2)} m', Colors.amber),
                        const SizedBox(width: 6),
                        _metricTile('Bearing', '${oxy.compassBearingDeg.toStringAsFixed(1)}°', Colors.pinkAccent),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: const Color(0xFF1E293B),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        'O: ${oxy.origin.latitude.toStringAsFixed(6)}, ${oxy.origin.longitude.toStringAsFixed(6)}\n'
                        'P: ${oxy.target.latitude.toStringAsFixed(6)}, ${oxy.target.longitude.toStringAsFixed(6)}\n'
                        'α(CCW from +X): ${oxy.cartesianAngleDeg.toStringAsFixed(1)}° | Hav: ${oxy.geodesicDistance.toStringAsFixed(2)} m',
                        style: const TextStyle(fontSize: 10.5, fontFamily: 'monospace', color: Colors.white70),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 132,
                height: 152,
                child: CustomPaint(
                  painter: OxyPlanePainter(xMeters: oxy.x, yMeters: oxy.y),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: DropdownButtonFormField<ProjectionModel>(
                  value: _projectionModel,
                  isDense: true,
                  decoration: const InputDecoration(
                    labelText: 'Projection',
                    border: OutlineInputBorder(),
                    contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  ),
                  items: const [
                    DropdownMenuItem(value: ProjectionModel.wgs84Enu, child: Text('WGS84 ENU', style: TextStyle(fontSize: 12))),
                    DropdownMenuItem(value: ProjectionModel.spherical, child: Text('Spherical', style: TextStyle(fontSize: 12))),
                  ],
                  onChanged: (v) {
                    if (v != null) setState(() => _projectionModel = v);
                  },
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                onPressed: _showReverseOxyDialog,
                icon: const Icon(Icons.edit_location_alt, size: 16),
                label: const Text('Oxy → Map', style: TextStyle(fontSize: 12)),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _bleService.isConnected ? _transmitCurrentOxy : () => _tabController.animateTo(2),
                icon: const Icon(Icons.send, size: 16),
                label: Text(_bleService.isConnected ? 'Send' : 'BLE', style: const TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _metricTile(String title, String value, Color accent) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        decoration: BoxDecoration(
          color: const Color(0xFF1E293B),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: accent.withOpacity(0.35)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: const TextStyle(fontSize: 10, color: Colors.white60)),
            const SizedBox(height: 2),
            Text(value, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.bold, color: accent)),
          ],
        ),
      ),
    );
  }

  Widget _buildRcButton({
    required String label,
    required IconData icon,
    required String buttonCode,
    Color? color,
  }) {
    final bg = color ?? const Color(0xFF1E293B);
    return Listener(
      onPointerDown: (_) {
        if (_bleService.isConnected) {
          _bleService.sendRcCommand(buttonCode, pressed: true);
        }
      },
      onPointerUp: (_) {
        if (_bleService.isConnected) {
          _bleService.sendRcCommand(buttonCode, pressed: false);
        }
      },
      onPointerCancel: (_) {
        if (_bleService.isConnected) {
          _bleService.sendRcCommand(buttonCode, pressed: false);
        }
      },
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: () {},
          child: SizedBox(
            width: 54,
            height: 44,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 18, color: Colors.white),
                Text(label, style: const TextStyle(fontSize: 9.5, fontWeight: FontWeight.bold)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Color _l2BadgeBg(String status) {
    if (status.startsWith('TOR:')) return const Color(0xFFBE123C);
    if (status.startsWith('WARN:')) return const Color(0xFFB45309);
    if (status.startsWith('DONE:')) return const Color(0xFF047857);
    if (status.startsWith('STATE:RED_WAIT')) return const Color(0xFF991B1B);
    if (status.startsWith('STATE:L2_AVOID')) return const Color(0xFFD97706);
    if (status.startsWith('STATE:L2_')) return const Color(0xFF0369A1);
    return const Color(0xFF1E293B);
  }

  Widget _buildRcAndTelemetryTab(OxyResult oxy) {
    final l2 = _bleService.l2Status;
    final capOn = _bleService.autoCaptureOn;
    return Padding(
      padding: const EdgeInsets.all(10),
      child: Row(
        children: [
          Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              _buildRcButton(label: 'FWD', icon: Icons.arrow_upward, buttonCode: '5'),
              const SizedBox(height: 6),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _buildRcButton(label: 'LEFT', icon: Icons.arrow_back, buttonCode: '7'),
                  const SizedBox(width: 6),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFFE11D48),
                      minimumSize: const Size(54, 44),
                      padding: EdgeInsets.zero,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    ),
                    onPressed: _bleService.isConnected
                        ? () => _bleService.sendRcCommand('5', pressed: false)
                        : null,
                    child: const Text('STOP', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.bold)),
                  ),
                  const SizedBox(width: 6),
                  _buildRcButton(label: 'RIGHT', icon: Icons.arrow_forward, buttonCode: '8'),
                ],
              ),
              const SizedBox(height: 6),
              _buildRcButton(label: 'BACK', icon: Icons.arrow_downward, buttonCode: '6'),
              const SizedBox(height: 8),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: (l2.startsWith('STATE:L2_') ||
                              l2.startsWith('WARN:') ||
                              l2.startsWith('STATE:RED_WAIT'))
                          ? const Color(0xFF047857)
                          : const Color(0xFF0E7490),
                      minimumSize: const Size(54, 44),
                      padding: EdgeInsets.zero,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    ),
                    onPressed: _bleService.isConnected ? _bleService.startAutoMode : null,
                    child: const Text('AUTO', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.bold)),
                  ),
                  const SizedBox(width: 8),
                  _buildRcButton(label: 'BTN 2', icon: Icons.looks_two, buttonCode: '2', color: const Color(0xFF0E7490)),
                ],
              ),
            ],
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  margin: const EdgeInsets.only(bottom: 4),
                  decoration: BoxDecoration(
                    color: _l2BadgeBg(l2),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    l2,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.bold,
                      fontFamily: 'monospace',
                      color: Colors.white,
                    ),
                  ),
                ),
                Row(
                  children: [
                    const Text('STM32 Telemetry', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold)),
                    const Spacer(),
                    TextButton(
                      onPressed: _bleService.clearTelemetry,
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        minimumSize: const Size(36, 22),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: const Text('Clear', style: TextStyle(fontSize: 10.5)),
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                    Tooltip(
                      message: 'Toggle SD video recording on Luckfox',
                      child: FilledButton(
                        onPressed: _bleService.isConnected ? _bleService.toggleAutoCapture : null,
                        style: FilledButton.styleFrom(
                          backgroundColor: capOn ? const Color(0xFFDC2626) : const Color(0xFF334155),
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
                          minimumSize: const Size(0, 24),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                        ),
                        child: Text(
                          capOn ? 'REC SD ●' : 'Auto Capture',
                          style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold),
                        ),
                      ),
                    ),
                    Tooltip(
                      message: 'Pulse NRST pin to reset STM32',
                      child: FilledButton(
                        onPressed: _bleService.isConnected ? _bleService.sendResetStm32 : null,
                        style: FilledButton.styleFrom(
                          backgroundColor: const Color(0xFFB45309),
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
                          minimumSize: const Size(0, 24),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                        ),
                        child: const Text(
                          'Reset',
                          style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: const Color(0xFF020617),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0xFF334155)),
                    ),
                    child: _bleService.telemetryLines.isEmpty
                        ? const Center(
                            child: Text(
                              'Waiting for STM32 UART data...',
                              style: TextStyle(fontSize: 10.5, color: Colors.white54),
                              textAlign: TextAlign.center,
                            ),
                          )
                        : ListView.builder(
                            itemCount: _bleService.telemetryLines.length,
                            itemBuilder: (ctx, i) => Text(
                              _bleService.telemetryLines[i],
                              style: const TextStyle(fontSize: 10.5, fontFamily: 'monospace', color: Color(0xFF6EE7B7)),
                            ),
                          ),
                  ),
                ),
                const SizedBox(height: 6),
                FilledButton.icon(
                  onPressed: _bleService.isConnected ? _transmitCurrentOxy : () => _tabController.animateTo(2),
                  icon: const Icon(Icons.send, size: 15),
                  label: Text(
                    _bleService.isConnected ? 'Send Oxy (${oxy.x.toStringAsFixed(1)}, ${oxy.y.toStringAsFixed(1)})' : 'Connect BLE',
                    style: const TextStyle(fontSize: 11.5),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBleTab(OxyResult oxy) {
    return Padding(
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              ElevatedButton.icon(
                onPressed: _bleService.isScanning ? _bleService.stopScan : () => _bleService.startScan(),
                icon: Icon(_bleService.isScanning ? Icons.stop : Icons.bluetooth_searching, size: 16),
                label: Text(_bleService.isScanning ? 'Stop' : 'Scan ESP32', style: const TextStyle(fontSize: 12)),
              ),
              const SizedBox(width: 8),
              if (_bleService.isConnected)
                OutlinedButton(
                  onPressed: _bleService.disconnect,
                  child: const Text('Disconnect', style: TextStyle(fontSize: 12)),
                ),
              const Spacer(),
              DropdownButton<PayloadFormat>(
                value: _payloadFormat,
                items: const [
                  DropdownMenuItem(value: PayloadFormat.csv, child: Text('CSV', style: TextStyle(fontSize: 12))),
                  DropdownMenuItem(value: PayloadFormat.json, child: Text('JSON', style: TextStyle(fontSize: 12))),
                ],
                onChanged: (v) {
                  if (v != null) setState(() => _payloadFormat = v);
                },
              ),
            ],
          ),
          Row(
            children: [
              Checkbox(
                value: _autoStartOnSend,
                onChanged: (v) => setState(() => _autoStartOnSend = v ?? true),
              ),
              const Text('Auto-run', style: TextStyle(fontSize: 12)),
              Checkbox(
                value: _autoSendBle,
                onChanged: (v) => setState(() => _autoSendBle = v ?? false),
              ),
              const Text('On move', style: TextStyle(fontSize: 12)),
              const Spacer(),
              FilledButton.icon(
                onPressed: _bleService.isConnected ? _transmitCurrentOxy : null,
                icon: const Icon(Icons.send, size: 16),
                label: const Text('Transmit', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
          if (!_bleService.isConnected)
            Expanded(
              child: _bleService.scanResults.isEmpty
                  ? const Center(
                      child: Text(
                        'Tap "Scan ESP32" to find ESP32-RC-Receiver',
                        style: TextStyle(color: Colors.white54, fontSize: 12),
                      ),
                    )
                  : ListView.builder(
                      itemCount: _bleService.scanResults.length,
                      itemBuilder: (ctx, idx) {
                        final r = _bleService.scanResults[idx];
                        final name = r.device.platformName.isNotEmpty
                            ? r.device.platformName
                            : r.advertisementData.advName.isNotEmpty
                                ? r.advertisementData.advName
                                : 'Unknown BLE Device';
                        return ListTile(
                          dense: true,
                          title: Text(name, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                          subtitle: Text('${r.device.remoteId} | RSSI: ${r.rssi} dBm', style: const TextStyle(fontSize: 11)),
                          trailing: FilledButton(
                            onPressed: _bleService.isConnecting ? null : () => _bleService.connect(r.device),
                            child: const Text('Connect', style: TextStyle(fontSize: 11)),
                          ),
                        );
                      },
                    ),
            )
          else
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: const Color(0xFF064E3B),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      'Payload: ${oxy.formatPayload(_payloadFormat).trim()}',
                      style: const TextStyle(fontSize: 10.5, fontFamily: 'monospace'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Expanded(
                    child: Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: const Color(0xFF020617),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: ListView.builder(
                        itemCount: _bleService.logs.length,
                        itemBuilder: (ctx, i) => Text(
                          _bleService.logs[i],
                          style: const TextStyle(fontSize: 10.5, fontFamily: 'monospace', color: Colors.white70),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
