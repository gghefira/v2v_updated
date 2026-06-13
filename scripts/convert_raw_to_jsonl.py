#!/usr/bin/env python3
# ============================================================
# convert_raw_to_jsonl.py
# ------------------------------------------------------------
# Konversi raw sensor CSV (output PCB MCU) ke format V2V JSONL
# yang siap di-playback oleh JsonlFileDataSource di Flutter.
#
# Input  : raw CSV multi-frame (IMU/GPS/OBD/OBD_EXT/LORA_RX)
# Output : JSONL @ 10Hz, satu V2VFrame per baris
#
# Cara pakai:
#   python3 convert_raw_to_jsonl.py <input.csv> <output.jsonl> [hz]
#
# Field mapping:
#   ego.lat, ego.lon         ← gps_lat, gps_lon (latest)
#   ego.speed_kmh            ← obd_speed_kmh (PRIORITY)
#                              fallback ke gps_speed_kmh
#   ego.heading_deg          ← computed dari GPS course over ground
#   ego.engine_rpm           ← engine_rpm (latest OBD_EXT)
#   ego.engine_temp_c        ← coolant_c (latest OBD_EXT)
#   ego.fuel_level_pct       ← 70.0 (placeholder, CSV tidak ada)
#   neighbors[].lat/lon      ← lora_lat, lora_lon
#   neighbors[].speed_kmh    ← lora_speed_kmh
#   neighbors[].heading_deg  ← lora_heading_deg
#   neighbors[].emergency    ← mapping lora_alert ke NORMAL/WARNING/EMERGENCY
#
# Neighbor stale logic:
#   Neighbor di-drop dari frame kalau >10 detik tidak ada update
#   (karena LoRA broadcast tiap ~4 detik, threshold 10s reasonable)
# ============================================================

import csv
import json
import math
import sys
from pathlib import Path

# ============================================================
# Konfigurasi default
# ============================================================
EMIT_HZ = 10  # frekuensi output V2VFrame
NEIGHBOR_STALE_SEC = 10.0  # drop neighbor kalau lebih lama dari ini


def map_lora_alert(alert_str):
    """Mapping kolom lora_alert ke EmergencyStatus enum di Flutter."""
    s = (alert_str or "").strip().upper()
    if s == "EMERGENCY":
        return "EMERGENCY"
    if s == "WARNING":
        return "WARNING"
    return "NORMAL"


def bearing(lat1, lon1, lat2, lon2):
    """Hitung bearing (heading) dari titik 1 ke titik 2, dalam derajat (0-360)."""
    rlat1 = math.radians(lat1)
    rlat2 = math.radians(lat2)
    rdlon = math.radians(lon2 - lon1)
    y = math.sin(rdlon) * math.cos(rlat2)
    x = math.cos(rlat1) * math.sin(rlat2) - math.sin(rlat1) * math.cos(rlat2) * math.cos(rdlon)
    deg = math.degrees(math.atan2(y, x))
    return (deg + 360) % 360


def safe_float(value, default=None):
    """Parse float dengan handle empty string."""
    if value is None or str(value).strip() == "":
        return default
    try:
        return float(value)
    except ValueError:
        return default


def main():
    if len(sys.argv) < 3:
        print(f"Usage: {sys.argv[0]} <input.csv> <output.jsonl> [hz=10]")
        sys.exit(1)

    input_path = Path(sys.argv[1])
    output_path = Path(sys.argv[2])
    hz = int(sys.argv[3]) if len(sys.argv) > 3 else EMIT_HZ
    emit_interval_ms = int(1000 / hz)

    if not input_path.exists():
        print(f"❌ Input file tidak ada: {input_path}")
        sys.exit(1)

    output_path.parent.mkdir(parents=True, exist_ok=True)

    # ============================================================
    # State sensor latest values
    # ============================================================
    state = {
        'gps_lat': None,
        'gps_lon': None,
        'gps_speed_kmh': None,
        'obd_speed_kmh': None,
        'engine_rpm': None,
        'coolant_c': None,
        # Untuk hitung heading
        'prev_gps_lat': None,
        'prev_gps_lon': None,
        'last_heading': 0.0,
    }

    # Neighbors: { node_id: (lat, lon, speed, heading, alert, last_seen_ms) }
    neighbors = {}

    # Output frames
    frames_written = 0
    first_mcu_ts = None
    next_emit_ts = 0  # mcu_ts_ms threshold untuk emit frame berikutnya

    with open(input_path, 'r') as fin, open(output_path, 'w') as fout:
        reader = csv.DictReader(fin)

        for row in reader:
            mcu_ts = safe_float(row.get('mcu_ts_ms'))
            if mcu_ts is None:
                continue

            if first_mcu_ts is None:
                first_mcu_ts = mcu_ts
                next_emit_ts = mcu_ts

            ftype = row.get('frame_type', '').strip()

            # ---- Update state berdasarkan frame type ----
            if ftype == 'GPS':
                new_lat = safe_float(row.get('gps_lat'))
                new_lon = safe_float(row.get('gps_lon'))
                if new_lat is not None and new_lon is not None:
                    # Hitung heading dari movement (kalau ada prev position)
                    if state['prev_gps_lat'] is not None:
                        dist = math.hypot(
                            (new_lat - state['prev_gps_lat']) * 111000,
                            (new_lon - state['prev_gps_lon']) * 110300,
                        )
                        if dist > 0.5:  # bergerak >0.5m, baru update heading
                            state['last_heading'] = bearing(
                                state['prev_gps_lat'],
                                state['prev_gps_lon'],
                                new_lat,
                                new_lon,
                            )
                    state['prev_gps_lat'] = new_lat
                    state['prev_gps_lon'] = new_lon
                    state['gps_lat'] = new_lat
                    state['gps_lon'] = new_lon
                state['gps_speed_kmh'] = safe_float(row.get('gps_speed_kmh'))

            elif ftype == 'OBD':
                state['obd_speed_kmh'] = safe_float(row.get('obd_speed_kmh'))

            elif ftype == 'OBD_EXT':
                state['engine_rpm'] = safe_float(row.get('engine_rpm'))
                state['coolant_c'] = safe_float(row.get('coolant_c'))

            elif ftype == 'LORA_RX':
                node = (row.get('lora_node') or '').strip()
                lat = safe_float(row.get('lora_lat'))
                lon = safe_float(row.get('lora_lon'))
                if node and lat is not None and lon is not None:
                    neighbors[node] = {
                        'lat': lat,
                        'lon': lon,
                        'speed_kmh': safe_float(row.get('lora_speed_kmh'), 0),
                        'heading_deg': safe_float(row.get('lora_heading_deg'), 0),
                        'alert': map_lora_alert(row.get('lora_alert')),
                        'last_seen_ms': mcu_ts,
                    }

            # ---- Emit frame setiap interval ----
            if mcu_ts >= next_emit_ts:
                # Pastikan kita punya minimal GPS position untuk ego
                if state['gps_lat'] is not None and state['gps_lon'] is not None:
                    # Speed: priority OBD, fallback GPS
                    ego_speed = state['obd_speed_kmh']
                    if ego_speed is None:
                        ego_speed = state['gps_speed_kmh'] or 0

                    # Bersihkan neighbor yang stale
                    active_neighbors = []
                    for node_id, ndata in neighbors.items():
                        age_sec = (mcu_ts - ndata['last_seen_ms']) / 1000.0
                        if age_sec <= NEIGHBOR_STALE_SEC:
                            active_neighbors.append({
                                'id': f'B{node_id}',
                                'lat': ndata['lat'],
                                'lon': ndata['lon'],
                                'speed_kmh': ndata['speed_kmh'],
                                'heading_deg': ndata['heading_deg'],
                                'emergency_status': ndata['alert'],
                            })

                    # Bentuk V2VFrame
                    relative_ts = int(mcu_ts - first_mcu_ts)
                    frame = {
                        'ts': relative_ts,
                        'ego': {
                            'lat': round(state['gps_lat'], 7),
                            'lon': round(state['gps_lon'], 7),
                            'speed_kmh': round(ego_speed, 1),
                            'heading_deg': round(state['last_heading'], 1),
                            'engine_rpm': round(state['engine_rpm'] or 0, 0),
                            'engine_temp_c': round(state['coolant_c'] or 0, 1),
                            'fuel_level_pct': 70.0,  # placeholder
                        },
                        'neighbors': active_neighbors,
                    }
                    fout.write(json.dumps(frame) + '\n')
                    frames_written += 1

                next_emit_ts += emit_interval_ms

    print(f"✅ Done!")
    print(f"   Input:  {input_path}")
    print(f"   Output: {output_path}")
    print(f"   Frames: {frames_written}")
    print(f"   Rate:   {hz} Hz")


if __name__ == '__main__':
    main()
