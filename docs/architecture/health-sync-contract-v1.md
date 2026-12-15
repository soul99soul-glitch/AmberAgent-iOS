# Amber Cross-Device Health Sync Contract v1

Status: **Frozen v1** (`schemaVersion = 1`)
Scope: iOS HealthKit ingestion & incremental upload → Cloud `HealthSyncStore` → Cloud Agent / macOS / Android / HarmonyOS consumption.

---

## 1. Design Invariants

1. **Dedicated Storage (Isolation from 32 KiB Snapshot)**: Health data is stored in Cloud's dedicated `health-sync/` store (`0600` file permissions / `0700` directories). It MUST NOT be embedded into `DeviceContextSnapshotStore` (32 KiB limit).
2. **Explicit Opt-In (Default OFF)**: Source devices (iOS) default cloud health sync to **OFF**. When disabled, zero health payloads are uploaded by foreground refresh, observer queries, or manual triggers.
3. **Honest Missing Data**: Unauthorized or unrecorded HealthKit types remain `null`/omitted—never fabricated as `0` or allowed to fail unrelated metrics.
4. **Device Identity Binding**: `POST /v2/health/sync` and `DELETE /v2/health/sync` bind `deviceId` strictly from the authenticated `PairedDevice` Bearer token; client-provided `sourceDevice.deviceId` is normalized to the authenticated device.
5. **Retention Windows**:
   - `dailySummaries`: **90 days** rolling window (keyed by local calendar `YYYY-MM-DD`).
   - `details`: **30 days** rolling window (keyed by local calendar `YYYY-MM-DD` + `domain`).
   - Unpairing a device cascades deletion of all its health shards on Cloud.

---

## 2. Upsert & Conflict Resolution Semantics

- **Daily Summary Shard Key**: `(deviceId, date)` where `date` matches `^\d{4}-\d{2}-\d{2}$`.
- **Detail Shard Key**: `(deviceId, date, domain)` where `domain` is one of the 8 canonical detail domains (§4).
- **LWW Rule**: Incoming shard replaces an existing shard iff `incoming.capturedAtEpochMs >= existing.capturedAtEpochMs`. Strictly older `capturedAtEpochMs` payloads are skipped (`skippedStaleCount`) to prevent out-of-order background retries from overwriting newer data.
- **Deduplication**: Repeating the same payload is idempotent.

---

## 3. Daily Summary Schema (`DailyHealthSummary`)

All metric fields are nullable/optional. Units are fixed and canonical across all platforms.

```json
{
  "date": "2026-12-15",
  "capturedAtEpochMs": 1797349200000,
  "timezone": "Asia/Shanghai",
  "activity": {
    "steps": 9420,
    "distanceWalkingRunningKm": 6.84,
    "flightsClimbed": 12,
    "activeEnergyKcal": 462.5,
    "basalEnergyKcal": 1580.0,
    "exerciseMinutes": 42.0,
    "standMinutes": 110.0,
    "timeInDaylightMinutes": 35.0,
    "workoutCount": 1,
    "workoutDurationMinutes": 38.5
  },
  "heartAndVitals": {
    "heartRateAvgBpm": 72.4,
    "heartRateMinBpm": 51.0,
    "heartRateMaxBpm": 158.0,
    "restingHeartRateBpm": 56.0,
    "walkingHeartRateAvgBpm": 96.0,
    "hrvSdnnMs": 54.2,
    "vo2MaxMlKgMin": 46.5,
    "bloodOxygenPct": 98.4,
    "respiratoryRateBpm": 14.8,
    "sleepingWristTempC": 35.42,
    "bloodPressureSystolicMmHg": 118.0,
    "bloodPressureDiastolicMmHg": 76.0,
    "bloodGlucoseMgDl": 92.0
  },
  "sleep": {
    "totalAsleepMinutes": 452.0,
    "inBedMinutes": 488.0,
    "awakeMinutes": 24.0,
    "remMinutes": 98.0,
    "coreMinutes": 258.0,
    "deepMinutes": 96.0,
    "unspecifiedAsleepMinutes": 0.0,
    "bedtimeIso": "2026-12-14T23:18:00+08:00",
    "wakeTimeIso": "2026-12-15T07:26:00+08:00"
  },
  "bodyAndLifestyle": {
    "bodyMassKg": 68.4,
    "bodyFatPct": 16.2,
    "bmi": 22.1,
    "leanBodyMassKg": 57.3,
    "waterMl": 1850.0,
    "dietaryEnergyKcal": 2050.0,
    "proteinGrams": 112.0,
    "carbsGrams": 230.0,
    "fatGrams": 64.0,
    "caffeineMg": 120.0,
    "mindfulMinutes": 10.0
  },
  "workouts": [
    {
      "id": "uuid-workout-1",
      "activity": "running",
      "startedAtIso": "2026-12-15T07:40:00+08:00",
      "endedAtIso": "2026-12-15T08:18:30+08:00",
      "durationMinutes": 38.5,
      "energyKcal": 365.0,
      "distanceKm": 6.2,
      "avgHeartRateBpm": 148.0,
      "maxHeartRateBpm": 166.0,
      "avgPaceSecPerKm": 372.6,
      "sourceName": "Apple Watch"
    }
  ]
}
```

The optional `sleepingWristTempC` field carries [HealthKit’s absolute sleeping wrist temperature](https://developer.apple.com/documentation/healthkit/hkquantitytypeidentifier/applesleepingwristtemperature) in degrees Celsius. Reserve `sleepingWristTempDeltaC` and `sleepingWristTempDelta` for actual differences from a known baseline. Omit the summary delta and leave the detail delta array empty when no baseline is available.

### HealthKit 4-Category Coverage (iOS)

| Category | Metrics |
| --- | --- |
| **Activity** | `stepCount`, `distanceWalkingRunning`, `flightsClimbed`, `activeEnergyBurned`, `basalEnergyBurned`, `appleExerciseTime`, `appleStandTime`, `timeInDaylight` (iOS 17+), `HKWorkout` |
| **Heart & Vitals** | `heartRate`, `restingHeartRate`, `walkingHeartRateAverage`, `heartRateVariabilitySDNN`, `vo2Max`, `oxygenSaturation`, `respiratoryRate`, `appleSleepingWristTemperature` (iOS 16+), `bloodPressureSystolic`, `bloodPressureDiastolic`, `bloodGlucose` |
| **Sleep** | `sleepAnalysis` (all stages: `inBed`, `awake`, `asleepREM`, `asleepCore`, `asleepDeep`, `asleepUnspecified`) |
| **Body & Lifestyle** | `bodyMass`, `bodyFatPercentage`, `bodyMassIndex`, `leanBodyMass`, `dietaryWater`, `dietaryEnergyConsumed`, `dietaryProtein`, `dietaryCarbohydrates`, `dietaryFatTotal`, `dietaryCaffeine`, `mindfulSession` |

---

## 4. Detail Domains Schema (`HealthDetailShard`)

Canonical `domain` enum (8 values):

1. `sleep_stages`
2. `heart_rate_series`
3. `hrv_series`
4. `workouts_detail`
5. `vitals`
6. `body_composition`
7. `nutrition`
8. `activity_hourly`

Each detail shard in `details[]` has the envelope:

```json
{
  "date": "2026-12-15",
  "domain": "sleep_stages",
  "capturedAtEpochMs": 1797349200000,
  "payload": { ... }
}
```

### Domain Payload Contracts

- **`sleep_stages`**:
  ```json
  {
    "segments": [
      {
        "stage": "core",
        "startIso": "2026-12-14T23:25:00+08:00",
        "endIso": "2026-12-15T00:12:00+08:00",
        "durationMinutes": 47.0,
        "sourceName": "Apple Watch"
      }
    ],
    "totals": {
      "totalAsleepMinutes": 452.0,
      "inBedMinutes": 488.0,
      "awakeMinutes": 24.0,
      "remMinutes": 98.0,
      "coreMinutes": 258.0,
      "deepMinutes": 96.0,
      "unspecifiedAsleepMinutes": 0.0
    }
  }
  ```
- **`heart_rate_series`**:
  ```json
  {
    "bucketMinutes": 15,
    "buckets": [
      {
        "startIso": "2026-12-15T08:00:00+08:00",
        "endIso": "2026-12-15T08:15:00+08:00",
        "avgBpm": 146.2,
        "minBpm": 134.0,
        "maxBpm": 158.0,
        "sampleCount": 18
      }
    ]
  }
  ```
- **`hrv_series`**:
  ```json
  {
    "samples": [
      { "timestampIso": "2026-12-15T06:10:00+08:00", "sdnnMs": 58.4, "sourceName": "Apple Watch" }
    ]
  }
  ```
- **`workouts_detail`**:
  ```json
  {
    "workouts": [
      {
        "id": "uuid-workout-1",
        "activity": "running",
        "startedAtIso": "2026-12-15T07:40:00+08:00",
        "endedAtIso": "2026-12-15T08:18:30+08:00",
        "durationMinutes": 38.5,
        "energyKcal": 365.0,
        "distanceKm": 6.2,
        "avgHeartRateBpm": 148.0,
        "maxHeartRateBpm": 166.0,
        "minHeartRateBpm": 122.0,
        "avgPaceSecPerKm": 372.6,
        "elevationAscendedM": 42.0,
        "indoor": false,
        "sourceName": "Apple Watch",
        "metadata": { "HKWeatherTemperature": "14 degC" }
      }
    ]
  }
  ```
- **`vitals`**:
  ```json
  {
    "bloodOxygen": [{ "timestampIso": "...", "pct": 98.5, "sourceName": "Apple Watch" }],
    "respiratoryRate": [{ "timestampIso": "...", "bpm": 14.5, "sourceName": "Apple Watch" }],
    "sleepingWristTempC": [{ "timestampIso": "...", "value": 35.42, "sourceName": "Apple Watch" }],
    "sleepingWristTempDelta": [],
    "bloodPressure": [{ "timestampIso": "...", "systolicMmHg": 118.0, "diastolicMmHg": 76.0, "sourceName": "Health" }],
    "bloodGlucose": [{ "timestampIso": "...", "mgDl": 92.0, "sourceName": "Health" }],
    "vo2Max": [{ "timestampIso": "...", "mlKgMin": 46.5, "sourceName": "Apple Watch" }],
    "restingHeartRate": [{ "timestampIso": "...", "bpm": 56.0, "sourceName": "Apple Watch" }],
    "walkingHeartRate": [{ "timestampIso": "...", "bpm": 96.0, "sourceName": "Apple Watch" }]
  }
  ```
- **`body_composition`**:
  ```json
  {
    "samples": [
      {
        "metric": "body_mass_kg",
        "timestampIso": "2026-12-15T07:30:00+08:00",
        "value": 68.4,
        "unit": "kg",
        "sourceName": "Smart Scale"
      }
    ]
  }
  ```
- **`nutrition`**:
  ```json
  {
    "totals": {
      "waterMl": 1850.0,
      "dietaryEnergyKcal": 2050.0,
      "proteinGrams": 112.0,
      "carbsGrams": 230.0,
      "fatGrams": 64.0,
      "caffeineMg": 120.0,
      "mindfulMinutes": 10.0
    },
    "entries": [
      { "metric": "dietary_caffeine_mg", "timestampIso": "2026-12-15T09:05:00+08:00", "value": 95.0, "unit": "mg", "sourceName": "Health" }
    ]
  }
  ```
- **`activity_hourly`**:
  ```json
  {
    "hours": [
      {
        "hour": 8,
        "startIso": "2026-12-15T08:00:00+08:00",
        "steps": 2410,
        "activeEnergyKcal": 145.0,
        "exerciseMinutes": 18.0,
        "distanceKm": 1.9,
        "flightsClimbed": 3,
        "standMinutes": 12.0
      }
    ]
  }
  ```

---

## 5. Cloud HTTP API

All endpoints require `Authorization: Bearer <paired-device-token>`.

### 5.1 `POST /v2/health/sync`
Incremental upsert from an authenticated source device. Max body size: **4 MiB**.

Request:
```json
{
  "schemaVersion": 1,
  "sourceDevice": {
    "deviceId": "optional-ignored-bound-to-auth",
    "deviceName": "iPhone 18 Pro",
    "platform": "ios",
    "appVersion": "1.0"
  },
  "capturedAtEpochMs": 1797349200000,
  "timezone": "Asia/Shanghai",
  "dailySummaries": [ ... ],
  "details": [ ... ]
}
```

Response (`200 OK`):
```json
{
  "ok": true,
  "schemaVersion": 1,
  "deviceId": "dev-ios-1",
  "upsertedSummaries": 7,
  "upsertedDetails": 14,
  "skippedStaleSummaries": 0,
  "skippedStaleDetails": 0,
  "prunedExpiredShards": 2,
  "serverTimeMs": 1797349200123
}
```

### 5.2 `GET /v2/health/summary`
Readable by any paired device (iOS / macOS / Android / HarmonyOS).

Query params:
- `days` (optional int, `1..90`, default `7`; ignored when `startDate` or `endDate` is provided)
- `startDate` / `endDate` (optional `YYYY-MM-DD`)
- `deviceId` (optional string; omit to return latest merged view across paired devices)
- `includeWorkouts` (optional boolean, default `true`)

Response (`200 OK`):
```json
{
  "ok": true,
  "schemaVersion": 1,
  "range": { "startDate": "2026-12-09", "endDate": "2026-12-15" },
  "cacheWindowDays": 90,
  "outsideCacheWindow": false,
  "sourceDevices": [
    { "deviceId": "dev-ios-1", "deviceName": "iPhone 18 Pro", "platform": "ios", "lastSyncedAtEpochMs": 1797349200000 }
  ],
  "days": [ ... ]
}
```

### 5.3 `GET /v2/health/detail`
Readable by any paired device.

Query params:
- `domain` (**required**, one of the 8 canonical domains)
- `date` (optional `YYYY-MM-DD`; defaults to today if `startDate`/`endDate` omitted)
- `startDate` / `endDate` (optional `YYYY-MM-DD`, max span 31 days)
- `workoutId` (optional string, filters `workouts_detail`)
- `deviceId` (optional string)

Response (`200 OK`):
```json
{
  "ok": true,
  "schemaVersion": 1,
  "domain": "sleep_stages",
  "range": { "startDate": "2026-12-15", "endDate": "2026-12-15" },
  "cacheWindowDays": 30,
  "outsideCacheWindow": false,
  "sourceDevices": [ ... ],
  "items": [
    { "deviceId": "dev-ios-1", "date": "2026-12-15", "domain": "sleep_stages", "capturedAtEpochMs": 1797349200000, "payload": { ... } }
  ]
}
```

### 5.4 `DELETE /v2/health/sync`
Deletes all synced health shards owned by the calling authenticated device.

---

## 6. Agent Tool Contract (`health_summary_read` & `health_detail_read`)

### `health_summary_read`
- `days` (optional int, default `7`; iOS local supports `1..365`, Cloud cache holds `90` days)
- `start_date` (optional `YYYY-MM-DD`)
- `end_date` (optional `YYYY-MM-DD`)
- `include_workouts` (optional bool, default `true`)
- `device_id` (optional string, Cloud only)

### `health_detail_read`
- `domain` (**required**): `"sleep_stages" | "heart_rate_series" | "hrv_series" | "workouts_detail" | "vitals" | "body_composition" | "nutrition" | "activity_hourly"`
- `date` (optional `YYYY-MM-DD`)
- `start_date` / `end_date` (optional `YYYY-MM-DD`, clamped to max 31 days per call)
- `workout_id` (optional string; filters `workouts_detail`)
- `bucket_minutes` (optional int `5..60`, default `15`, used by `heart_rate_series`)
- `limit` (optional int `1..200`, default `50`)
- `device_id` (optional string, Cloud only)

### Cloud Agent Online Pass-Through & Offline Honesty
- Cloud Agent serves requests inside the cached window directly from `HealthSyncStore`.
- When requested dates fall **outside** the cached window (older than 90d for summary / 30d for detail) or no cached shard exists for the requested dates:
  - If a paired iOS device is **online** in `DeviceToolMailbox` with `consent["health"] == true` and advertises the tool, Cloud Agent transparently forwards the request over `DeviceToolMailbox`.
  - Otherwise, Cloud Agent returns the available cached data with `outside_cache_window: true`, `ios_live_fallback: "offline" | "consent_disabled"`, and an explicit `coverage_note` stating the cached window (90 days summary / 30 days detail) rather than fabricating missing history.
