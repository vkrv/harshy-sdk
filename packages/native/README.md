# @harshy/native

Standalone **Android (Kotlin)** + **iOS (Swift)** driving SDK, plus an Expo module bridge for React Native.

## Which API?

| Host | Use |
|------|-----|
| Native Android / iOS app | `HarshyClient` (this package). Events, score, and session JSON run on-device. |
| Expo / React Native | `@harshy/sdk` `createHarshy` + this Expo module for sensors. Detector stays in `@harshy/core`. |
| Your own GPS/IMU | JS `analyzeTrip` from `@harshy/sdk`, or Kotlin/Swift `analyzeTrip` / `harshyAnalyzeTrip`. |

Do not construct `HarshyClient` in the same process as the Expo module — both own the engine listener. Expo/RN apps should **not** also add the Android host module or the Swift package; autolinking already compiles these sources.

`@harshy/core` is the canonical detector. The Kotlin/Swift ports follow the same pulse, bands, score, road RMS, possible-impact, and phone-handheld rules.

## Native Android

1. Include the host library (engine + client, no Expo):

```gradle
// settings.gradle
include ':harshy'
project(':harshy').projectDir = new File(settingsDir, '../harshy-sdk/packages/native/android-host')
```

```gradle
// app/build.gradle
dependencies {
  implementation project(':harshy')
}
```

The host app must already apply Android Gradle Plugin 8.x and the Kotlin Android plugin. Merge will pick up location / FGS permissions and `TripForegroundService` from this module’s manifest.

2. Copy-paste:

```kotlin
import com.harshy.sdk.HarshyClient
import com.harshy.sdk.DetectorConfig
import com.harshy.sdk.NativeStartOptions
import com.harshy.sdk.impactDirectionLabel
import com.harshy.sdk.isPhoneHandheld
import com.harshy.sdk.isPossibleImpact

class DriveActivity : AppCompatActivity() {
  private val harshy by lazy { HarshyClient(this) }

  override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)
    harshy.listener = object : HarshyClient.Listener {
      override fun onEvent(event: com.harshy.sdk.DrivingEvent) {
        if (isPossibleImpact(event)) {
          // Not a confirmed crash, not 911, and it does not change the score.
          Log.i("Harshy", impactDirectionLabel(event.impactDirection))
        }
        if (isPhoneHandheld(event)) {
          // Pickup / hold while moving. Does not change the score.
          Log.i("Harshy", "phone handheld")
        }
      }
    }
    harshy.requestPermissions(this) { status ->
      if (status["location"] == "granted") {
        harshy.start(
          native = NativeStartOptions(imuHz = 50, background = true),
          detector = DetectorConfig.DEFAULT.copy(impactPeakMps2 = 35.0),
        )
      }
    }
  }

  override fun onRequestPermissionsResult(
    requestCode: Int,
    permissions: Array<out String>,
    grantResults: IntArray,
  ) {
    if (harshy.onRequestPermissionsResult(requestCode, permissions, grantResults)) return
    super.onRequestPermissionsResult(requestCode, permissions, grantResults)
  }

  fun stopTrip() {
    val session = harshy.stop()
    harshy.setUploadAdapter { json -> /* POST json */ }
    harshy.upload(session)
  }
}
```

`recover()` attaches to a journaled trip after process death. `retune(config)` re-scores the last samples without driving again. `start()` throws `SecurityException` if location is still denied.

Headless (you already have samples):

```kotlin
val session = analyzeTrip(
  location, imu,
  sessionId = "fleet-1",
  startedAtMs = started,
  endedAtMs = ended,
  device = DeviceInfo("android", Build.MODEL),
  config = DetectorConfig.DEFAULT,
)
```

Headless recording (the host owns location and the process lifecycle; no engine, foreground service or journal):

```kotlin
val recorder = HeadlessTripRecorder(
  context = context,
  sessionId = "trip-1",
  detector = detectorConfigFromMap(remoteDetectorMap),
  capture = nativeStartOptionsFromMap(remoteCaptureMap, NativeStartOptions(imuHz = 25, locationIntervalMs = 1_000, background = false)),
  maxImuSamples = 25 * 120, // detection only looks back seconds; keep 2 min when raw IMU is not exported
  listener = object : HeadlessTripRecorder.Listener {
    override fun onPush(push: AnalyzerPush) { /* push.newEvents, push.metrics */ }
    override fun onFinalized(session: SessionExport) { upload(compactSessionExport(session)) }
  },
)
recorder.start()
recorder.offerLocation(location) // from your own location stream, any thread
recorder.stop()                  // finalizes on the recorder thread
```

`HeadlessTripRecorder` registers the IMU sensors the detector reads, samples them at `capture.imuHz`, thins offered locations to `capture.locationIntervalMs`, and stamps every sample with `HarshyClock`. Listener callbacks run on its thread. Hosts that capture samples themselves can use the same pieces directly: `HarshyClock.monotonic()`, `Location.toLocationSample`, `imuSampleOf`, `TripAnalyzer(..., maxImuSamples = ...)` and `compactSessionExport`. Stamp samples with `HarshyClock`, not `System.currentTimeMillis()`: a wall-clock correction mid-trip would shift `t` and distort speed and acceleration deltas. Create one clock per trip, since its epoch offset is fixed when it is created. The engine behind `HarshyClient` still stamps with the wall clock.

`detectorConfigFromMap(map)` and `nativeStartOptionsFromMap(map)` read loosely typed maps such as remote configuration, and both ignore unknown keys. A detector value that is not a number or breaks the `@harshy/core` schema bounds keeps the base value. Capture rates are rounded and clamped instead: `imuHz` to `IMU_HZ_RANGE` and `locationIntervalMs` to `LOCATION_INTERVAL_MS_RANGE`. `nativeStartOptionsFromMap` reads only those two rates; `background`, `trigger` and other keys keep the base value.

## Native iOS

Add the Swift package at `packages/native` (Xcode → Add Package Dependency → Add Local). It excludes the Expo module.

Info.plist (or the Expo config plugin if you also use RN):

- `NSLocationWhenInUseUsageDescription`
- `NSLocationAlwaysAndWhenInUseUsageDescription`
- `NSMotionUsageDescription`
- `UIBackgroundModes` → `location`

```swift
import Harshy

final class DriveController: HarshyClient.Listener {
  let harshy = HarshyClient()

  func start() {
    harshy.listener = self
    harshy.requestPermissions { status in
      guard status["location"] == "granted" else { return }
      var detector = HarshyDetectorConfig.default
      detector.impactPeakMps2 = 35
      try? self.harshy.start(
        native: HarshyNativeStartOptions(imuHz: 50, background: true),
        detector: detector
      )
    }
  }

  func stop() {
    let session = harshy.stop()
    try? session.toJSONString()
  }

  func harshyClient(_ client: HarshyClient, didEmit event: HarshyDrivingEvent) {
    if harshyIsPossibleImpact(event) {
      print(harshyImpactDirectionLabel(event.impactDirection))
    }
  }
}
```

Headless:

```swift
let session = harshyAnalyzeTrip(
  location: location,
  imu: imu,
  sessionId: "fleet-1",
  startedAtMs: started,
  endedAtMs: ended,
  device: HarshyDeviceInfo.current // model is the hardware identifier, e.g. "iPhone17,3"
)
```

Headless recording (the host owns location and the process lifecycle; no `HarshyEngine`, `CLLocationManager`, authorization prompts or idle-timer changes):

```swift
final class TripListener: HarshyHeadlessTripRecorder.Listener {
  func harshyRecorder(_ recorder: HarshyHeadlessTripRecorder, didStartAt startedAtMs: Int64, sensors: [String]) {}
  func harshyRecorder(_ recorder: HarshyHeadlessTripRecorder, didPush push: HarshyAnalyzerPush) { /* push.newEvents, push.metrics */ }
  func harshyRecorder(_ recorder: HarshyHeadlessTripRecorder, didCheckpoint session: HarshySessionExport, completion: @escaping () -> Void) {
    save(session, completion: completion) // optional; call completion once the partial session is on disk
  }
  func harshyRecorder(_ recorder: HarshyHeadlessTripRecorder, didFinalize session: HarshySessionExport) { upload(try? harshyCompactSessionExport(session).toJSONString()) }
  func harshyRecorder(_ recorder: HarshyHeadlessTripRecorder, didFail error: Error) {}
}

let recorder = HarshyHeadlessTripRecorder(
  sessionId: "trip-1",
  listener: tripListener,
  detector: harshyDetectorConfig(fromMap: remote["detector"] as? [String: Any]),
  capture: harshyNativeStartOptions(
    fromMap: remote["capture"] as? [String: Any],
    base: HarshyNativeStartOptions(imuHz: 25, locationIntervalMs: 1_000, background: false)
  ),
  maxImuSamples: 25 * 120,     // detection only looks back seconds; keep 2 min when raw IMU is not exported
  checkpointIntervalMs: 60_000 // optional: a partial session every minute
)
recorder.start()
recorder.offerLocation(location) // a CLLocation from your own location stream, any thread
recorder.checkpoint { }          // optional: a partial session now, e.g. when the app moves to the background
recorder.stop()                  // finalizes on the recorder queue
```

`HarshyHeadlessTripRecorder` starts Core Motion device-motion updates at `capture.imuHz` (through `HarshyCoreMotionSource`, or the `motion:` source you pass), thins offered locations to `capture.locationIntervalMs`, and stamps every sample on a `HarshyClock`. Each sample is stamped from the sensor's own time (`location.timestamp`, the Core Motion timestamp), not when the callback runs, so the fixes of one `didUpdateLocations` batch keep their own times; offer them in order. A fix stamped before `start()` is ignored. Listener callbacks run on its queue, and the recorder releases the listener once the session is finalized. A second `start()` is ignored (an `assertionFailure` in debug builds).

**Checkpoints.** The recorder keeps the trip in memory only, so a process the system kills before `stop()` loses it. A host that wants to keep such a trip stores partial sessions: `didCheckpoint` delivers the session so far (`HarshyTripAnalyzer.snapshot(endedAtMs:)`) without stopping or changing the trip. Pass `checkpointIntervalMs` (at least 1 s) to get one on the first sample and then on the first sample at least that long after the last one, or call `checkpoint(completion:)` for one now; it runs `completion` once the listener calls its own `completion`. Checkpoints are off by default, and the listener method has a default that ignores them. A partial session does not force in-flight detections to finish the way `stop()` does, and the host decides what to do with one left behind by a killed process.

**Background.** The host keeps the process alive: `UIBackgroundModes: location` and an active location session. Core Motion stops delivering once the app is suspended, so a host that only uses significant-change or region monitoring gets GPS and no IMU. The default source owns a `CMMotionManager`; Apple recommends one per app, so a host that already runs one, or runs `HarshyEngine` at the same time, may see lower rates on one of them. Device motion does not ask for the Motion & Fitness permission. Hosts that capture samples themselves can use the same pieces directly: `HarshyClock.monotonic()`, `CLLocation.harshyLocationSample(tMs:)`, `harshyImuSample(tMs:userAccelerationG:gravityG:rotationRateRadps:)`, `harshyCaptureMs(nowMs:ageSeconds:maxAgeSeconds:)` (a reading's capture time from its age), `HarshyTripAnalyzer(..., imuHz:maxImuSamples:)` and `harshyCompactSessionExport`. Stamp samples with `HarshyClock`, not `Date()`: a wall-clock correction mid-trip would shift `t` and distort speed and acceleration deltas. Create one clock per trip, since its epoch offset is fixed when it is created. The engine behind `HarshyClient` still stamps with the wall clock.

Remote configuration and a compact upload (the Swift counterparts of the Kotlin helpers above):

```swift
// `remote` is decoded JSON, e.g. [String: Any] from JSONSerialization.
let detector = harshyDetectorConfig(fromMap: remote["detector"] as? [String: Any])
let capture = harshyNativeStartOptions(
  fromMap: remote["capture"] as? [String: Any],
  base: HarshyNativeStartOptions(imuHz: 25, locationIntervalMs: 1_000, background: false)
)

let session = harshy.stop()
let json = try harshyCompactSessionExport(session).toJSONString()
```

`harshyDetectorConfig(fromMap:base:)` and `harshyNativeStartOptions(fromMap:base:)` ignore unknown keys. A detector value that is not a number (a string or a boolean included), is not finite, or breaks the `@harshy/core` schema bounds keeps the base value, so one bad key does not discard the rest. `speedingMps` may be `NSNull` to switch speeding off. Capture rates are rounded and clamped instead: `imuHz` to `harshyImuHzRange` and `locationIntervalMs` to `harshyLocationIntervalMsRange`; `background`, `trigger` and other keys keep the base value.

`harshyCompactSessionExport` drops the raw IMU and, from each location sample, altitude, course and altitude accuracy. Every sample is kept, and the dropped fields are left out of the JSON, matching `@harshy/core` and Kotlin.

## Expo / React Native

```ts
import HarshyNative from "@harshy/native";

await HarshyNative.requestPermissions();
await HarshyNative.start({ imuHz: 50, locationIntervalMs: 500, background: true });
```

`requestPermissions()` resolves after the user answers the foreground dialogs (when-in-use on iOS; fine/coarse, notifications, and activity on Android). It does not request background location and does not start GPS or IMU. `requestPermission(kind)` asks for one permission. `requestBackgroundLocation()` is Always / `ACCESS_BACKGROUND_LOCATION`. The host explains that permission in the app before either call. `start()` throws if location is still denied.

Add the config plugin so permissions, the Android foreground service, and MainActivity `configChanges` are merged:

```json
{
  "expo": {
    "plugins": ["@harshy/native"]
  }
}
```

Host apps should depend on `@harshy/native` directly so Expo autolinking can see the module. Use `@harshy/sdk` as the JS host API — see [`packages/sdk/README.md`](../sdk/README.md).

## Automatic trips

`HarshyEngine` implements a sparse MotionWatch (`armWatch` / `disarmWatch`) used by the Expo module. It must not start the trip FGS, IMU sampler, or `harshy-trip/` journal. Native `HarshyClient` stays start/stop/recover — JS `createHarshy` owns the start/stop heuristic. Full GPS+IMU and the trip FGS still start only in `start()` and end in `stop()`, except Expo `startPreview` / `stopPreview` (foreground GPS+IMU readout, not a trip, no FGS/journal) and Android `stop({ handoffToWatch: true })`, which keeps the location service and shows “Waiting for a drive”. The Android trip journal stores `trigger` so recover after process death keeps auto vs manual. See [Automatic trips](../../docs/features/auto-trip.md).

## Tests

```bash
# From repo root (also runs under pnpm test)
pnpm --filter @harshy/native test          # Android JUnit + Swift HarshyMath on macOS
pnpm --filter @harshy/native test:android  # :harshy:testDebugUnitTest via android-unit/
pnpm --filter @harshy/native test:ios      # swift test (macOS only)
```

Android suites live under `android/src/test/java` (detector parity, sample maps, harsh bands, trip-live copy, RoadStamp, idle gate, assessRoad, watch maps, journal trigger). Swift parity is `Tests/HarshyMathTests` via the `HarshyMath` package (analyzer, heading, road, idle, maps, watch activity, RoadStamp, clock, location throttle, sample mapping, headless recorder against a fake motion source).
