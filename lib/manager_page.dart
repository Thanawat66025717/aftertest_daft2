import 'package:flutter/material.dart';
import 'dart:async';
import 'dart:convert';
import 'package:flutter/services.dart' show rootBundle;
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';
import 'models/bus_model.dart';
import 'services/global_location_service.dart';
import 'package:flutter_map_animations/flutter_map_animations.dart';

/// หน้าผู้จัดการ - ดู Report ของ Feedback และคนขับรถ
class ManagerPage extends StatefulWidget {
  const ManagerPage({super.key});

  @override
  State<ManagerPage> createState() => _ManagerPageState();
}

class _ManagerPageState extends State<ManagerPage>
    with SingleTickerProviderStateMixin {
  final user = FirebaseAuth.instance.currentUser;
  late TabController _tabController;

  // Search & Filter
  String _feedbackSearch = '';
  String _feedbackTypeFilter = 'all'; // all, complain, rating

  String _driverSearch = '';
  String _driverRouteFilter = 'all'; // all, green, red, blue

  // Off-route tracking
  Map<String, DateTime> _recentOffRoutes = {};

  // Schedule Data
  Map<String, String> _startSchedule = {}; // bus_id -> route (green, red, blue)
  DateTimeRange _selectedDateRange = DateTimeRange(
    start: DateTime.now(),
    end: DateTime.now(),
  );
  String _scheduleSearch = '';
  String _scheduleFilter = 'all'; // all, assigned, unassigned

  // Active Off-Route Alert
  Map<String, dynamic>? _activeOffRouteAlert;
  Timer? _alertDismissTimer;

  // --- Live Map ---
  final MapController _liveMapController = MapController();
  List<Polyline> _liveMapPolylines = [];

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 5, vsync: this);
    _listenToOffRouteLogs();
    _loadTodaySchedule();
    _loadLiveMapRoutes();
  }

  Future<void> _loadTodaySchedule() async {
    // Load schedule for the START date of the range
    final dateStr =
        "${_selectedDateRange.start.year}-${_selectedDateRange.start.month}-${_selectedDateRange.start.day}";
    try {
      final snapshot = await FirebaseFirestore.instance
          .collection('bus_schedule')
          .doc(dateStr)
          .get();

      if (snapshot.exists && snapshot.data() != null) {
        final data = snapshot.data()!;
        setState(() {
          _startSchedule.clear();
          data.forEach((key, value) {
            _startSchedule[key] = value.toString();
          });
        });
      } else {
        setState(() {
          _startSchedule.clear();
        });
      }
    } catch (e) {
      debugPrint("Error loading schedule: $e");
    }
  }

  Future<void> _saveSchedule(String busId, String route) async {
    try {
      // Loop through all days in the selected range
      int days = _selectedDateRange.end
          .difference(_selectedDateRange.start)
          .inDays;
      if (days < 0) days = 0;

      for (int i = 0; i <= days; i++) {
        final date = _selectedDateRange.start.add(Duration(days: i));
        final dateStr = "${date.year}-${date.month}-${date.day}";

        if (route == "unassigned") {
          // Delete or set to null
          await FirebaseFirestore.instance
              .collection('bus_schedule')
              .doc(dateStr)
              .set({
                busId: FieldValue.delete(),
                'last_updated': FieldValue.serverTimestamp(),
              }, SetOptions(merge: true));
        } else {
          await FirebaseFirestore.instance
              .collection('bus_schedule')
              .doc(dateStr)
              .set({
                busId: route,
                'last_updated': FieldValue.serverTimestamp(),
              }, SetOptions(merge: true));
        }
      }

      setState(() {
        if (route == "unassigned") {
          _startSchedule.remove(busId);
        } else {
          _startSchedule[busId] = route;
        }
      });

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            route == "unassigned"
                ? "ยกเลิกเส้นทางแล้ว"
                : "บันทึกตารางเดินรถเรียบร้อย (ทั้งช่วงเวลา)",
          ),
        ),
      );
    } catch (e) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text("เกิดข้อผิดพลาด: $e")));
    }
  }

  Future<void> _clearAllSchedules() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text("ยืนยันการล้างข้อมูล"),
        content: const Text(
          "คุณแน่ใจหรือไม่ที่จะลบตารางเดินรถทั้งหมดในช่วงวันที่เลือก? ข้อมูลจะหายไปถาวร",
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text("ยกเลิก"),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text("ยืนยัน", style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      try {
        // Loop through all days in the selected range
        int days = _selectedDateRange.end
            .difference(_selectedDateRange.start)
            .inDays;
        if (days < 0) days = 0;

        for (int i = 0; i <= days; i++) {
          final date = _selectedDateRange.start.add(Duration(days: i));
          final dateStr = "${date.year}-${date.month}-${date.day}";

          await FirebaseFirestore.instance
              .collection('bus_schedule')
              .doc(dateStr)
              .delete();
        }

        setState(() {
          _startSchedule.clear();
        });

        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text("ล้างตารางเดินรถเรียบร้อยแล้ว")),
        );
      } catch (e) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text("เกิดข้อผิดพลาด: $e")));
      }
    }
  }

  void _listenToOffRouteLogs() {
    // Listen to recent off-route logs
    FirebaseFirestore.instance
        .collection('off_route_logs')
        .orderBy('timestamp', descending: true)
        .limit(1) // Just catch the latest one for banner
        .snapshots()
        .listen((snapshot) {
          if (!mounted) return;
          if (snapshot.docs.isEmpty) return;

          final data = snapshot.docs.first.data();
          final timestamp = data['timestamp'] as Timestamp?;
          if (timestamp == null) return;

          final logTime = timestamp.toDate();
          final now = DateTime.now();
          final diff = now.difference(logTime);

          // If log is recent (< 1 minute), show alert
          if (diff.inSeconds < 60) {
            setState(() {
              _activeOffRouteAlert = data;
              _activeOffRouteAlert!['id'] =
                  snapshot.docs.first.id; // Store Doc ID too
            });

            // Cancel old timer
            _alertDismissTimer?.cancel();

            // Set timer to auto-dismiss when it becomes old (> 60s)
            int remainingSeconds = 60 - diff.inSeconds;
            if (remainingSeconds < 5)
              remainingSeconds = 5; // Minimum display time 5s

            _alertDismissTimer = Timer(Duration(seconds: remainingSeconds), () {
              if (mounted) {
                setState(() {
                  _activeOffRouteAlert = null;
                });
              }
            });
          } else {
            // Log is old, clear alert
            if (_activeOffRouteAlert != null) {
              setState(() {
                _activeOffRouteAlert = null;
              });
            }
          }
        });
  }

  @override
  void dispose() {
    _alertDismissTimer?.cancel();
    _tabController.dispose();
    super.dispose();
  }

  Future<void> _handleLogout() async {
    await FirebaseAuth.instance.signOut();
    if (mounted) {
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('หน้าผู้จัดการ'),
        backgroundColor: const Color(0xFF9C27B0),
        foregroundColor: Colors.white,
        actions: [
          IconButton(
            icon: const Icon(Icons.logout),
            onPressed: _handleLogout,
            tooltip: 'ออกจากระบบ',
          ),
        ],
        bottom: TabBar(
          controller: _tabController,
          indicatorColor: Colors.white,
          labelColor: Colors.white,
          unselectedLabelColor: Colors.white70,
          isScrollable: true,
          tabAlignment: TabAlignment.start,
          tabs: const [
            Tab(icon: Icon(Icons.feedback), text: 'Feedback'),
            Tab(icon: Icon(Icons.person), text: 'คนขับรถ'),
            Tab(icon: Icon(Icons.calendar_today), text: 'จัดตาราง'),
            Tab(icon: Icon(Icons.bar_chart), text: 'รายงาน'),
            Tab(icon: Icon(Icons.map), text: 'Live Map'),
          ],
        ),
      ),
      body: Column(
        children: [
          _buildOffRouteAlertBanner(),
          Expanded(
            child: TabBarView(
              controller: _tabController,
              children: [
                _buildFeedbackTab(),
                _buildDriverTab(),
                _buildScheduleTab(),
                _buildReportTab(),
                _buildLiveMapTab(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ─── Live Map ───────────────────────────────────────────────────────────────

  Future<Polyline> _parseGeoJsonAsPolyline(
    String assetPath,
    Color color,
  ) async {
    final raw = await rootBundle.loadString(assetPath);
    final json = jsonDecode(raw);
    final List<LatLng> points = [];
    for (var feature in (json['features'] as List)) {
      final geometry = feature['geometry'];
      if (geometry['type'] == 'LineString') {
        for (var coord in (geometry['coordinates'] as List)) {
          points.add(
            LatLng((coord[1] as num).toDouble(), (coord[0] as num).toDouble()),
          );
        }
      }
    }
    return Polyline(points: points, color: color, strokeWidth: 4.0);
  }

  Future<void> _loadLiveMapRoutes() async {
    try {
      final green = await _parseGeoJsonAsPolyline(
        'assets/data/bus_route1.geojson',
        const Color(0xFF44B678),
      );
      final red = await _parseGeoJsonAsPolyline(
        'assets/data/bus_route2.geojson',
        const Color(0xFFFF3859),
      );
      final blue = await _parseGeoJsonAsPolyline(
        'assets/data/bus_route3.geojson',
        const Color(0xFF1177FC),
      );
      if (mounted) {
        setState(() => _liveMapPolylines = [green, red, blue]);
      }
    } catch (e) {
      debugPrint('Live map route load error: $e');
    }
  }

  Color _busColor(String routeColor) {
    switch (routeColor.toLowerCase()) {
      case 'green':
        return const Color(0xFF44B678);
      case 'red':
        return const Color(0xFFFF3859);
      case 'blue':
        return const Color(0xFF1177FC);
      default:
        return Colors.purple;
    }
  }

  String _busIconAsset(String routeColor) {
    switch (routeColor.toLowerCase()) {
      case 'green':
        return 'assets/images/bus_green.png';
      case 'red':
        return 'assets/images/bus_red.png';
      case 'blue':
        return 'assets/images/bus_blue.png';
      default:
        return 'assets/images/busiconall.png';
    }
  }

  /// คืน label + สี schedule ปัจจุบันของสายหน้ามอ
  /// 05:00-13:59 → วิ่งปกติ   14:00-00:00 → เข้า PKY
  ({String label, String sub, Color color}) _greenRouteMode() {
    final now = DateTime.now();
    final mins = now.hour * 60 + now.minute;
    // 05:00 = 300  13:59 = 839   14:00 = 840  00:00 = 0
    final isNormal = mins >= 300 && mins <= 839;
    if (isNormal) {
      return (
        label: 'สายหน้ามอ: วิ่งปกติ',
        sub: '05:00 – 13:59  วิ่งเส้นทางปกติ',
        color: const Color(0xFF44B678),
      );
    }
    return (
      label: 'สายหน้ามอ: เข้า PKY',
      sub: '14:00 – 00:00  วิ่งเข้าหอพัก PKY',
      color: const Color(0xFFFF8C00),
    );
  }

  Widget _buildLiveMapTab() {
    const kUniversity = LatLng(19.03011372185138, 99.89781512200192);
    return Consumer<GlobalLocationService>(
      builder: (context, locationService, _) {
        final buses = locationService.buses;
        return Stack(
          children: [
            FlutterMap(
              mapController: _liveMapController,
              options: const MapOptions(
                initialCenter: kUniversity,
                initialZoom: 16.5,
              ),
              children: [
                TileLayer(
                  urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                  userAgentPackageName: 'com.upbus.app',
                ),
                // แสดงจุดพักรถ (Rest Stop Areas)
                CircleLayer(
                  circles: locationService.restStops.map((center) {
                    return CircleMarker(
                      point: center,
                      color: Colors.green.withOpacity(0.2),
                      borderColor: Colors.green.withOpacity(0.5),
                      borderStrokeWidth: 1,
                      radius: 150, // 150 meters
                      useRadiusInMeter: true,
                    );
                  }).toList(),
                ),
                // แสดงจุดพักรถ (Rest Stop Areas)
                CircleLayer(
                  circles: locationService.restStops.map((center) {
                    return CircleMarker(
                      point: center,
                      color: Colors.green.withOpacity(0.2),
                      borderColor: Colors.green.withOpacity(0.5),
                      borderStrokeWidth: 1,
                      radius: 150, // 150 meters
                      useRadiusInMeter: true,
                    );
                  }).toList(),
                ),
                PolylineLayer(polylines: _liveMapPolylines),
                AnimatedMarkerLayer(
                  markers: buses.map((Bus bus) {
                    final isOffRoute = locationService.isOffRoute(bus.id);
                    final routeColor = _busColor(bus.routeColor);
                    final iconPath = _busIconAsset(bus.routeColor);

                    return AnimatedMarker(
                      key: ValueKey(bus.id),
                      point: bus.position,
                      width: 64,
                      height: 72,
                      duration: const Duration(milliseconds: 500),
                      curve: Curves.linear,
                      builder: (context, animation) => Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          // ป้ายเลขรถ
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: routeColor,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              bus.name.replaceAll('รถเบอร์ ', ''),
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 9,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          const SizedBox(height: 2),
                          // ไอคอนรถ + badge
                          Stack(
                            clipBehavior: Clip.none,
                            children: [
                              Container(
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(8),
                                  boxShadow: [
                                    BoxShadow(
                                      color: routeColor.withValues(alpha: 0.4),
                                      blurRadius: 6,
                                      offset: const Offset(0, 2),
                                    ),
                                  ],
                                ),
                                child: Image.asset(
                                  iconPath,
                                  width: 42,
                                  height: 42,
                                  fit: BoxFit.contain,
                                ),
                              ),
                              // ⚠ badge ถ้า off-route
                              if (isOffRoute)
                                Positioned(
                                  top: -4,
                                  right: -4,
                                  child: Container(
                                    width: 18,
                                    height: 18,
                                    decoration: const BoxDecoration(
                                      color: Colors.orange,
                                      shape: BoxShape.circle,
                                    ),
                                    child: const Center(
                                      child: Text(
                                        '!',
                                        style: TextStyle(
                                          color: Colors.white,
                                          fontSize: 11,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                    );
                  }).toList(),
                ),
              ],
            ),

            // Legend
            Positioned(
              bottom: 16,
              left: 16,
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.92),
                  borderRadius: BorderRadius.circular(12),
                  boxShadow: const [
                    BoxShadow(
                      color: Colors.black26,
                      blurRadius: 6,
                      offset: Offset(0, 2),
                    ),
                  ],
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _legendRow(const Color(0xFF44B678), 'สายหน้ามอ (เขียว)'),
                    const SizedBox(height: 4),
                    _legendRow(const Color(0xFFFF3859), 'สายหอพัก (แดง)'),
                    const SizedBox(height: 4),
                    _legendRow(const Color(0xFF1177FC), 'สาย ICT (น้ำเงิน)'),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Container(
                          width: 18,
                          height: 18,
                          decoration: const BoxDecoration(
                            color: Colors.orange,
                            shape: BoxShape.circle,
                          ),
                          child: const Center(
                            child: Text(
                              '!',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        const Text(
                          'ออกนอกเส้นทาง',
                          style: TextStyle(fontSize: 12),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),

            // ปุ่ม center
            Positioned(
              bottom: 16,
              right: 16,
              child: FloatingActionButton.small(
                heroTag: 'live_map_center',
                backgroundColor: Colors.white,
                foregroundColor: Colors.black87,
                onPressed: () => _liveMapController.move(kUniversity, 16.5),
                child: const Icon(Icons.center_focus_strong),
              ),
            ),
            // Schedule banner ด้านบน
            Positioned(
              top: 8,
              left: 12,
              right: 12,
              child: Builder(
                builder: (_) {
                  final mode = _greenRouteMode();
                  final now = DateTime.now();
                  final timeStr =
                      '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
                  return Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: mode.color,
                      borderRadius: BorderRadius.circular(12),
                      boxShadow: const [
                        BoxShadow(
                          color: Colors.black26,
                          blurRadius: 6,
                          offset: Offset(0, 2),
                        ),
                      ],
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.schedule,
                          color: Colors.white,
                          size: 20,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                mode.label,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 13,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              Text(
                                mode.sub,
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 11,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Text(
                          timeStr,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),

            // ไม่มีรถเลย
            if (buses.isEmpty)
              Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 12,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black54,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: const Text(
                    'ยังไม่มีรถออนไลน์',
                    style: TextStyle(color: Colors.white, fontSize: 16),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _legendRow(Color color, String label) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 14,
          height: 14,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 8),
        Text(label, style: const TextStyle(fontSize: 12)),
      ],
    );
  }

  Widget _buildOffRouteAlertBanner() {
    if (_activeOffRouteAlert == null) return const SizedBox.shrink();

    final data = _activeOffRouteAlert!;
    final busName = data['bus_name'] ?? 'ไม่ระบุ';
    final dist = data['deviation_meters'] ?? 0.0;
    final driverName = data['driver_name'];
    final routeId = data['route_id'] ?? '-';

    String message = "รถ$busName (สาย $routeId) ";
    if (driverName != null && driverName.toString().isNotEmpty) {
      message += "(คนขับ: $driverName) ";
    }
    message +=
        "ออกนอกเส้นทาง ${double.parse(dist.toString()).toStringAsFixed(0)} ม.";

    return Container(
      margin: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [Colors.red.shade700, Colors.red.shade400],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(16),
        boxShadow: [
          BoxShadow(
            color: Colors.red.withOpacity(0.4),
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () {
            // 1. Switch to Driver Tab (Index 1)
            _tabController.animateTo(1);
            // 2. Show detailed popup
            _showOffRouteDetail(data);
          },
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Colors.white.withOpacity(0.2),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.warning_amber_rounded,
                    color: Colors.white,
                    size: 32,
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        "⚠️ แจ้งเตือนด่วน!",
                        style: TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                          fontSize: 18,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        message,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 14,
                          height: 1.4,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                const Icon(
                  Icons.arrow_forward_ios,
                  color: Colors.white70,
                  size: 16,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _showOffRouteDetail(Map<String, dynamic> data) {
    showDialog(
      context: context,
      builder: (ctx) => Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        elevation: 10,
        backgroundColor: Colors.white,
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.red.shade50,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.warning,
                  color: Colors.red.shade700,
                  size: 40,
                ),
              ),
              const SizedBox(height: 16),
              const Text(
                "พบรถออกนอกเส้นทาง",
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.bold,
                  color: Colors.black87,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                "กรุณาตรวจสอบสถานะคนขับและเส้นทาง",
                style: TextStyle(fontSize: 14, color: Colors.grey.shade600),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 24),
              _detailRow("🚌 เบอร์รถ", data['bus_name']),
              _detailRow("🛣️ สายรถ", data['route_id']),
              if (data['driver_name'] != null)
                _detailRow("👨‍✈️ คนขับ", data['driver_name']),
              _detailRow(
                "📏 ระยะทางเบี่ยงออก",
                "${double.parse(data['deviation_meters'].toString()).toStringAsFixed(1)} เมตร",
              ),
              const SizedBox(height: 24),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: () => Navigator.pop(ctx),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.red,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    elevation: 0,
                  ),
                  child: const Text(
                    "กำลังดำเนินการตรวจสอบ",
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _detailRow(String label, String? value) {
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.grey.shade50,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.grey.shade200),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: TextStyle(
              fontWeight: FontWeight.w600,
              color: Colors.grey.shade700,
            ),
          ),
          Text(
            value ?? '-',
            style: const TextStyle(
              fontWeight: FontWeight.bold,
              color: Colors.black87,
            ),
          ),
        ],
      ),
    );
  }

  /// Tab 3: จัดตารางเดินรถ (Assign Routes)
  Widget _buildScheduleTab() {
    // Mock List of Buses (Bus 1 - 10)
    // In real app, you might fetch this from a 'buses' collection
    final List<String> busIds = List.generate(
      30,
      (index) => 'bus_${index + 1}',
    );

    // Calculate Counts & Filter

    final filteredBusIds = busIds.where((busId) {
      final isAssigned = _startSchedule[busId] != null;
      // Filter by Search (Bus Number)
      if (_scheduleSearch.isNotEmpty && !busId.contains(_scheduleSearch)) {
        return false;
      }
      // Filter by Status
      if (_scheduleFilter == 'assigned' && !isAssigned) return false;
      if (_scheduleFilter == 'unassigned' && isAssigned) return false;

      return true;
    }).toList();

    return Column(
      children: [
        // Date Header
        Container(
          padding: const EdgeInsets.all(16),
          color: Colors.grey.shade100,
          child: Column(
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: InkWell(
                      onTap: () async {
                        final picked = await showDateRangePicker(
                          context: context,
                          firstDate: DateTime.now(),
                          lastDate: DateTime.now().add(
                            const Duration(days: 365),
                          ),
                          initialDateRange: _selectedDateRange,
                        );
                        if (picked != null) {
                          setState(() {
                            _selectedDateRange = picked;
                          });
                          _loadTodaySchedule(); // Reload for start date
                        }
                      },
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              const Icon(
                                Icons.date_range,
                                color: Colors.purple,
                              ),
                              const SizedBox(width: 8),
                              Text(
                                "ระยะเวลา:",
                                style: TextStyle(
                                  color: Colors.purple.shade900,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            "${_selectedDateRange.start.day}/${_selectedDateRange.start.month}/${_selectedDateRange.start.year} - "
                            "${_selectedDateRange.end.day}/${_selectedDateRange.end.month}/${_selectedDateRange.end.year}",
                            style: const TextStyle(fontSize: 16),
                          ),
                          const Text(
                            "(แตะเพื่อเปลี่ยน)",
                            style: TextStyle(color: Colors.grey, fontSize: 12),
                          ),
                        ],
                      ),
                    ),
                  ),
                  // Reset All Schedules Button
                  if (_startSchedule.isNotEmpty)
                    TextButton.icon(
                      onPressed: _clearAllSchedules,
                      icon: const Icon(Icons.delete_forever),
                      label: const Text("รีเซ็ตทั้งหมด"),
                      style: TextButton.styleFrom(
                        foregroundColor: Colors.red,
                        backgroundColor: Colors.red.shade50,
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
        // Search & Filter for Schedule
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          color: Colors.white,
          child: Column(
            children: [
              TextField(
                decoration: InputDecoration(
                  hintText: 'ค้นหาเบอร์รถ...',
                  prefixIcon: const Icon(Icons.search),
                  filled: true,
                  fillColor: Colors.white,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                  contentPadding: const EdgeInsets.symmetric(vertical: 0),
                  suffixIcon: _scheduleSearch.isNotEmpty
                      ? IconButton(
                          icon: const Icon(Icons.clear),
                          onPressed: () => setState(() => _scheduleSearch = ''),
                        )
                      : null,
                ),
                controller: TextEditingController(text: _scheduleSearch)
                  ..selection = TextSelection.fromPosition(
                    TextPosition(offset: _scheduleSearch.length),
                  ),
                onChanged: (value) {
                  // Update state without resetting controller every time if possible,
                  // but here we just set state. Controller needs to be managed or just use local var
                  // To keep it simple in this replace, we just update state.
                  // BUT setting controller in build is bad practice.
                  // Let's just use onChanged and not force controller text here if consistent.
                  setState(() => _scheduleSearch = value);
                },
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  const Text(
                    "สถานะ: ",
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          _buildScheduleFilterChip("ทั้งหมด", "all", busIds),
                          const SizedBox(width: 8),
                          _buildScheduleFilterChip(
                            "เลือกแล้ว",
                            "assigned",
                            busIds,
                          ),
                          const SizedBox(width: 8),
                          _buildScheduleFilterChip(
                            "ว่าง",
                            "unassigned",
                            busIds,
                          ),
                          const SizedBox(width: 8),
                          if (_scheduleFilter != 'all' ||
                              _scheduleSearch.isNotEmpty)
                            TextButton.icon(
                              onPressed: () {
                                setState(() {
                                  _scheduleFilter = 'all';
                                  _scheduleSearch = '';
                                });
                              },
                              icon: const Icon(Icons.refresh, size: 16),
                              label: const Text("รีเซ็ต"),
                              style: TextButton.styleFrom(
                                foregroundColor: Colors.red,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.separated(
            padding: const EdgeInsets.all(16),
            itemCount: filteredBusIds.length,
            separatorBuilder: (context, index) => const Divider(),
            itemBuilder: (context, index) {
              final busId = filteredBusIds[index];
              final currentRoute =
                  _startSchedule[busId]; // green, red, blue, null

              return ListTile(
                leading: CircleAvatar(
                  backgroundColor: Colors.purple.shade50,
                  foregroundColor: Colors.purple,
                  child: Text(busId.split('_').last),
                ),
                title: Text("รถเบอร์ ${busId.split('_').last}"),
                subtitle: Text(
                  currentRoute == null
                      ? "ยังไม่ระบุเส้นทาง"
                      : "สาย: ${_currentRouteLabel(currentRoute)}",
                  style: TextStyle(
                    color: currentRoute == null
                        ? Colors.grey
                        : _getRouteColor(currentRoute),
                  ),
                ),
                trailing: DropdownButton<String>(
                  value: currentRoute,
                  hint: const Text("เลือกสาย"),
                  underline: Container(),
                  items: const [
                    DropdownMenuItem(
                      value: "green",
                      child: Row(
                        children: [
                          Icon(Icons.circle, color: Colors.green, size: 12),
                          SizedBox(width: 8),
                          Text("สายหน้ามอ (เขียว)"),
                        ],
                      ),
                    ),
                    DropdownMenuItem(
                      value: "red",
                      child: Row(
                        children: [
                          Icon(Icons.circle, color: Colors.red, size: 12),
                          SizedBox(width: 8),
                          Text("สายหอพัก (แดง)"),
                        ],
                      ),
                    ),
                    DropdownMenuItem(
                      value: "blue",
                      child: Row(
                        children: [
                          Icon(Icons.circle, color: Colors.blue, size: 12),
                          SizedBox(width: 8),
                          Text("สาย ICT (น้ำเงิน)"),
                        ],
                      ),
                    ),
                    DropdownMenuItem(
                      value: "unassigned",
                      child: Row(
                        children: [
                          Icon(Icons.cancel, color: Colors.grey, size: 12),
                          SizedBox(width: 8),
                          Text("ยกเลิก / ไม่ระบุ"),
                        ],
                      ),
                    ),
                  ],
                  onChanged: (value) {
                    if (value != null) {
                      _saveSchedule(busId, value);
                    }
                  },
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  String _currentRouteLabel(String? route) {
    switch (route) {
      case 'green':
        return 'หน้ามอ (เขียว)';
      case 'red':
        return 'หอพัก (แดง)';
      case 'blue':
        return 'ICT (น้ำเงิน)';
      default:
        return '-';
    }
  }

  Color _getRouteColor(String? route) {
    switch (route) {
      case 'green':
        return Colors.green;
      case 'red':
        return Colors.red;
      case 'blue':
        return Colors.blue;
      default:
        return Colors.black;
    }
  }

  Widget _buildScheduleFilterChip(
    String label,
    String value,
    List<String> allBuses,
  ) {
    int count = 0;
    if (value == 'all') {
      count = allBuses.length;
    } else if (value == 'assigned') {
      count = allBuses.where((b) => _startSchedule[b] != null).length;
    } else if (value == 'unassigned') {
      count = allBuses.where((b) => _startSchedule[b] == null).length;
    }

    final isSelected = _scheduleFilter == value;
    return ChoiceChip(
      label: Text("$label ($count)"),
      selected: isSelected,
      onSelected: (selected) {
        if (selected) setState(() => _scheduleFilter = value);
      },
      selectedColor: Colors.purple.shade100,
      labelStyle: TextStyle(
        color: isSelected ? Colors.purple.shade900 : Colors.black87,
        fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
      ),
    );
  }

  /// Tab 1: รายงาน Feedback (จาก Firestore collection 'feedback')
  Widget _buildFeedbackTab() {
    // ... (Keep existing code same)
    return Column(
      children: [
        // Search & Filter Bar
        Container(
          padding: const EdgeInsets.all(12),
          color: Colors.grey.shade100,
          child: Column(
            children: [
              // Search
              TextField(
                decoration: InputDecoration(
                  hintText: 'ค้นหาข้อความ...',
                  prefixIcon: const Icon(Icons.search),
                  filled: true,
                  fillColor: Colors.white,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                  contentPadding: const EdgeInsets.symmetric(vertical: 0),
                ),
                onChanged: (value) => setState(() => _feedbackSearch = value),
              ),
              const SizedBox(height: 8),
              // Filter chips
              Row(
                children: [
                  const Text(
                    'ประเภท: ',
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(width: 8),
                  _filterChip(
                    'ทั้งหมด',
                    'all',
                    _feedbackTypeFilter,
                    (v) => setState(() => _feedbackTypeFilter = v),
                  ),
                  const SizedBox(width: 8),
                  _filterChip(
                    'ร้องเรียน',
                    'complain',
                    _feedbackTypeFilter,
                    (v) => setState(() => _feedbackTypeFilter = v),
                  ),
                  const SizedBox(width: 8),
                  _filterChip(
                    'ให้คะแนน',
                    'rating',
                    _feedbackTypeFilter,
                    (v) => setState(() => _feedbackTypeFilter = v),
                  ),
                ],
              ),
            ],
          ),
        ),
        // Feedback List
        Expanded(
          child: StreamBuilder<QuerySnapshot>(
            stream: FirebaseFirestore.instance
                .collection('feedback')
                .orderBy('timestamp', descending: true)
                .snapshots(),
            builder: (context, snapshot) {
              if (snapshot.connectionState == ConnectionState.waiting) {
                return const Center(child: CircularProgressIndicator());
              }

              if (snapshot.hasError) {
                return Center(child: Text('เกิดข้อผิดพลาด: ${snapshot.error}'));
              }

              var feedbacks = snapshot.data?.docs ?? [];

              // Apply filters
              feedbacks = feedbacks.where((doc) {
                final data = doc.data() as Map<String, dynamic>;
                final message = (data['message'] ?? '')
                    .toString()
                    .toLowerCase();
                final type = data['type'] ?? 'complain';

                // Search filter
                if (_feedbackSearch.isNotEmpty &&
                    !message.contains(_feedbackSearch.toLowerCase())) {
                  return false;
                }

                // Type filter
                if (_feedbackTypeFilter != 'all' &&
                    type != _feedbackTypeFilter) {
                  return false;
                }

                return true;
              }).toList();

              if (feedbacks.isEmpty) {
                return const Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.inbox, size: 80, color: Colors.grey),
                      SizedBox(height: 16),
                      Text(
                        'ไม่พบ Feedback',
                        style: TextStyle(color: Colors.grey),
                      ),
                    ],
                  ),
                );
              }

              return ListView.builder(
                padding: const EdgeInsets.all(16),
                itemCount: feedbacks.length,
                itemBuilder: (context, index) {
                  final doc = feedbacks[index];
                  final data = doc.data() as Map<String, dynamic>;
                  final message = data['message'] ?? '';
                  final rating = data['rating'] ?? 0;
                  final type = data['type'] ?? 'complain';
                  final timestamp = data['timestamp'] as Timestamp?;
                  final dateStr = timestamp != null
                      ? '${timestamp.toDate().day}/${timestamp.toDate().month}/${timestamp.toDate().year} ${timestamp.toDate().hour}:${timestamp.toDate().minute.toString().padLeft(2, '0')}'
                      : '-';

                  return GestureDetector(
                    onTap: () => _showFeedbackDetail(
                      context,
                      message: message,
                      type: type,
                      rating: rating,
                      dateStr: dateStr,
                    ),
                    child: Card(
                      margin: const EdgeInsets.only(bottom: 12),
                      elevation: 2,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 4,
                                  ),
                                  decoration: BoxDecoration(
                                    color: type == 'complain'
                                        ? Colors.red.shade100
                                        : Colors.green.shade100,
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Text(
                                    type == 'complain'
                                        ? 'ร้องเรียน'
                                        : 'ให้คะแนน',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: type == 'complain'
                                          ? Colors.red.shade700
                                          : Colors.green.shade700,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                if (type == 'rating')
                                  Row(
                                    children: List.generate(5, (i) {
                                      return Icon(
                                        i < rating
                                            ? Icons.star
                                            : Icons.star_border,
                                        color: Colors.amber,
                                        size: 18,
                                      );
                                    }),
                                  ),
                                const Spacer(),
                                Text(
                                  dateStr,
                                  style: TextStyle(
                                    color: Colors.grey[600],
                                    fontSize: 11,
                                  ),
                                ),
                                const SizedBox(width: 4),
                                const Icon(
                                  Icons.chevron_right,
                                  color: Colors.grey,
                                ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            Text(
                              message,
                              style: const TextStyle(fontSize: 14),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }

  /// Tab 2: รายชื่อคนขับรถ (จาก Realtime Database path 'GPS')
  Widget _buildDriverTab() {
    return Column(
      children: [
        // Search & Filter Bar
        Container(
          padding: const EdgeInsets.all(12),
          color: Colors.grey.shade100,
          child: Column(
            children: [
              // Search
              TextField(
                decoration: InputDecoration(
                  hintText: 'ค้นหาชื่อคนขับ...',
                  prefixIcon: const Icon(Icons.search),
                  filled: true,
                  fillColor: Colors.white,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                  contentPadding: const EdgeInsets.symmetric(vertical: 0),
                ),
                onChanged: (value) => setState(() => _driverSearch = value),
              ),
              const SizedBox(height: 8),
              // Filter chips
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    const Text(
                      'สาย: ',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(width: 8),
                    _filterChip(
                      'ทั้งหมด',
                      'all',
                      _driverRouteFilter,
                      (v) => setState(() => _driverRouteFilter = v),
                    ),
                    const SizedBox(width: 8),
                    _routeFilterChip('หน้ามอ', 'green', Colors.green),
                    const SizedBox(width: 8),
                    _routeFilterChip('หอพัก', 'red', Colors.red),
                    const SizedBox(width: 8),
                    _routeFilterChip('ICT', 'blue', Colors.blue),
                  ],
                ),
              ),
            ],
          ),
        ),
        // Driver List
        Expanded(
          child: StreamBuilder<DatabaseEvent>(
            stream: FirebaseDatabase.instance.ref('GPS').onValue,
            builder: (context, snapshot) {
              if (snapshot.connectionState == ConnectionState.waiting) {
                return const Center(child: CircularProgressIndicator());
              }

              if (snapshot.hasError) {
                return Center(child: Text('เกิดข้อผิดพลาด: ${snapshot.error}'));
              }

              final data = snapshot.data?.snapshot.value;
              if (data == null) {
                return const Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.person_off, size: 80, color: Colors.grey),
                      SizedBox(height: 16),
                      Text(
                        'ยังไม่มีข้อมูลคนขับ',
                        style: TextStyle(color: Colors.grey),
                      ),
                    ],
                  ),
                );
              }

              // Parse GPS data to get drivers
              List<Map<String, dynamic>> drivers = [];
              if (data is Map) {
                data.forEach((busId, busData) {
                  if (busData is Map) {
                    Map<dynamic, dynamic> driverData = busData;
                    if (busData.containsKey(busId) && busData[busId] is Map) {
                      driverData = busData[busId];
                    }

                    final driverName =
                        driverData['driverName']?.toString() ?? '';
                    final routeColor =
                        driverData['routeColor']?.toString() ?? '';
                    final lat = busData['lat'];
                    final lng = busData['lng'];

                    // Check off-route status
                    final isOffRoute = _recentOffRoutes.containsKey(
                      busId.toString(),
                    );

                    if (driverName.isNotEmpty) {
                      drivers.add({
                        'busId': busId,
                        'driverName': driverName,
                        'routeColor': routeColor,
                        'isActive': lat != null && lng != null,
                        'isOffRoute': isOffRoute,
                      });
                    }
                  }
                });
              }

              // Apply filters
              drivers = drivers.where((driver) {
                final name = (driver['driverName'] ?? '')
                    .toString()
                    .toLowerCase();
                final route = (driver['routeColor'] ?? '')
                    .toString()
                    .toLowerCase();

                // Search filter
                if (_driverSearch.isNotEmpty &&
                    !name.contains(_driverSearch.toLowerCase())) {
                  return false;
                }

                // Route filter
                if (_driverRouteFilter != 'all' &&
                    route != _driverRouteFilter) {
                  return false;
                }

                return true;
              }).toList();

              if (drivers.isEmpty) {
                return const Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.person_off, size: 80, color: Colors.grey),
                      SizedBox(height: 16),
                      Text('ไม่พบคนขับ', style: TextStyle(color: Colors.grey)),
                    ],
                  ),
                );
              }

              return ListView.builder(
                padding: const EdgeInsets.all(16),
                itemCount: drivers.length,
                itemBuilder: (context, index) {
                  final driver = drivers[index];
                  final busId = driver['busId'] ?? '';
                  final driverName = driver['driverName'] ?? 'ไม่ระบุชื่อ';
                  final routeColor = driver['routeColor'] ?? '';
                  final isActive = driver['isActive'] ?? false;
                  final isOffRoute = driver['isOffRoute'] ?? false;

                  Color routeColorValue = Colors.purple;
                  String routeName = 'ไม่ระบุ';
                  if (routeColor.toLowerCase() == 'green') {
                    routeColorValue = Colors.green;
                    routeName = 'สายหน้ามอ';
                  } else if (routeColor.toLowerCase() == 'red') {
                    routeColorValue = Colors.red;
                    routeName = 'สายหอพัก';
                  } else if (routeColor.toLowerCase() == 'blue') {
                    routeColorValue = Colors.blue;
                    routeName = 'สาย ICT';
                  }

                  return GestureDetector(
                    onTap: () => _showDriverDetail(
                      context,
                      driverName: driverName,
                      busId: busId,
                      routeName: routeName,
                      routeColor: routeColorValue,
                      isActive: isActive,
                    ),
                    child: Card(
                      margin: const EdgeInsets.only(bottom: 12),
                      elevation: 3,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                        side: BorderSide(
                          color: isOffRoute
                              ? const Color(0xFFFFC107) // Amber/Yellow border
                              : (isActive
                                    ? routeColorValue
                                    : Colors.grey.shade300),
                          width: isOffRoute
                              ? 4
                              : 2, // Thicker border for yellow
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Row(
                          children: [
                            Container(
                              width: 60,
                              height: 60,
                              decoration: BoxDecoration(
                                color: routeColorValue.withValues(alpha: 0.15),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: routeColorValue,
                                  width: 2,
                                ),
                              ),
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Icon(
                                    Icons.person,
                                    color: routeColorValue,
                                    size: 28,
                                  ),
                                  Text(
                                    busId.replaceAll('bus_', '#'),
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.bold,
                                      color: routeColorValue,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 16),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    driverName,
                                    style: const TextStyle(
                                      fontSize: 18,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  Row(
                                    children: [
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 10,
                                          vertical: 4,
                                        ),
                                        decoration: BoxDecoration(
                                          color: routeColorValue,
                                          borderRadius: BorderRadius.circular(
                                            12,
                                          ),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            const Icon(
                                              Icons.route,
                                              color: Colors.white,
                                              size: 14,
                                            ),
                                            const SizedBox(width: 4),
                                            Text(
                                              'กำลังขับ $routeName',
                                              style: const TextStyle(
                                                color: Colors.white,
                                                fontSize: 12,
                                                fontWeight: FontWeight.bold,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                  // Warning Label
                                  if (isOffRoute)
                                    Padding(
                                      padding: const EdgeInsets.only(top: 6.0),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: Colors.amber.shade50,
                                          borderRadius: BorderRadius.circular(
                                            4,
                                          ),
                                          border: Border.all(
                                            color: Colors.amber.shade700,
                                          ),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Icon(
                                              Icons.warning_amber_rounded,
                                              size: 14,
                                              color: Colors.amber.shade900,
                                            ),
                                            const SizedBox(width: 4),
                                            Text(
                                              "ออกนอกเส้นทาง!",
                                              style: TextStyle(
                                                color: Colors.amber.shade900,
                                                fontSize: 12,
                                                fontWeight: FontWeight.bold,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            Column(
                              children: [
                                Container(
                                  width: 16,
                                  height: 16,
                                  decoration: BoxDecoration(
                                    color: isActive
                                        ? Colors.green
                                        : Colors.grey,
                                    shape: BoxShape.circle,
                                    boxShadow: isActive
                                        ? [
                                            BoxShadow(
                                              color: Colors.green.withValues(
                                                alpha: 0.5,
                                              ),
                                              blurRadius: 8,
                                              spreadRadius: 2,
                                            ),
                                          ]
                                        : null,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  isActive ? 'LIVE' : 'OFF',
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.bold,
                                    color: isActive
                                        ? Colors.green
                                        : Colors.grey,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                const Icon(
                                  Icons.chevron_right,
                                  color: Colors.grey,
                                  size: 20,
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _filterChip(
    String label,
    String value,
    String currentValue,
    Function(String) onSelect,
  ) {
    final isSelected = currentValue == value;
    return GestureDetector(
      onTap: () => onSelect(value),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: isSelected ? const Color(0xFF9C27B0) : Colors.white,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: isSelected ? const Color(0xFF9C27B0) : Colors.grey.shade300,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: isSelected ? Colors.white : Colors.black87,
            fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
            fontSize: 12,
          ),
        ),
      ),
    );
  }

  Widget _routeFilterChip(String label, String value, Color color) {
    final isSelected = _driverRouteFilter == value;
    return GestureDetector(
      onTap: () => setState(() => _driverRouteFilter = value),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: isSelected ? color : Colors.white,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: color, width: 2),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 10,
              height: 10,
              decoration: BoxDecoration(
                color: isSelected ? Colors.white : color,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                color: isSelected ? Colors.white : color,
                fontWeight: FontWeight.bold,
                fontSize: 12,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// แสดง Dialog รายละเอียด Feedback
  void _showFeedbackDetail(
    BuildContext context, {
    required String message,
    required String type,
    required int rating,
    required String dateStr,
  }) {
    showDialog(
      context: context,
      builder: (context) => Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        child: Container(
          constraints: const BoxConstraints(maxWidth: 400),
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Header
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: type == 'complain'
                          ? Colors.red.shade100
                          : Colors.green.shade100,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          type == 'complain' ? Icons.warning : Icons.star,
                          size: 16,
                          color: type == 'complain'
                              ? Colors.red.shade700
                              : Colors.amber,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          type == 'complain' ? 'ร้องเรียน' : 'ให้คะแนน',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: type == 'complain'
                                ? Colors.red.shade700
                                : Colors.green.shade700,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                    iconSize: 24,
                  ),
                ],
              ),
              const SizedBox(height: 16),
              // Rating (if applicable)
              if (type == 'rating') ...[
                Row(
                  children: [
                    const Text(
                      'ความพึงพอใจ: ',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                    Row(
                      children: List.generate(5, (i) {
                        return Icon(
                          i < rating ? Icons.star : Icons.star_border,
                          color: Colors.amber,
                          size: 24,
                        );
                      }),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
              ],
              // Message
              const Text(
                'ข้อความ:',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
              ),
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.grey.shade100,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  message,
                  style: const TextStyle(fontSize: 15, height: 1.5),
                ),
              ),
              const SizedBox(height: 16),
              // Date
              Row(
                children: [
                  const Icon(Icons.access_time, size: 16, color: Colors.grey),
                  const SizedBox(width: 4),
                  Text(
                    dateStr,
                    style: TextStyle(color: Colors.grey[600], fontSize: 13),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// แสดง Dialog รายละเอียดคนขับ
  void _showDriverDetail(
    BuildContext context, {
    required String driverName,
    required String busId,
    required String routeName,
    required Color routeColor,
    required bool isActive,
  }) {
    showDialog(
      context: context,
      builder: (context) => Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        child: Container(
          constraints: const BoxConstraints(maxWidth: 400),
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Driver Avatar
              Container(
                width: 100,
                height: 100,
                decoration: BoxDecoration(
                  color: routeColor.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: routeColor, width: 3),
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.person, color: routeColor, size: 50),
                    Text(
                      busId.replaceAll('bus_', 'รถ #'),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: routeColor,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              // Driver Name
              Text(
                driverName,
                style: const TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.bold,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 12),
              // Route Badge
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: routeColor,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.route, color: Colors.white, size: 18),
                    const SizedBox(width: 6),
                    Text(
                      'กำลังขับ $routeName',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 14,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 20),
              // Status
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: isActive ? Colors.green.shade50 : Colors.grey.shade100,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: isActive ? Colors.green : Colors.grey,
                    width: 2,
                  ),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Container(
                      width: 20,
                      height: 20,
                      decoration: BoxDecoration(
                        color: isActive ? Colors.green : Colors.grey,
                        shape: BoxShape.circle,
                        boxShadow: isActive
                            ? [
                                BoxShadow(
                                  color: Colors.green.withValues(alpha: 0.5),
                                  blurRadius: 10,
                                  spreadRadius: 3,
                                ),
                              ]
                            : null,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Text(
                      isActive ? 'กำลังให้บริการ' : 'ไม่ได้ให้บริการ',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                        color: isActive ? Colors.green.shade700 : Colors.grey,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              // Bus Info
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.grey.shade100,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  children: [
                    _infoRow(Icons.directions_bus, 'รหัสรถ', busId),
                    const SizedBox(height: 8),
                    _infoRow(Icons.person, 'ชื่อคนขับ', driverName),
                    const SizedBox(height: 8),
                    _infoRow(Icons.route, 'เส้นทาง', routeName),
                  ],
                ),
              ),
              const SizedBox(height: 20),
              // Close Button
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: () => Navigator.pop(context),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF9C27B0),
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  child: const Text(
                    'ปิด',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _infoRow(IconData icon, String label, String value) {
    return Row(
      children: [
        Icon(icon, size: 18, color: Colors.grey),
        const SizedBox(width: 8),
        Text('$label: ', style: const TextStyle(color: Colors.grey)),
        Expanded(
          child: Text(
            value,
            style: const TextStyle(fontWeight: FontWeight.bold),
            textAlign: TextAlign.end,
          ),
        ),
      ],
    );
  }

  /// Tab 4: รายงาน (Reports)
  Widget _buildReportTab() {
    return _ReportTabView();
  }
}

class _ReportTabView extends StatefulWidget {
  @override
  State<_ReportTabView> createState() => _ReportTabViewState();
}

class _ReportTabViewState extends State<_ReportTabView> {
  DateTime _selectedMonth = DateTime.now();
  Map<String, int> _busUsage = {};
  Map<String, int> _routeUsage = {};
  bool _isLoading = false;

  @override
  void initState() {
    super.initState();
    _fetchReportData();
  }

  Future<void> _fetchReportData() async {
    setState(() => _isLoading = true);
    try {
      final snapshot = await FirebaseFirestore.instance
          .collection('bus_operation_logs')
          .where('year', isEqualTo: _selectedMonth.year)
          .where('month', isEqualTo: _selectedMonth.month)
          .get();

      Map<String, Set<String>> busDays = {}; // busId -> Set of "day" strings
      Map<String, int> routeCounts = {'green': 0, 'red': 0, 'blue': 0};

      for (var doc in snapshot.docs) {
        final data = doc.data();
        final busId = data['bus_id']?.toString() ?? '';
        final routeColor = data['route_color']?.toString() ?? '';
        final day = data['day']?.toString() ?? '';

        if (busId.isNotEmpty) {
          if (!busDays.containsKey(busId)) {
            busDays[busId] = {};
          }
          busDays[busId]!.add(day);
        }

        if (routeCounts.containsKey(routeColor)) {
          routeCounts[routeColor] = routeCounts[routeColor]! + 1;
        }
      }

      Map<String, int> busUsageFinal = {};
      busDays.forEach((key, value) {
        busUsageFinal[key] = value.length;
      });

      setState(() {
        _busUsage = busUsageFinal;
        _routeUsage = routeCounts;
        _isLoading = false;
      });
    } catch (e) {
      debugPrint("Error fetching report: $e");
      setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        // Month Selector
        Container(
          padding: const EdgeInsets.all(16),
          color: const Color.fromARGB(255, 255, 255, 255),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                "เดือน: ${_monthName(_selectedMonth.month)} ${_selectedMonth.year + 543}",
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
              TextButton.icon(
                onPressed: () async {
                  // Simple Date Picker but only pick year/month?
                  // Using standard picker for now, just ignore day
                  final picked = await showDatePicker(
                    context: context,
                    initialDate: _selectedMonth,
                    firstDate: DateTime(2020),
                    lastDate: DateTime(2100),
                    initialDatePickerMode: DatePickerMode.year,
                  );
                  if (picked != null) {
                    setState(() {
                      _selectedMonth = picked;
                    });
                    _fetchReportData();
                  }
                },
                icon: const Icon(Icons.calendar_month),
                label: const Text("เลือกเดือน"),
              ),
            ],
          ),
        ),
        if (_isLoading)
          const Expanded(child: Center(child: CircularProgressIndicator()))
        else
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildSectionHeader("📊 สถิติสายรถ (จำนวนเที่ยว)"),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      _buildStatCard(
                        "สายหน้ามอ",
                        Colors.green,
                        _routeUsage['green'] ?? 0,
                      ),
                      _buildStatCard(
                        "สายหอพัก",
                        Colors.red,
                        _routeUsage['red'] ?? 0,
                      ),
                      _buildStatCard(
                        "สาย ICT",
                        Colors.blue,
                        _routeUsage['blue'] ?? 0,
                      ),
                    ],
                  ),
                  const SizedBox(height: 30),
                  _buildSectionHeader("🚌 การใช้งานรถ (จำนวนวันวิ่ง)"),
                  const SizedBox(height: 10),
                  if (_busUsage.isEmpty)
                    const Padding(
                      padding: EdgeInsets.all(20),
                      child: Center(
                        child: Text(
                          "ไม่มีข้อมูลการใช้งานในเดือนนี้",
                          style: TextStyle(color: Colors.grey),
                        ),
                      ),
                    )
                  else
                    ..._busUsage.entries.map((e) {
                      return Card(
                        margin: const EdgeInsets.only(bottom: 8),
                        child: ListTile(
                          leading: const Icon(
                            Icons.directions_bus,
                            color: Colors.purple,
                          ),
                          title: Text(
                            "รถเบอร์ ${e.key.replaceAll('bus_', '')}",
                          ),
                          trailing: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.purple.shade100,
                              borderRadius: BorderRadius.circular(20),
                            ),
                            child: Text(
                              "${e.value} วัน",
                              style: TextStyle(
                                color: Colors.purple.shade900,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ),
                      );
                    }).toList(),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildSectionHeader(String title) {
    return Text(
      title,
      style: const TextStyle(
        fontSize: 18,
        fontWeight: FontWeight.bold,
        color: Colors.black87,
      ),
    );
  }

  Widget _buildStatCard(String title, Color color, int count) {
    return Expanded(
      child: Card(
        elevation: 3,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        color: color.withOpacity(0.1),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 20),
          child: Column(
            children: [
              Text(
                count.toString(),
                style: TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.bold,
                  color: color,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                title,
                style: TextStyle(
                  color: color.withOpacity(0.8),
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _monthName(int month) {
    const months = [
      "มกราคม",
      "กุมภาพันธ์",
      "มีนาคม",
      "เมษายน",
      "พฤษภาคม",
      "มิถุนายน",
      "กรกฎาคม",
      "สิงหาคม",
      "กันยายน",
      "ตุลาคม",
      "พฤศจิกายน",
      "ธันวาคม",
    ];
    return months[month - 1];
  }
}
