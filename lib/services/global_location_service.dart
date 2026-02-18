import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart'; // Add this import
import 'dart:convert'; // For jsonDecode
import 'package:flutter/services.dart' show rootBundle; // For loading assets
import '../models/bus_model.dart';
import 'notification_service.dart';
import 'route_service.dart';

/// Global service สำหรับ location tracking และแจ้งเตือนรถใกล้ถึง
/// ทำงานตลอดเวลาไม่ว่าจะอยู่หน้าไหนก็ตาม
class GlobalLocationService extends ChangeNotifier {
  static final GlobalLocationService _instance =
      GlobalLocationService._internal();
  factory GlobalLocationService() => _instance;
  GlobalLocationService._internal();

  // State
  LatLng? _userPosition;
  List<Bus> _buses = [];
  Bus? _closestBus;
  List<Map<String, dynamic>> _allBusStops = [];
  bool _notifyEnabled = false;
  String? _selectedNotifyRouteId;
  bool _isInitialized = false;

  // New State for Destination
  String? _destinationName;
  String? _destinationRouteId;
  final Map<String, double> _prevDistToDest =
      {}; // เก็บระยะห่างจากปลายทางครั้งก่อน
  final Map<String, int> _lastAlertStage =
      {}; // เก็บระดับการแจ้งเตือนล่าสุดของแต่ละคัน (0=ยังไม่แจ้ง, 1=5นาที, 2=3นาที, 3=1นาที, 4=ถึงแล้ว)

  // Off-Route Detection
  Map<String, List<LatLng>> _routePaths = {}; // Cached route paths
  static const double _offRouteThresholdMeters = 50.0;

  // Subscriptions
  StreamSubscription? _busSubscription;
  StreamSubscription<Position>? _positionSubscription;

  // Constants
  static const double _alertDistanceMeters = 250.0; // ระยะ "มาถึงแล้ว"
  static const double _stopProximityMeters = 50.0;

  // Getters
  LatLng? get userPosition => _userPosition;
  List<Bus> get buses => _buses;
  Bus? get closestBus => _closestBus;
  List<Map<String, dynamic>> get allBusStops => _allBusStops;
  bool get notifyEnabled => _notifyEnabled;
  String? get selectedNotifyRouteId => _selectedNotifyRouteId;
  bool get isInitialized => _isInitialized;
  String? get destinationName => _destinationName;
  String? get destinationRouteId => _destinationRouteId;

  /// เริ่มต้น service (เรียกครั้งเดียวตอน app start)
  Future<void> initialize() async {
    if (_isInitialized) return;

    debugPrint("🚀 [GlobalLocationService] Initializing...");

    await NotificationService.initialize();
    await _fetchBusStops();
    await _loadRoutePaths(); // Load route paths for off-route detection
    _listenToBusLocation();
    await _startLocationTracking();

    _isInitialized = true;
    debugPrint("✅ [GlobalLocationService] Initialized successfully");
  }

  /// เปิด/ปิดการแจ้งเตือน
  void setNotifyEnabled(bool enabled, {String? routeId}) {
    _notifyEnabled = enabled;
    _selectedNotifyRouteId = routeId;
    _lastAlertStage.clear(); // Reset history
    notifyListeners();
    debugPrint(
      "🔔 [GlobalLocationService] Notify enabled: $enabled, routeId: $routeId",
    );
  }

  /// ตั้งค่าจุดหมายปลายทาง (ถ้า name เป็น null คือยกเลิก)
  void setDestination(String? name, String? routeId) {
    _destinationName = name;
    _destinationRouteId = routeId;
    _prevDistToDest.clear(); // Reset history
    _lastAlertStage.clear(); // Reset alert history

    // ถ้ามีการเลือกปลายทาง ให้เปิดแจ้งเตือนอัตโนมัติสำหรับสายนั้น
    if (name != null && routeId != null) {
      _notifyEnabled = true;
      _selectedNotifyRouteId = routeId;
      debugPrint(
        "🎯 [GlobalLocationService] Source set to $name (Route: $routeId)",
      );
    } else {
      // ถ้ายกเลิก ก็ไม่ต้องปิด notify แต่ให้เคลียร์ filter
      _selectedNotifyRouteId = null;
      debugPrint("❌ [GlobalLocationService] Destination cleared");
    }

    _updateClosestBus(); // Recalculate immediately
    notifyListeners();
  }

  /// คืนค่าพิกัดของจุดหมายปลายทาง (ถ้ามี)
  LatLng? get destinationPosition {
    if (_destinationName == null || _allBusStops.isEmpty) return null;
    try {
      final stop = _allBusStops.firstWhere(
        (s) => s['name'] == _destinationName,
      );
      return LatLng(stop['lat'], stop['long']);
    } catch (e) {
      return null;
    }
  }

  /// ดึงข้อมูลป้ายรถจาก Firestore
  Future<void> _fetchBusStops() async {
    try {
      final snapshot = await FirebaseFirestore.instance
          .collection('Bus stop')
          .get();
      _allBusStops = snapshot.docs.map((doc) {
        final data = doc.data();
        return {
          'id': doc.id,
          'name': data['name'],
          'lat': double.tryParse(data['lat'].toString()) ?? 0.0,
          'long': double.tryParse(data['long'].toString()) ?? 0.0,
          'route_id': data['route_id'],
        };
      }).toList();

      debugPrint(
        "🚏 [GlobalLocationService] Fetched ${_allBusStops.length} bus stops",
      );
      notifyListeners();
    } catch (e) {
      debugPrint("❌ [GlobalLocationService] Error fetching bus stops: $e");
    }
  }

  /// ฟังตำแหน่งรถจาก Firebase Realtime Database
  void _listenToBusLocation() {
    final gpsRef = FirebaseDatabase.instance.ref("GPS");
    _busSubscription = gpsRef.onValue.listen((event) {
      final data = event.snapshot.value;
      if (data == null) return;

      List<Bus> newBuses = [];

      if (data is Map) {
        data.forEach((key, value) {
          if (value is Map &&
              value.containsKey('lat') &&
              value.containsKey('lng')) {
            try {
              newBuses.add(Bus.fromFirebase(key.toString(), value));
            } catch (e) {
              debugPrint('Error parsing bus $key: $e');
            }
          }
        });

        if (newBuses.isEmpty &&
            data.containsKey('lat') &&
            data.containsKey('lng')) {
          newBuses.add(Bus.fromFirebase('bus_1', data));
        }
      }

      _buses = newBuses;
      _checkOffRouteStatus(); // Check for deviation
      _updateClosestBus();
      notifyListeners();
    });
  }

  /// เริ่มติดตามตำแหน่งผู้ใช้
  Future<void> _startLocationTracking() async {
    debugPrint("📡 [GlobalLocationService] Starting location tracking...");

    bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) {
      debugPrint("❌ [GlobalLocationService] Location service is DISABLED!");
      return;
    }

    LocationPermission permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
      if (permission == LocationPermission.denied) {
        debugPrint("❌ [GlobalLocationService] Permission DENIED!");
        return;
      }
    }
    if (permission == LocationPermission.deniedForever) {
      debugPrint("❌ [GlobalLocationService] Permission DENIED FOREVER!");
      return;
    }

    _positionSubscription =
        Geolocator.getPositionStream(
          locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.high,
            distanceFilter: 10,
          ),
        ).listen(
          (Position position) {
            _userPosition = LatLng(position.latitude, position.longitude);
            _updateClosestBus();
            notifyListeners();
          },
          onError: (e) {
            debugPrint("❌ [GlobalLocationService] Location Stream Error: $e");
            // Handle error gracefully, maybe disable tracking
          },
        );
  }

  /// แมป routeColor ของรถ → key ของ _routePaths
  List<LatLng>? _getRoutePathForColor(String routeColor) {
    final c = routeColor.toLowerCase();
    if (c.contains('green') || c.contains('เขียว')) {
      return _routePaths['S1'];
    } else if (c.contains('red') || c.contains('แดง')) {
      return _routePaths['S2'];
    } else if (c.contains('blue') ||
        c.contains('น้ำเงิน') ||
        c.contains('ict')) {
      return _routePaths['S3'];
    }
    return null;
  }

  /// แมป route_id ของป้าย → key ของ _routePaths
  List<LatLng>? _getRoutePathForStopRouteId(String? routeId) {
    if (routeId == null) return null;
    final r = routeId.toLowerCase();
    if (r.contains('green') || r.contains('s1') || r.contains('เขียว')) {
      return _routePaths['S1'];
    } else if (r.contains('red') || r.contains('s2') || r.contains('แดง')) {
      return _routePaths['S2'];
    } else if (r.contains('blue') ||
        r.contains('s3') ||
        r.contains('น้ำเงิน') ||
        r.contains('ict')) {
      return _routePaths['S3'];
    }
    return null;
  }

  /// คำนวณรถที่ใกล้ที่สุดและแจ้งเตือน
  Future<void> _updateClosestBus() async {
    if (_buses.isEmpty || _userPosition == null) return;

    final Distance distance = const Distance();

    // 1. หาป้ายที่ใกล้ตัวเราที่สุด (เพื่อดู Context ว่าเราอยู่ที่ป้ายหรือเปล่า)
    Map<String, dynamic>? closestStopToUser;
    double userDistToClosestStop = double.infinity;
    String closestStopName = "ไม่ทราบชื่อ";

    if (_allBusStops.isNotEmpty) {
      for (var stop in _allBusStops) {
        final stopPos = LatLng(stop['lat'], stop['long']);
        // ใช้ระยะทางจริง (Route Distance) ถ้าทำได้
        final d = _distanceToStop(stopPos, stop['route_id']?.toString());
        if (d < userDistToClosestStop) {
          userDistToClosestStop = d;
          closestStopToUser = stop;
        }
      }
      if (closestStopToUser != null) {
        closestStopName = closestStopToUser['name'].toString();
      }
    }

    // 2. เช็คว่า "เราอยู่ที่ป้ายไหม?" (ระยะห่างตามถนน <= 50 เมตร)
    // แต่ตอนนี้เราจะใช้ closestStopToUser เป็น target หลักในการแจ้งเตือนเสมอ
    // ถ้าเราอยู่ใกล้ป้าย (< 50m) ก็ถือว่ารอที่ป้าย
    final bool isUserAtStop =
        closestStopToUser != null &&
        userDistToClosestStop <= _stopProximityMeters;

    List<Bus> busesWithDistance = [];

    for (final bus in _buses) {
      // คำนวณระยะทางสำหรับรถคันนี้
      double distToTarget;

      // เราต้องใช้ Route Path ของรถคันนั้นๆ ในการวัดระยะเสมอ
      final routePath = _getRoutePathForColor(bus.routeColor);

      if (closestStopToUser != null) {
        // กรณีใหม่: ยึด "ป้ายที่ใกล้ที่สุด" เป็นหลักเสมอ
        // วัดระยะ "รถ -> ป้ายที่ใกล้ที่สุด"
        final stopPos = LatLng(
          closestStopToUser['lat'],
          closestStopToUser['long'],
        );

        double? polyDist;
        if (routePath != null && routePath.length >= 2) {
          polyDist = RouteService.getPolylineDistance(
            bus.position,
            stopPos,
            routePath,
          );
        }
        distToTarget =
            polyDist ?? distance.as(LengthUnit.Meter, bus.position, stopPos);
      } else {
        // กรณีสำรอง: หาป้ายไม่เจอจริงๆ ค่อยวัด "รถ -> เรา"
        double? polyDist;
        if (routePath != null && routePath.length >= 2) {
          polyDist = RouteService.getPolylineDistance(
            _userPosition!,
            bus.position,
            routePath,
          );
        }
        distToTarget =
            polyDist ??
            distance.as(LengthUnit.Meter, _userPosition!, bus.position);
      }

      busesWithDistance.add(bus.copyWithDistance(distToTarget));
    }

    // เรียงลำดับตามระยะทางที่คำนวณได้
    busesWithDistance.sort(
      (a, b) => (a.distanceToUser ?? double.infinity).compareTo(
        b.distanceToUser ?? double.infinity,
      ),
    );

    _buses = busesWithDistance;
    _closestBus = busesWithDistance.isNotEmpty ? busesWithDistance.first : null;

    // --- แจ้งเตือน (Notification) ---
    if (_notifyEnabled) {
      Bus? targetBus;

      // Logic การเลือก Target Bus (เหมือนเดิม แต่ใช้ list ที่คำนวณระยะใหม่แล้ว)
      if (_destinationName != null &&
          _destinationRouteId != null &&
          destinationPosition != null) {
        final targetId = _destinationRouteId!.trim().toLowerCase();
        var candidateBuses = busesWithDistance.where((b) {
          final busRouteId = b.routeId.trim().toLowerCase();
          return busRouteId.contains(targetId) || targetId.contains(busRouteId);
        }).toList();

        Bus? approachingBus;
        double minDistance = double.infinity;
        final destPos = destinationPosition!;

        for (var bus in candidateBuses) {
          double distToDest = distance.as(
            LengthUnit.Meter,
            bus.position,
            destPos,
          );
          if (_prevDistToDest.containsKey(bus.id)) {
            double prevDist = _prevDistToDest[bus.id]!;
            if (distToDest <= prevDist) {
              if ((bus.distanceToUser ?? double.infinity) < minDistance) {
                minDistance = bus.distanceToUser ?? double.infinity;
                approachingBus = bus;
              }
            }
          } else {
            if ((bus.distanceToUser ?? double.infinity) < minDistance) {
              minDistance = bus.distanceToUser ?? double.infinity;
              approachingBus = bus;
            }
          }
          _prevDistToDest[bus.id] = distToDest;
        }
        targetBus = approachingBus;
      } else if (_selectedNotifyRouteId != null) {
        final targetId = _selectedNotifyRouteId!.trim().toLowerCase();
        final filteredBuses = busesWithDistance.where((b) {
          final busRouteId = b.routeId.trim().toLowerCase();
          return busRouteId.contains(targetId) || targetId.contains(busRouteId);
        }).toList();
        targetBus = filteredBuses.isNotEmpty ? filteredBuses.first : null;
      } else {
        targetBus = _closestBus;
      }

      if (targetBus != null) {
        final targetDist = targetBus.distanceToUser ?? double.infinity;
        final etaSeconds = NotificationService.calculateEtaSeconds(targetDist);
        final busId = targetBus.id;
        final lastStage = _lastAlertStage[busId] ?? 0;

        // เตรียม Context ข้อความ
        String contextMsg;
        if (closestStopToUser != null) {
          // แจ้งเตือนโดยอ้างอิงชื่อป้ายเสมอ
          contextMsg = "ป้าย$closestStopName";
          if (!isUserAtStop) {
            // ถ้าตัวเราไม่ได้อยู่ที่ป้าย (ห่าง > 50m) ให้วงเล็บเพิ่ม
            contextMsg += " (ป้ายใกล้คุณ)";
          }
        } else {
          // หาป้ายไม่เจอจริงๆ
          contextMsg = "คุณ";
        }

        // เช็ค Stage การแจ้งเตือน
        if (targetDist <= _alertDistanceMeters) {
          if (lastStage < 4) {
            _triggerAlert(
              targetBus,
              targetDist,
              etaSeconds,
              contextMsg,
              isUserAtStop,
            );
            _lastAlertStage[busId] = 4;
          }
        } else if (etaSeconds <= 60) {
          if (lastStage < 3) {
            _triggerAlert(
              targetBus,
              targetDist,
              etaSeconds,
              contextMsg,
              isUserAtStop,
            );
            _lastAlertStage[busId] = 3;
          }
        } else if (etaSeconds <= 180) {
          // 3 นาที
          if (lastStage < 2) {
            _triggerAlert(
              targetBus,
              targetDist,
              etaSeconds,
              contextMsg,
              isUserAtStop,
            );
            _lastAlertStage[busId] = 2;
          }
        } else if (etaSeconds <= 300) {
          // 5 นาที
          if (lastStage < 1) {
            _triggerAlert(
              targetBus,
              targetDist,
              etaSeconds,
              contextMsg,
              isUserAtStop,
            );
            _lastAlertStage[busId] = 1;
          }
        }
      }
    }

    notifyListeners();
  }

  Future<void> _triggerAlert(
    Bus bus,
    double dist,
    int eta,
    String locationContext,
    bool isAtStop,
  ) async {
    String colorName = "รถ";
    final rId = bus.routeId.toLowerCase();
    if (rId.contains("green"))
      colorName = "สีเขียว";
    else if (rId.contains("red"))
      colorName = "สีแดง";
    else if (rId.contains("blue"))
      colorName = "สีน้ำเงิน";
    else if (rId.contains("purple"))
      colorName = "สีม่วง";

    // Format Title
    String title = "🚌 รถ$colorName กำลังมา!";

    // Format Body
    String timeText = (eta <= 0 || dist < 50)
        ? "ถึงแล้ว"
        : "อีก ${NotificationService.formatEta(eta)}";

    String body;
    if (dist < 50) {
      body = isAtStop ? "รถแวะจอดที่$locationContext แล้ว" : "รถถึงตัวคุณแล้ว";
    } else {
      body = "$timeText จะถึง$locationContext";
    }

    if (_destinationName != null) {
      body += " (ไป: $_destinationName)";
    }

    // เรียกใช้ showNotification โดยตรงเพื่อให้ Custom Body ได้เต็มที่
    await NotificationService.showNotification(
      id: bus.id.hashCode,
      title: title,
      body: "$body (ห่าง ${dist.toStringAsFixed(0)} ม.)",
      payload: "bus_${bus.id}",
    );
    await NotificationService.vibrate();

    debugPrint("🔔 Alert: $title - $body");
  }

  /// คำนวณระยะทางไปยังป้ายรถตาม polyline (ถ้ามี route path)
  double _distanceToStop(LatLng stopPos, String? routeId) {
    final Distance distance = const Distance();
    final routePath = _getRoutePathForStopRouteId(routeId);
    if (routePath != null && routePath.length >= 2) {
      final polyDist = RouteService.getPolylineDistance(
        _userPosition!,
        stopPos,
        routePath,
      );
      if (polyDist != null) return polyDist;
    }
    // Fallback เป็น Haversine
    return distance.as(LengthUnit.Meter, _userPosition!, stopPos);
  }

  /// คำนวณหาป้ายที่ใกล้ที่สุด
  String getClosestStopInfo() {
    if (_userPosition == null) return "รอ GPS...";
    if (_allBusStops.isEmpty) return "ไม่มีข้อมูลป้าย";

    double closestDist = double.infinity;
    String? closestName;

    for (var stop in _allBusStops) {
      final stopPos = LatLng(stop['lat'], stop['long']);
      final dist = _distanceToStop(stopPos, stop['route_id']?.toString());
      if (dist < closestDist) {
        closestDist = dist;
        closestName = stop['name'];
      }
    }

    if (closestName == null) return "ไม่พบ";
    return "$closestName (${closestDist.toStringAsFixed(0)}m)";
  }

  /// คืนค่า Map ของป้ายที่ใกล้ที่สุด
  Map<String, dynamic>? findClosestStop() {
    if (_userPosition == null || _allBusStops.isEmpty) return null;

    double closestDist = double.infinity;
    Map<String, dynamic>? closestStop;

    for (var stop in _allBusStops) {
      final stopPos = LatLng(stop['lat'], stop['long']);
      final dist = _distanceToStop(stopPos, stop['route_id']?.toString());
      if (dist < closestDist) {
        closestDist = dist;
        closestStop = stop;
      }
    }

    return closestStop;
  }

  // --- Off-Route Detection Logic ---

  Future<void> _loadRoutePaths() async {
    try {
      _routePaths['S1'] = await _parseGeoJsonToPoints(
        'assets/data/bus_route1.geojson',
      );
      _routePaths['S1-AM'] = await _parseGeoJsonToPoints(
        'assets/data/bus_route1_pm2.geojson',
      );
      _routePaths['S1-PM'] = _routePaths['S1']!;
      _routePaths['S2'] = await _parseGeoJsonToPoints(
        'assets/data/bus_route2.geojson',
      );
      _routePaths['S3'] = await _parseGeoJsonToPoints(
        'assets/data/bus_route3.geojson',
      );
      debugPrint("✅ Route paths loaded for off-route detection.");
    } catch (e) {
      debugPrint("❌ Error loading route paths: $e");
    }
  }

  Future<List<LatLng>> _parseGeoJsonToPoints(String assetPath) async {
    String data = await rootBundle.loadString(assetPath);
    var jsonResult = jsonDecode(data);
    List<LatLng> points = [];

    var features = jsonResult['features'] as List;
    for (var feature in features) {
      var geometry = feature['geometry'];
      if (geometry['type'] == 'LineString') {
        var coordinates = geometry['coordinates'] as List;
        for (var coord in coordinates) {
          points.add(LatLng(coord[1], coord[0]));
        }
      }
    }
    return points;
  }

  // To prevent spamming notifications, we track the last alert time per bus
  final Map<String, DateTime> _lastOffRouteAlert = {};

  void _checkOffRouteStatus() {
    for (var bus in _buses) {
      // Find matching route path
      List<LatLng>? path;
      final rId = bus.routeId.toLowerCase();
      // Map color names/routeIDs to paths
      if (rId.contains("s1") ||
          rId.contains("green") ||
          rId.contains("เขียว")) {
        // Default S1 path (usually Green)
        // If we want accurate AM/PM tracking we need time context or strict route schedule
        // For now, use S1 default (Bus Route 1)
        path = _routePaths['S1'];
      } else if (rId.contains("s2") ||
          rId.contains("red") ||
          rId.contains("แดง")) {
        path = _routePaths['S2'];
      } else if (rId.contains("s3") ||
          rId.contains("blue") ||
          rId.contains("น้ำเงิน") ||
          rId.contains("ict")) {
        path = _routePaths['S3'];
      }

      if (path != null && path.isNotEmpty) {
        double minDistance = double.infinity;
        const distance = Distance();

        // Find distance to closest point on path (Approximate)
        for (var point in path) {
          final d = distance.as(LengthUnit.Meter, bus.position, point);
          if (d < minDistance) {
            minDistance = d;
          }
        }

        if (minDistance > _offRouteThresholdMeters) {
          debugPrint(
            "⚠️ ALERT: Bus ${bus.name} (Route ${bus.routeId}) is OFF-ROUTE by ${minDistance.toStringAsFixed(1)} m!",
          );

          // Trigger Notification (Rate limited: once per minute per bus)
          final lastAlert = _lastOffRouteAlert[bus.id];
          if (lastAlert == null ||
              DateTime.now().difference(lastAlert).inMinutes >= 1) {
            _lastOffRouteAlert[bus.id] = DateTime.now();

            // "Notify Manager" -> Log to Firestore
            try {
              FirebaseFirestore.instance.collection('off_route_logs').add({
                'bus_id': bus.id,
                'bus_name': bus.name,
                'driver_name': bus.driverName,
                'route_id': bus.routeId,
                'deviation_meters': minDistance,
                'timestamp': FieldValue.serverTimestamp(),
                'status': 'off-route',
                'location': {
                  'lat': bus.position.latitude,
                  'lng': bus.position.longitude,
                },
              });
              debugPrint("📝 Logged off-route event to Firestore for Manager.");
            } catch (e) {
              debugPrint("❌ Failed to log off-route event: $e");
            }

            // ALSO Show Local Notification (Alert) - BUT ONLY FOR MANAGERS
            if (_isCurrentUserManager()) {
              String driverInfo = bus.driverName.isNotEmpty
                  ? " (คนขับ: ${bus.driverName})"
                  : "";
              NotificationService.showNotification(
                id: bus.id.hashCode,
                title: "⚠️ แจ้งเตือนรถออกนอกเส้นทาง!",
                body:
                    "รถ ${bus.name}$driverInfo (สาย ${bus.routeId}) เบี่ยงออกไป ${minDistance.toStringAsFixed(0)} เมตร",
                payload: "off_route_${bus.id}",
              );
            }
          }
        }
      }
    }
  }

  bool _isCurrentUserManager() {
    final user = FirebaseAuth.instance.currentUser;
    // Hardcoded list from LoginPage (Ideally should be in a shared config)
    const managerEmails = ['admin@upbus.com', 'manager@upbus.com'];
    return user != null &&
        user.email != null &&
        managerEmails.contains(user.email);
  }

  /// ปิด service (เรียกตอน dispose app)
  @override
  void dispose() {
    _busSubscription?.cancel();
    _positionSubscription?.cancel();
    super.dispose();
  }
}
