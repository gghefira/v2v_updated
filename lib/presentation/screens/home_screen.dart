import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

import '../../data/data_source.dart';
import '../../data/mock_data_source.dart';
import '../../data/jsonl_file_data_source.dart'; // ← untuk playback file recording
// import '../../data/serial_data_source.dart';     // ← untuk live data dari Pi
import '../../domain/models/v2v_frame.dart';
import '../widgets/sensor_view.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {

  // SUMBER DATA — pilih salah satu:
  //
  // [STAGE 1] Mock — ego dari CSV + neighbor scripted
  // late final DataSource _source = MockDataSource();
  //
  // [STAGE 2a] Skenario terkontrol (synthetic, untuk demo controlled)
  // late final DataSource _source = JsonlFileDataSource(
  //   'assets/recordings/skenario_left_approach.jsonl',
  // );
  //
  // [STAGE 2b] REAL DATA dari genba — OBD speed/RPM/coolant + LoRA neighbor
  late final DataSource _source = JsonlFileDataSource(
    'assets/recordings/genba_2026_06_13.jsonl',
    playbackSpeed: 3.0, // 3x cepat — biar 13 menit jadi ~4 menit
  );

  EgoState _ego = EgoState.empty;
  WarningInfo? _warning;
  String _timeText = "";
  String _dateText = "";
  ConnectionStatus _connectionStatus = const ConnectionStatus.mock();

  /// Track jarak previous tiap neighbor untuk hitung TTC (closing speed)
  final Map<String, _NeighborTrack> _prevNeighbors = {};

  StreamSubscription<V2VFrame>? _sub;
  Timer? _clockTimer;
  Timer? _staleWatcher;
  DateTime? _lastFrameAt;
  bool _firstFrame = true;

  @override
  void initState() {
    super.initState();
    _initConnectionStatus();
    _startClock();
    _startStream();
    _startStaleWatcher();
  }

  @override
  void dispose() {
    _sub?.cancel();
    _clockTimer?.cancel();
    _staleWatcher?.cancel();
    _source.dispose();
    super.dispose();
  }

  // Connection status
  void _initConnectionStatus() {
    if (_source is MockDataSource) {
      _connectionStatus = const ConnectionStatus.mock();
    } else {
      _connectionStatus = const ConnectionStatus.live();
    }
  }

  void _startStaleWatcher() {
    _staleWatcher = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (_source is MockDataSource) return; // mock selalu hidup
      if (_lastFrameAt == null) return;

      final ageSec = DateTime.now().difference(_lastFrameAt!).inSeconds;
      ConnectionStatus newStatus;
      if (ageSec >= 5) {
        newStatus = const ConnectionStatus.disconnected();
      } else if (ageSec >= 2) {
        newStatus = const ConnectionStatus.stale();
      } else {
        newStatus = const ConnectionStatus.live();
      }
      if (newStatus.level != _connectionStatus.level) {
        setState(() => _connectionStatus = newStatus);
      }
    });
  }

  // Stream subscription dari DataSource
  void _startStream() {
    _sub = _source.stream().listen(
      (frame) {
        if (!mounted) return;
        _lastFrameAt = DateTime.now();
        setState(() {
          _ego = frame.ego;
          _warning = _computeWarning(frame.ego, frame.neighbors, frame.timestamp);
          _firstFrame = false;
        });
      },
      onError: (e) {
        debugPrint('DataSource error: $e');
        if (mounted) {
          setState(() => _connectionStatus = const ConnectionStatus.disconnected());
        }
      },
    );
  }

  // ============================================================
  // METRIC YANG DIPAKAI:
  //
  // 1. TTC (Time-to-Collision)
  //      TTC = distance / closing_speed
  //
  // 2. Safety Distance (berbasis kecepatan ego)
  //    Jarak aman = reaction distance + braking distance.
  //      d_safe = v × t_react + v² / (2 × a_max)
  //    dengan:
  //      t_react = 1.0s (typical driver reaction time)
  //      a_max   = 7.0 m/s² (max comfortable braking)

  // LEVEL THRESHOLD:
  //   DANGER  : TTC < 1.5s  ATAU  distance < d_safe × 0.5
  //   WARNING : TTC < 3.0s  ATAU  distance < d_safe
  //   SAFE    : else
  //
  // OVERRIDE: emergency_status EMERGENCY → paksa DANGER.
  // ============================================================
  WarningInfo? _computeWarning(
    EgoState ego,
    List<NeighborState> neighbors,
    int frameTs,
  ) {
    if (neighbors.isEmpty) {
      _prevNeighbors.clear();
      return null;
    }

    // ---- DEFENSIVE: sanitize ego speed ----
    // Sensor noise bisa kasih nilai negatif kecil saat mobil diam,
    // atau NaN/extreme saat OBD glitch.
    final rawSpeed = ego.speedKmh;
    final speedSafe = rawSpeed.isFinite
        ? rawSpeed.abs().clamp(0.0, 300.0).toDouble()
        : 0.0;

    // ---- Safety distance dari ego speed (AASHTO formula) ----
    final v = speedSafe / 3.6; // m/s
    const tReact = 1.0;
    const aMax = 7.0;
    final dSafe = v * tReact + (v * v) / (2 * aMax);
    // Minimum 10m supaya tetap valid saat ego diam
    final dSafeEff = dSafe < 10 ? 10.0 : dSafe;

    WarningInfo? best;
    double bestPriority = double.infinity;

    final seenIds = <String>{};

    for (final n in neighbors) {
      seenIds.add(n.id);

      // ---- Body-frame position dari lat/lon ----
      const earthR = 6371000.0;
      final egoLatRad = ego.lat * pi / 180;
      final dxEast = (n.lon - ego.lon) * pi / 180 * earthR * cos(egoLatRad);
      final dyNorth = (n.lat - ego.lat) * pi / 180 * earthR;
      final h = ego.headingDeg * pi / 180;
      final dxBody = dxEast * cos(h) - dyNorth * sin(h);
      final dyBody = dxEast * sin(h) + dyNorth * cos(h);
      final distance = sqrt(dxBody * dxBody + dyBody * dyBody);

      // ---- TTC dari delta distance antar frame ----
      double ttc = double.infinity;
      final prev = _prevNeighbors[n.id];
      if (prev != null) {
        final dt = (frameTs - prev.timestamp) / 1000.0; // detik
        if (dt > 0.01 && dt < 2.0) {
          final closingSpeed = (prev.distance - distance) / dt;
          if (closingSpeed > 0.1) {
            // Hanya hitung TTC kalau benar-benar mendekat
            ttc = distance / closingSpeed;
          }
        }
      }

      // ---- HYSTERESIS: threshold turun lebih ketat dari threshold naik ----
      // Tujuan: cegah warning kedip-kedip saat distance/TTC di sekitar boundary.
      // Logika: kalau level sebelumnya lebih tinggi, perlu masuk lebih dalam
      // "zona aman" baru bisa turun level.
      //
      //   prev level     | DANGER thresholds          | WARNING thresholds
      //   ---------------|----------------------------|-------------------------
      //   SAFE  (rising) | TTC<1.5, dist<0.50×d_safe  | TTC<3.0, dist<1.00×d_safe
      //   WARNING        | TTC<1.5, dist<0.50×d_safe  | TTC<3.5, dist<1.10×d_safe
      //   DANGER         | TTC<1.8, dist<0.60×d_safe  | TTC<3.5, dist<1.10×d_safe
      final prevLevel = prev?.level ?? WarningLevel.safe;
      final isInDanger = prevLevel == WarningLevel.danger;
      final isInWarningOrUp = prevLevel != WarningLevel.safe;

      final dangerTtcThresh  = isInDanger      ? 1.8 : 1.5;
      final warningTtcThresh = isInWarningOrUp ? 3.5 : 3.0;
      final dangerDistThresh  = (isInDanger      ? 0.60 : 0.50) * dSafeEff;
      final warningDistThresh = (isInWarningOrUp ? 1.10 : 1.00) * dSafeEff;

      // ---- Tentukan level ----
      WarningLevel level;
      if (ttc < dangerTtcThresh || distance < dangerDistThresh) {
        level = WarningLevel.danger;
      } else if (ttc < warningTtcThresh || distance < warningDistThresh) {
        level = WarningLevel.warning;
      } else {
        level = WarningLevel.safe;
      }

      // Override emergency_status broadcast
      if (n.emergencyStatus == EmergencyStatus.emergency) {
        level = WarningLevel.danger;
      } else if (n.emergencyStatus == EmergencyStatus.warning &&
          level == WarningLevel.safe) {
        level = WarningLevel.warning;
      }

      // Simpan track (termasuk level untuk hysteresis frame berikutnya)
      _prevNeighbors[n.id] = _NeighborTrack(distance, frameTs, level);

      if (level == WarningLevel.safe) continue;

      // Priority: DANGER → TTC terkecil; WARNING → jarak terkecil
      final priority = (level == WarningLevel.danger && ttc.isFinite)
          ? ttc
          : distance;

      if (priority >= bestPriority) continue;

      // Arah relatif (body frame)
      WarningDirection dir;
      if (dyBody > 5) {
        dir = WarningDirection.front;
      } else if (dyBody < -5) {
        dir = WarningDirection.rear;
      } else if (dxBody < 0) {
        dir = WarningDirection.left;
      } else {
        dir = WarningDirection.right;
      }

      best = WarningInfo(
        level: level,
        direction: dir,
        distance: distance,
      );
      bestPriority = priority;
    }

    // Cleanup tracking untuk neighbor yang sudah hilang
    _prevNeighbors.removeWhere((id, _) => !seenIds.contains(id));

    return best;
  }

  // ============================================================
  // Clock di gauge kiri
  void _startClock() {
    _updateTime();
    _clockTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (mounted) _updateTime();
    });
  }

  void _updateTime() {
    final now = DateTime.now();
    int hour = now.hour;
    final period = hour >= 12 ? "PM" : "AM";
    hour = hour % 12;
    if (hour == 0) hour = 12;
    final mm = now.minute.toString().padLeft(2, '0');

    const months = [
      'January', 'February', 'March', 'April', 'May', 'June',
      'July', 'August', 'September', 'October', 'November', 'December'
    ];
    final dateStr = '${now.day} ${months[now.month - 1]} ${now.year}';

    setState(() {
      _timeText = "$hour:$mm $period";
      _dateText = dateStr;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_firstFrame) {
      return const Scaffold(
        backgroundColor: Color(0xFF0A0E2A),
        body: Center(
          child: CircularProgressIndicator(color: Colors.white70),
        ),
      );
    }

    return Scaffold(
      backgroundColor: const Color(0xFF06091F),
      body: SensorView(
        ego: _ego,
        warning: _warning,
        timeText: _timeText,
        dateText: _dateText,
        connectionStatus: _connectionStatus,
      ),
    );
  }
}

/// Tracking neighbor state pada frame sebelumnya.
/// Dipakai untuk:
///   1. Hitung TTC (delta distance / delta time)
///   2. Hysteresis (cegah warning kedip-kedip di boundary threshold)
class _NeighborTrack {
  final double distance;
  final int timestamp;
  final WarningLevel level; // ← BARU: previous level untuk hysteresis
  const _NeighborTrack(this.distance, this.timestamp, this.level);
}
