import Foundation

private let roadSpeedHoldMs = 2_000.0
private let roadSpeedMarginMps = 1.0 / 3.6
private let roadLimitChangeMps = 0.3

public struct HarshyAnalyzerPush {
  public var metrics: HarshyLiveMetrics
  public var newEvents: [HarshyDrivingEvent]
}

public final class HarshyTripAnalyzer {
  public let sessionId: String
  public let startedAtMs: Double
  public let device: HarshyDeviceInfo
  public let trigger: String
  public let capture: HarshyNativeStartOptions?

  private var config: HarshyDetectorConfig
  private let imuCap: Int
  private var location: [HarshyLocationSample] = []
  private var imu: [HarshyImuSample] = []
  private var events: [HarshyDrivingEvent] = []
  private var lastEventAt: [String: Double] = [:]
  private var lastEventLevel: [String: String] = [:]
  private var openSpeeding: HarshyDrivingEvent?
  private var speedingHoldSinceT: Double?
  private var speedingHoldPeak = 0.0
  private var speedingHoldLat: Double?
  private var speedingHoldLon: Double?
  private var speedingHoldCap: Double?
  private var openHandheld: HarshyDrivingEvent?
  private var handheld = harshyEmptyHandheldFilter()
  private var distanceM = 0.0
  private var lastGoodLocation: HarshyLocationSample?
  private var locationRejects = 0
  private var heading = harshyEmptyHeadingFilter()
  private var lastImu: HarshyImuSample?
  private var impactPulse: HarshyImpactPulse?
  private var pendingImpact: HarshyPendingImpact?
  private var longitudinalAccelMps2: Double?
  private var lateralAccelMps2: Double?
  /** Latest GPS lateral came from path heading without chip/gyro confirm. */
  private var pathOnlyLateral = false
  private var harshCornerHold: SmoothHold?
  private var yawRateRadps: Double?
  /// Fix time of the GPS window behind the acceleration, braking, cornering and yaw values.
  private var gpsMotionAtT: Double?
  private var prevYawRateRadps: Double?
  private var prevYawAtT: Double?
  private var yawJerkRadps2: Double?
  private var swerveElevatedSinceT: Double?
  private var swerveElevatedPeak = 0.0
  private var swerveElevatedRiseJerk = 0.0
  private var swerveElevatedAtSpeed: Double?
  /// True if any elevated sample lacked gyro confirmation.
  private var swerveElevatedPathOnly = false
  private var gpsBrake = HarshyGpsBrakeSample()
  private var lastMovingAtMs: Double?
  private var brakeForward: HarshyVec3?
  private var brakeForwardGravity: HarshyVec3?
  private var imuBrakeSinceT: Double?
  private var imuBrakeLastT: Double?
  private var imuBrakePeak = 0.0
  private var maxSpeedMps: Double?
  private var speedSum = 0.0
  private var speedCount = 0
  private var heldSpeedLeap: HarshyLocationSample?
  private var smoothHold: [String: SmoothHold] = [:]
  private var smoothCreditAtM: [String: Double] = [:]
  /// The 0-based kilometre of each harsh driving event, and how many fixes were committed when it was marked,
  /// so a stop correction can move the marks made from the fixes it replaces.
  private var harshKilometreMarks: [(fix: Int, km: Int)] = []
  /// 0-based kilometres that closed clean and hold a `smooth_km` event.
  private var cleanKilometres = Set<Int>()
  /// Fixes committed to the trip path. A stop correction replaces its tail with one fix.
  private var fixCount = 0
  private var awardedKm = 0

  public init(
    config: HarshyDetectorConfig?,
    sessionId: String,
    startedAtMs: Double,
    device: HarshyDeviceInfo,
    trigger: String = "manual",
    capture: HarshyNativeStartOptions? = nil,
    imuHz: Int? = nil,
    maxImuSamples: Int? = nil
  ) {
    self.config = harshyMergeDetectorConfig(config)
    self.imuCap = maxImuSamples ?? HarshyTripBuffer.maxImuSamples(imuHz: imuHz ?? capture?.imuHz ?? HarshyTripBuffer.defaultAnalyzerImuHz)
    self.sessionId = sessionId
    self.startedAtMs = startedAtMs
    self.device = device
    self.trigger = harshyParseTripTrigger(trigger)
    self.capture = capture
  }

  public func setConfig(_ next: HarshyDetectorConfig) {
    config = harshyMergeDetectorConfig(next)
  }

  public func getConfig() -> HarshyDetectorConfig { config }

  public func getEvents() -> [HarshyDrivingEvent] { events }

  public func getMetrics() -> HarshyLiveMetrics {
    let t = lastGoodLocation?.t ?? lastImu?.t ?? startedAtMs
    return buildMetrics(t)
  }

  @discardableResult
  public func pushLocation(_ sample: HarshyLocationSample) -> HarshyAnalyzerPush {
    var carried: [HarshyDrivingEvent] = []
    if let pending = heldSpeedLeap {
      heldSpeedLeap = nil
      let prior = location.last
      if prior == nil || harshySpeedLeapHolds(anchor: prior!, leap: pending, next: sample) {
        carried.append(contentsOf: commitLocation(pending).newEvents)
      }
    }

    let anchor = location.last
    let snapTail = anchor == nil
      ? 0
      : harshyStationaryAccuracySnapTailCount(location, sample, minSpeedMps: config.minSpeedMps)
    if snapTail > 0 {
      locationRejects = 0
      let rebased = rebaseLocation(sample, removeCount: snapTail)
      return HarshyAnalyzerPush(metrics: rebased.metrics, newEvents: carried + rebased.newEvents)
    }
    let decision = harshyShouldAcceptDriveFix(
      anchor: anchor,
      sample: sample,
      consecutiveRejects: locationRejects
    )
    locationRejects = decision.rejects
    if !decision.accept {
      let t = lastGoodLocation?.t ?? lastImu?.t ?? startedAtMs
      return HarshyAnalyzerPush(metrics: buildMetrics(t), newEvents: carried)
    }
    if let anchor, harshyIsSuspiciousSpeedLeap(anchor, sample) {
      heldSpeedLeap = sample
      let t = lastGoodLocation?.t ?? lastImu?.t ?? startedAtMs
      return HarshyAnalyzerPush(metrics: buildMetrics(t), newEvents: carried)
    }
    let committed = commitLocation(sample)
    return HarshyAnalyzerPush(metrics: committed.metrics, newEvents: carried + committed.newEvents)
  }

  private func commitLocation(_ sample: HarshyLocationSample) -> HarshyAnalyzerPush {
    var stored = sample
    stored.speedMps = harshyDerivedSpeedMps(from: lastGoodLocation, to: sample) ?? stored.speedMps
    // Keep the OS chip course as-is. Filling from the path made every yaw look
    // chip-confirmed and defeated path-only GPS noise gates.
    stored.courseDeg = sample.courseDeg
    // Stamped now, while the IMU window is still in memory: the IMU ring is capped, so a finalize-time
    // pass could not reach older fixes.
    stored.roadRmsMps2 = sample.roadRmsMps2 ?? harshyRoadRmsForLocation(
      sample: stored,
      imu: imu,
      startedAtMs: startedAtMs,
      jerkSettleMs: config.jerkSettleMs,
      minSpeedMps: config.minSpeedMps
    )
    location.append(stored)
    fixCount += 1
    HarshyTripBuffer.trimRing(&location, max: HarshyTripBuffer.maxLocationSamples)
    let previousGood = lastGoodLocation
    if locationUsable(stored) {
      let previous = previousGood
      if let previous {
        distanceM += drivenStepM(previous, stored)
      }
      lastGoodLocation = stored
      var headingSample = stored
      headingSample.courseDeg = harshyDerivedCourseDeg(from: previous, to: sample)
      heading = harshyAdvanceHeadingFilter(heading, sample: headingSample, minSpeedMps: config.minSpeedMps)
      if let speed = stored.speedMps {
        speedSum += speed
        speedCount += 1
        maxSpeedMps = max(maxSpeedMps ?? speed, speed)
      }
    }
    let accel = gpsWindowAccel()
    longitudinalAccelMps2 = accel.longitudinal
    lateralAccelMps2 = accel.lateral
    pathOnlyLateral = accel.pathOnlyLateral
    yawRateRadps = accel.yawRateRadps
    gpsMotionAtT = lastGoodLocation?.t
    gpsBrake = HarshyGpsBrakeSample(
      longitudinal: accel.longitudinal,
      entrySpeedMps: accel.entrySpeedMps,
      exitSpeedMps: accel.exitSpeedMps,
      dtSec: accel.dtSec,
      stepM: accel.stepM,
      entryPathSpeedMps: accel.entryPathSpeedMps
    )
    if let movingSpeed = stored.speedMps,
      movingSpeed >= config.minSpeedMps,
      harshyChipSpeedAgreesWithPath(
        chipMps: movingSpeed,
        pathMps: harshyPathSpeedMps(from: previousGood, to: stored)
      ) {
      lastMovingAtMs = stored.t
    }
    let yaw = accel.yawRateRadps
    yawJerkRadps2 = yaw.flatMap {
      harshyYawRateJerkRadps2(
        yawRateRadps: $0,
        t: stored.t,
        previousYawRateRadps: prevYawRateRadps,
        previousT: prevYawAtT
      )
    }
    let motion = detectFromMotion(stored.t, includeSmooth: true)
    let impact = resolvePendingImpact(now: stored.t, force: false)
    if let yaw {
      prevYawRateRadps = yaw
      prevYawAtT = stored.t
    } else {
      prevYawRateRadps = nil
      prevYawAtT = nil
    }
    let newEvents = impact.map { motion + [$0] } ?? motion
    return HarshyAnalyzerPush(metrics: buildMetrics(stored.t), newEvents: newEvents)
  }

  /// A tighter parked fix replaces the loose tail. The jump is not distance or a harsh event.
  private func rebaseLocation(_ sample: HarshyLocationSample, removeCount: Int) -> HarshyAnalyzerPush {
    var stored = sample
    stored.speedMps = sample.speedMps
    stored.courseDeg = sample.courseDeg
    stored.roadRmsMps2 = sample.roadRmsMps2 ?? harshyRoadRmsForLocation(
      sample: stored,
      imu: imu,
      startedAtMs: startedAtMs,
      jerkSettleMs: config.jerkSettleMs,
      minSpeedMps: config.minSpeedMps
    )
    let removed = Array(location.suffix(removeCount))
    location.removeLast(removeCount)
    let predecessor = location.last { locationUsable($0) }
    var previous = predecessor
    var removedDistance = 0.0
    for point in removed {
      if !locationUsable(point) {
        continue
      }
      if let prior = previous {
        removedDistance += drivenStepM(prior, point)
      }
      if let speed = point.speedMps, speed.isFinite {
        speedSum -= speed
        speedCount = max(0, speedCount - 1)
      }
      previous = point
    }
    distanceM = max(0, distanceM - removedDistance)
    // Kilometres below this closed before the replaced fixes, so the correction cannot change them.
    let fromKm = Int(floor(distanceM / 1000))
    if speedCount == 0 {
      speedSum = 0
    }
    let firstReplacedFix = fixCount - removeCount + 1
    fixCount = firstReplacedFix
    location.append(stored)
    if locationUsable(stored) {
      // The drive from the last kept fix to the corrected stop is real; only the loose-to-tight jump is not.
      if let predecessor {
        distanceM += drivenStepM(predecessor, stored)
      }
      lastGoodLocation = stored
      if let speed = stored.speedMps, speed.isFinite {
        speedSum += speed
        speedCount += 1
        maxSpeedMps = max(maxSpeedMps ?? speed, speed)
      }
    } else {
      lastGoodLocation = predecessor
    }
    longitudinalAccelMps2 = nil
    lateralAccelMps2 = nil
    pathOnlyLateral = false
    yawRateRadps = nil
    gpsMotionAtT = stored.t
    gpsBrake = HarshyGpsBrakeSample()
    yawJerkRadps2 = nil
    prevYawRateRadps = nil
    prevYawAtT = nil
    moveTailHarshKilometres(firstReplacedFix: firstReplacedFix)
    let awarded = reconcileCleanKilometres(
      fromKm: fromKm,
      t: stored.t,
      loc: lastGoodLocation,
      speed: currentSpeed()
    )
    return HarshyAnalyzerPush(metrics: buildMetrics(stored.t), newEvents: awarded)
  }

  @discardableResult
  public func pushImu(_ sample: HarshyImuSample) -> HarshyAnalyzerPush {
    imu.append(sample)
    HarshyTripBuffer.trimRing(&imu, max: imuCap)
    lastImu = sample
    let impact = ingestImpactImu(sample)
    let handheldEvents = ingestHandheldImu(sample)
    let motion = detectFromMotion(sample.t)
    return HarshyAnalyzerPush(metrics: buildMetrics(sample.t), newEvents: impact + handheldEvents + motion)
  }

  public func finalize(endedAtMs: Double = Date().timeIntervalSince1970 * 1000) -> HarshySessionExport {
    flushImpact(endedAtMs)
    flushHandheld(endedAtMs)
    _ = closeSpeedingSpan(endedAtMs)
    return snapshot(endedAtMs: endedAtMs)
  }

  /// A recovery snapshot without stopping or modifying the detector. In-flight detections are not
  /// forced to completion; the host may preserve this partial session if the process terminates.
  public func snapshot(endedAtMs: Double) -> HarshySessionExport {
    let road = harshyAssessRoad(
      location: location,
      imu: imu,
      startedAtMs: startedAtMs,
      jerkSettleMs: config.jerkSettleMs,
      minSpeedMps: config.minSpeedMps
    )
    return HarshySessionExport(
      schemaVersion: 1,
      sdkVersion: harshySdkVersion,
      sessionId: sessionId,
      startedAt: harshyIsoFromEpochMs(startedAtMs),
      endedAt: harshyIsoFromEpochMs(endedAtMs),
      config: config,
      location: road,
      imu: imu,
      events: events,
      metrics: summarizeTrip(endedAtMs),
      device: device,
      trigger: trigger,
      capture: capture
    )
  }

  /// Trip distance for one step between usable fixes. Parked-to-parked displacement is GPS wander, not distance.
  /// A stop correction uses the same rule to take steps back out, so it removes exactly what was added.
  private func drivenStepM(_ from: HarshyLocationSample, _ to: HarshyLocationSample) -> Double {
    harshyIsParkedDriveStep(from, to, minSpeedMps: config.minSpeedMps) ? 0 : harshyHaversineM(from, to)
  }

  private func locationUsable(_ sample: HarshyLocationSample) -> Bool {
    sample.accuracyM == nil || sample.accuracyM! <= config.maxLocationAccuracyM
  }

  private func lastEventOfType(_ type: String) -> HarshyDrivingEvent? {
    events.last { $0.type == type }
  }

  private func maybeEmit(
    type: String,
    t: Double,
    peak: Double,
    threshold: Double,
    location loc: HarshyLocationSample?,
    speedMps: Double?
  ) -> HarshyDrivingEvent? {
    let level = harshyEventLevel(peak: peak, threshold: threshold, mediumX: config.harshMediumX, heavyX: config.harshHeavyX)
    if let last = lastEventAt[type], t - last < config.cooldownMs {
      if let previous = lastEventLevel[type], harshyLevelRank(level) <= harshyLevelRank(previous) {
        return nil
      }
      if let existing = lastEventOfType(type) {
        existing.peak = peak
        existing.severity = harshySeverityFromPeak(peak: peak, threshold: threshold)
        existing.level = level
        existing.lat = loc?.lat ?? existing.lat
        existing.lon = loc?.lon ?? existing.lon
        existing.speedMps = speedMps
        lastEventAt[type] = t
        lastEventLevel[type] = level
        harshyTagCompoundOverlaps(events: events, incoming: existing, now: t, windowMs: config.compoundWindowMs)
        noteHarshKilometre(type)
        return existing
      }
    }
    let event = HarshyDrivingEvent(
      id: "\(type)-\(t)",
      type: type,
      t: t,
      peak: peak,
      severity: harshySeverityFromPeak(peak: peak, threshold: threshold),
      level: level,
      lat: loc?.lat,
      lon: loc?.lon,
      speedMps: speedMps
    )
    events.append(event)
    lastEventAt[type] = t
    lastEventLevel[type] = level
    harshyTagCompoundOverlaps(events: events, incoming: event, now: t, windowMs: config.compoundWindowMs)
    noteHarshKilometre(type)
    return event
  }

  private func noteHarshKilometre(_ type: String) {
    if type != harshyEventHarshAccel && type != harshyEventHarshBrake && type != harshyEventHarshCorner &&
      type != harshyEventSwerve && type != harshyEventJerk {
      return
    }
    harshKilometreMarks.append((fix: fixCount, km: Int(floor(distanceM / 1000))))
  }

  private func kilometreSpoiled(_ index: Int) -> Bool {
    harshKilometreMarks.contains { $0.km == index }
  }

  /// Marks made once the first replaced fix was committed used the loose tail's distance. Those harsh events
  /// happened at the corrected stop, so they move to its kilometre and to the corrected fix, which later
  /// corrections of the same stop replace in turn. Marks are in commit order, so only the end is scanned.
  private func moveTailHarshKilometres(firstReplacedFix: Int) {
    let km = Int(floor(distanceM / 1000))
    for index in harshKilometreMarks.indices.reversed() {
      if harshKilometreMarks[index].fix < firstReplacedFix {
        break
      }
      harshKilometreMarks[index].fix = fixCount
      harshKilometreMarks[index].km = km
    }
  }

  private func gpsWindowAccel() -> (
    longitudinal: Double?,
    lateral: Double?,
    yawRateRadps: Double?,
    pathOnlyLateral: Bool,
    entrySpeedMps: Double?,
    exitSpeedMps: Double?,
    dtSec: Double?,
    stepM: Double?,
    entryPathSpeedMps: Double?
  ) {
    guard let current = lastGoodLocation, current.speedMps != nil else {
      return (nil, nil, nil, false, nil, nil, nil, nil, nil)
    }
    var previous: HarshyLocationSample?
    var previousIndex = -1
    if location.count >= 2 {
      for i in stride(from: location.count - 2, through: 0, by: -1) {
        let candidate = location[i]
        let dt = current.t - candidate.t
        if dt >= config.gpsAccelWindowMs * 0.6 && locationUsable(candidate) {
          previous = candidate
          previousIndex = i
          break
        }
        if dt > harshyGpsAccelMaxDtSec * 1000 { break }
      }
    }
    guard let previous, let prevSpeed = previous.speedMps, let currentSpeed = current.speedMps else {
      return (nil, nil, nil, false, nil, nil, nil, nil, nil)
    }
    let dtSec = (current.t - previous.t) / 1000
    if dtSec < harshyGpsAccelMinDtSec || dtSec > harshyGpsAccelMaxDtSec {
      return (nil, nil, nil, false, nil, nil, nil, nil, nil)
    }
    let longitudinal = (currentSpeed - prevSpeed) / dtSec
    let before: HarshyLocationSample? = previousIndex > 0 ? location[previousIndex - 1] : nil
    let pathMinM = harshyPathBearingMinM(prevAccuracyM: previous.accuracyM, currAccuracyM: current.accuracyM)
    let pathFromDeg: Double? = before.flatMap {
      harshyPathBearingDeg(from: $0, to: previous, minDistanceM: pathMinM)
    }
    let yaw = harshyConfirmedYawDetail(
      dtSec: dtSec,
      chipFromDeg: previous.courseDeg,
      chipToDeg: current.courseDeg,
      pathFromDeg: pathFromDeg,
      pathToDeg: harshyPathBearingDeg(from: previous, to: current, minDistanceM: pathMinM),
      verticalGyroRadps: meanVerticalGyro(fromT: previous.t, toT: current.t),
      phoneHandheld: openHandheld != nil
    )
    var lateral: Double?
    var yawRate: Double?
    var pathOnlyLateral = false
    let speedsOk = prevSpeed >= config.minSpeedMps && currentSpeed >= config.minSpeedMps
    if let omega = yaw.omega {
      let speed = (currentSpeed + prevSpeed) / 2
      let nextLateral = speed * omega
      if yaw.pathOnly {
        pathOnlyLateral = true
        let hasAcc = previous.accuracyM != nil || current.accuracyM != nil
        let worstAcc = max(previous.accuracyM ?? 0, current.accuracyM ?? 0)
        if hasAcc && worstAcc > harshyPathOnlyCornerMaxAccuracyM {
          lateral = nil
        } else if abs(nextLateral) > harshyPathOnlyLateralMaxMps2 {
          lateral = nil
        } else {
          lateral = nextLateral
        }
      } else {
        lateral = nextLateral
      }
      if speedsOk {
        yawRate = abs(omega)
      }
    } else if speedsOk {
      yawRate = 0
    }
    return (
      longitudinal,
      lateral,
      yawRate,
      pathOnlyLateral,
      prevSpeed,
      currentSpeed,
      dtSec,
      harshyHaversineM(previous, current),
      harshyPathSpeedMps(from: before, to: previous)
    )
  }

  private func meanVerticalGyro(fromT: Double, toT: Double) -> Double? {
    var sum = 0.0
    var count = 0
    for sample in imu.reversed() {
      if sample.t > toT { continue }
      if sample.t < fromT { break }
      guard let yaw = harshyVerticalGyroRadps(gyro: sample.gyro, gravity: sample.gravity) else { continue }
      sum += yaw
      count += 1
    }
    return count == 0 ? nil : sum / Double(count)
  }

  private func currentSpeed() -> Double? { lastGoodLocation?.speedMps }

  private func clearSpeedingHold() {
    speedingHoldSinceT = nil
    speedingHoldPeak = 0
    speedingHoldLat = nil
    speedingHoldLon = nil
    speedingHoldCap = nil
  }

  private func limitsDiffer(_ left: Double?, _ right: Double) -> Bool {
    guard let left else { return false }
    return abs(left - right) >= roadLimitChangeMps
  }

  @discardableResult
  private func closeSpeedingSpan(_ t: Double) -> HarshyDrivingEvent? {
    guard let open = openSpeeding, open.endT == nil else { return nil }
    open.endT = t
    openSpeeding = nil
    harshyTagCompoundOverlaps(events: events, incoming: open, now: t, windowMs: config.compoundWindowMs)
    return open
  }

  private func openSpeedingEvent(
    t: Double,
    speed: Double,
    cap: Double,
    loc: HarshyLocationSample?,
    lat: Double?,
    lon: Double?
  ) -> HarshyDrivingEvent {
    let level = harshyEventLevel(peak: speed, threshold: cap, mediumX: config.harshMediumX, heavyX: config.harshHeavyX)
    let event = HarshyDrivingEvent(
      id: "speeding-\(t)",
      type: harshyEventSpeeding,
      t: t,
      peak: speed,
      severity: harshySeverityFromPeak(peak: speed, threshold: cap),
      level: level,
      lat: lat ?? loc?.lat,
      lon: lon ?? loc?.lon,
      speedMps: speed,
      speedLimitMps: cap
    )
    events.append(event)
    openSpeeding = event
    harshyTagCompoundOverlaps(events: events, incoming: event, now: t, windowMs: config.compoundWindowMs)
    return event
  }

  private func updateSettingsSpeeding(
    t: Double,
    speed: Double?,
    cap: Double,
    loc: HarshyLocationSample?,
    moving: Bool
  ) -> HarshyDrivingEvent? {
    let over = moving && speed != nil && speed! >= cap
    if over, let speed {
      if openSpeeding == nil {
        return openSpeedingEvent(t: t, speed: speed, cap: cap, loc: loc, lat: loc?.lat, lon: loc?.lon)
      }
      if let open = openSpeeding, speed > open.peak {
        open.peak = speed
        open.severity = harshySeverityFromPeak(peak: speed, threshold: cap)
        open.level = harshyEventLevel(peak: speed, threshold: cap, mediumX: config.harshMediumX, heavyX: config.harshHeavyX)
        open.lat = loc?.lat ?? open.lat
        open.lon = loc?.lon ?? open.lon
        open.speedMps = speed
        harshyTagCompoundOverlaps(events: events, incoming: open, now: t, windowMs: config.compoundWindowMs)
        return open
      }
      return nil
    }
    let exit = cap * config.speedingExitX
    if openSpeeding != nil && (speed == nil || speed! < exit || !moving) {
      return closeSpeedingSpan(t)
    }
    return nil
  }

  private func updateSpeedingSpan(
    t: Double,
    speed: Double?,
    loc: HarshyLocationSample?,
    moving: Bool
  ) -> HarshyDrivingEvent? {
    let roadLimit = loc?.speedLimitMps
    let road = roadLimit != nil && roadLimit! > 0
    let cap = road ? roadLimit : config.speedingMps
    guard let cap, cap > 0 else {
      clearSpeedingHold()
      return closeSpeedingSpan(t)
    }
    let limitChanged = limitsDiffer(openSpeeding?.speedLimitMps, cap)
    if !road {
      clearSpeedingHold()
      if limitChanged {
        _ = closeSpeedingSpan(t)
      }
      return updateSettingsSpeeding(t: t, speed: speed, cap: cap, loc: loc, moving: moving)
    }
    if limitChanged {
      _ = closeSpeedingSpan(t)
      clearSpeedingHold()
    }
    let over = moving && speed != nil && speed! > cap + roadSpeedMarginMps
    if over, let speed {
      if let open = openSpeeding {
        clearSpeedingHold()
        if speed > open.peak {
          open.peak = speed
          open.severity = harshySeverityFromPeak(peak: speed, threshold: cap)
          open.level = harshyEventLevel(peak: speed, threshold: cap, mediumX: config.harshMediumX, heavyX: config.harshHeavyX)
          open.lat = loc?.lat ?? open.lat
          open.lon = loc?.lon ?? open.lon
          open.speedMps = speed
          harshyTagCompoundOverlaps(events: events, incoming: open, now: t, windowMs: config.compoundWindowMs)
          return open
        }
        return nil
      }
      let sameHold = speedingHoldSinceT != nil && speedingHoldCap != nil && !limitsDiffer(speedingHoldCap, cap)
      if !sameHold {
        speedingHoldSinceT = t
        speedingHoldCap = cap
        speedingHoldPeak = speed
        speedingHoldLat = loc?.lat
        speedingHoldLon = loc?.lon
      } else if speed > speedingHoldPeak {
        speedingHoldPeak = speed
        speedingHoldLat = loc?.lat ?? speedingHoldLat
        speedingHoldLon = loc?.lon ?? speedingHoldLon
      }
      if let since = speedingHoldSinceT, t - since >= roadSpeedHoldMs {
        let opened = openSpeedingEvent(
          t: since,
          speed: speedingHoldPeak,
          cap: cap,
          loc: loc,
          lat: speedingHoldLat,
          lon: speedingHoldLon
        )
        clearSpeedingHold()
        return opened
      }
      return nil
    }
    clearSpeedingHold()
    let exit = cap * config.speedingExitX
    if openSpeeding != nil && (speed == nil || speed! < exit || !moving) {
      return closeSpeedingSpan(t)
    }
    return nil
  }

  private func clearBrakeAxis() {
    brakeForward = nil
    brakeForwardGravity = nil
    imuBrakeSinceT = nil
    imuBrakeLastT = nil
    imuBrakePeak = 0
  }

  private func resolveImuBrake(t: Double) -> Double? {
    guard let sample = lastImu else { return nil }
    if openHandheld != nil {
      clearBrakeAxis()
      return nil
    }
    let gravity = sample.gravity
    if brakeForward != nil && harshyGravityTiltDeg(from: brakeForwardGravity, to: gravity) > harshyImuBrakeAxisTiltDeg {
      clearBrakeAxis()
      return nil
    }

    let speedNow = currentSpeed()
    let gpsLong = longitudinalAccelMps2
    let linear = harshySampleLinearAccel(sample)
    let share = harshyVerticalShare(linear: linear, gravity: gravity)
    if let speedNow, let gpsLong, speedNow >= harshyImuBrakeLearnMinMps, share <= config.impactVerticalMax {
      if let pointed = harshyForwardSampleFromGps(
        harshyHorizontalLinear(linear, gravity: gravity),
        gpsLongitudinal: gpsLong
      ) {
        brakeForward = harshyBlendForwardAxis(brakeForward, sample: pointed)
        brakeForwardGravity = gravity.map { harshyCopyVec($0) }
      }
    }

    let forward = brakeForward
    let lastMoving = lastMovingAtMs
    let settled = t - startedAtMs >= config.jerkSettleMs
    let recent = lastMoving != nil && t - lastMoving! <= harshyImuBrakeRecentMs
    let braking = forward == nil
      ? 0.0
      : harshyBrakeAlongForward(harshyHorizontalLinear(linear, gravity: gravity), forward: forward!)
    let holding =
      forward != nil &&
      settled &&
      recent &&
      share <= config.impactVerticalMax &&
      braking >= config.harshBrakeMps2
    if !holding {
      imuBrakeSinceT = nil
      imuBrakeLastT = nil
      imuBrakePeak = 0
      return nil
    }
    if imuBrakeSinceT == nil || imuBrakeLastT == nil || t - imuBrakeLastT! > harshyImuBrakeGapMs {
      imuBrakeSinceT = t
      imuBrakePeak = braking
    }
    imuBrakeLastT = t
    imuBrakePeak = max(imuBrakePeak, braking)
    guard let opened = imuBrakeSinceT, t - opened >= harshyImuBrakeHoldMs else { return nil }
    return imuBrakePeak
  }

  private func detectFromMotion(_ t: Double, includeSmooth: Bool = false) -> [HarshyDrivingEvent] {
    var emitted: [HarshyDrivingEvent] = []
    let speed = currentSpeed()
    let moving = speed != nil && speed! >= config.minSpeedMps
    let loc = lastGoodLocation
    if let speeding = updateSpeedingSpan(t: t, speed: speed, loc: loc, moving: moving) {
      emitted.append(speeding)
    }
    // IMU ticks between fixes reuse the last GPS window; once it is stale it no longer describes motion.
    let gpsFresh = gpsMotionAtT.map { t - $0 <= harshyGpsMotionMaxAgeMs } ?? false
    let longitudinal = gpsFresh ? longitudinalAccelMps2 : nil
    if moving, let longAccel = longitudinal, longAccel >= config.harshAccelMps2 {
      if let event = maybeEmit(
        type: harshyEventHarshAccel,
        t: t,
        peak: longAccel,
        threshold: config.harshAccelMps2,
        location: loc,
        speedMps: speed
      ) {
        emitted.append(event)
      }
    } else if gpsFresh, harshyGpsHarshBrakeQualifies(
      gpsBrake,
      minSpeedMps: config.minSpeedMps,
      harshBrakeMps2: config.harshBrakeMps2
    ) {
      if let event = maybeEmit(
        type: harshyEventHarshBrake,
        t: t,
        peak: abs(longitudinal ?? 0),
        threshold: config.harshBrakeMps2,
        location: loc,
        speedMps: speed
      ) {
        emitted.append(event)
      }
    }
    if !includeSmooth, let peak = resolveImuBrake(t: t) {
      if let event = maybeEmit(
        type: harshyEventHarshBrake,
        t: t,
        peak: peak,
        threshold: config.harshBrakeMps2,
        location: loc,
        speedMps: speed
      ) {
        emitted.append(event)
      }
    }
    let latAccel = gpsFresh ? lateralAccelMps2 : nil
    let cornering = moving && latAccel != nil && abs(latAccel!) >= config.harshCornerMps2
    if cornering, let latAccel {
      let event: HarshyDrivingEvent?
      if pathOnlyLateral {
        event = resolvePathOnlyHarshCorner(t: t, location: loc, speedMps: speed)
      } else {
        event = maybeEmit(
          type: harshyEventHarshCorner,
          t: t,
          peak: abs(latAccel),
          threshold: config.harshCornerMps2,
          location: loc,
          speedMps: speed
        )
      }
      if !pathOnlyLateral {
        harshCornerHold = nil
      }
      if let event {
        emitted.append(event)
      }
    } else if gpsFresh {
      harshCornerHold = nil
    }
    let swervePeak = gpsFresh ? resolveSwervePeak(t: t, speed: speed, cornering: cornering, yaw: yawRateRadps) : nil
    if let peak = swervePeak {
      if let event = maybeEmit(
        type: harshyEventSwerve,
        t: t,
        peak: peak,
        threshold: config.harshSwerveRadps,
        location: loc,
        speedMps: speed
      ) {
        emitted.append(event)
      }
    }
    let gpsWeak =
      loc == nil || loc?.accuracyM == nil || (loc?.accuracyM ?? 0) > config.maxLocationAccuracyM
    let imuMag = lastImu.map(harshyMotionAccelMagnitude)
    let jerkSettled = t - startedAtMs >= config.jerkSettleMs
    let lastImpact = lastEventAt[harshyPossibleImpactType]
    let impactQuiet =
      impactPulse == nil &&
      pendingImpact == nil &&
      (lastImpact == nil || t - lastImpact! >= config.impactCooldownMs)
    if jerkSettled && impactQuiet && gpsWeak, let imuMag, imuMag >= config.harshBrakeMps2 {
      if let event = maybeEmit(
        type: harshyEventJerk,
        t: t,
        peak: imuMag,
        threshold: config.harshBrakeMps2,
        location: loc,
        speedMps: speed
      ) {
        emitted.append(event)
      }
    }
    if includeSmooth {
      emitted.append(contentsOf: updateSmoothCredits(t: t, moving: moving, loc: loc, speed: speed))
      emitted.append(contentsOf: awardCleanKilometres(t: t, loc: loc, speed: speed))
    }
    return emitted
  }

  private func resolveSwervePeak(
    t: Double,
    speed: Double?,
    cornering: Bool,
    yaw: Double?
  ) -> Double? {
    let thr = config.harshSwerveRadps
    let exitThr = thr * 0.5
    guard let yaw else {
      swerveElevatedSinceT = nil
      swerveElevatedPeak = 0
      swerveElevatedRiseJerk = 0
      swerveElevatedAtSpeed = nil
      swerveElevatedPathOnly = false
      return nil
    }
    if yaw >= thr {
      if swerveElevatedSinceT == nil {
        swerveElevatedSinceT = t
        swerveElevatedPeak = yaw
        swerveElevatedRiseJerk = yawJerkRadps2 ?? 0
        swerveElevatedAtSpeed = speed
        swerveElevatedPathOnly = pathOnlyLateral
      } else {
        if yaw > swerveElevatedPeak {
          swerveElevatedPeak = yaw
        }
        if let jerk = yawJerkRadps2, jerk > swerveElevatedRiseJerk {
          swerveElevatedRiseJerk = jerk
        }
        if let speed {
          swerveElevatedAtSpeed = max(swerveElevatedAtSpeed ?? speed, speed)
        }
        if pathOnlyLateral {
          swerveElevatedPathOnly = true
        }
      }
      return nil
    }
    guard let since = swerveElevatedSinceT else { return nil }
    let elevatedMs = t - since
    let peak = swerveElevatedPeak
    let riseJerk = swerveElevatedRiseJerk
    let peakSpeed = swerveElevatedAtSpeed
    let pathOnly = swerveElevatedPathOnly
    swerveElevatedSinceT = nil
    swerveElevatedPeak = 0
    swerveElevatedRiseJerk = 0
    swerveElevatedAtSpeed = nil
    swerveElevatedPathOnly = false
    if yaw > exitThr {
      return nil
    }
    if pathOnly {
      return nil
    }
    if harshyIsSwerveMotion(
      speedMps: peakSpeed ?? speed,
      cornering: cornering,
      peakYawRadps: peak,
      riseJerkRadps2: riseJerk,
      elevatedMs: elevatedMs,
      config: config
    ) {
      return peak
    }
    return nil
  }

  private struct SmoothHold {
    var sinceT: Double
    var sinceDistanceM: Double
    var peak: Double
    var sign: Int?
    var headingAtStartDeg: Double?
    var speedAtStartMps: Double? = nil
  }

  /// Path-only harsh corners need same-sign lateral held with a real heading change.
  private func resolvePathOnlyHarshCorner(
    t: Double,
    location loc: HarshyLocationSample?,
    speedMps: Double?
  ) -> HarshyDrivingEvent? {
    guard let lateral = lateralAccelMps2, lateral != 0 else {
      harshCornerHold = nil
      return nil
    }
    let sign = lateral > 0 ? 1 : -1
    let magnitude = abs(lateral)
    guard let heading = latestPathHeadingDeg() else {
      harshCornerHold = nil
      return nil
    }
    if let hold = harshCornerHold, hold.sign == sign {
      var updated = hold
      updated.peak = max(hold.peak, magnitude)
      harshCornerHold = updated
      let heldMs = t - updated.sinceT
      let movedM = distanceM - updated.sinceDistanceM
      if heldMs < harshyHarshCornerHoldMs || movedM < harshyHarshCornerHoldMinM {
        return nil
      }
      guard let startHeading = updated.headingAtStartDeg,
        abs(harshyUnwrapDeltaDeg(fromDeg: startHeading, toDeg: heading)) >= harshyHarshCornerMinTurnDeg
      else {
        return nil
      }
      harshCornerHold = nil
      return maybeEmit(
        type: harshyEventHarshCorner,
        t: t,
        peak: updated.peak,
        threshold: config.harshCornerMps2,
        location: loc,
        speedMps: speedMps
      )
    }
    harshCornerHold = SmoothHold(
      sinceT: t,
      sinceDistanceM: distanceM,
      peak: magnitude,
      sign: sign,
      headingAtStartDeg: heading
    )
    return nil
  }

  private func latestPathHeadingDeg() -> Double? {
    guard let current = lastGoodLocation else { return nil }
    if location.count < 2 { return nil }
    for i in stride(from: location.count - 2, through: 0, by: -1) {
      let previous = location[i]
      if let bearing = harshyPathBearingDeg(from: previous, to: current) {
        return bearing
      }
      if current.t - previous.t > harshyGpsAccelMaxDtSec * 1000 {
        break
      }
    }
    return nil
  }

  private func smoothMagnitude(type: String, longitudinal: Double?, lateral: Double?) -> Double? {
    let magnitude: Double
    let harsh: Double
    switch type {
    case harshyEventSmoothAccel:
      guard let longitudinal, longitudinal > 0 else { return nil }
      magnitude = longitudinal
      harsh = config.harshAccelMps2
    case harshyEventSmoothBrake:
      guard let longitudinal, longitudinal < 0 else { return nil }
      magnitude = -longitudinal
      harsh = config.harshBrakeMps2
    default:
      guard let lateral else { return nil }
      magnitude = abs(lateral)
      harsh = config.harshCornerMps2
    }
    let ceiling = harsh * harshySmoothCeilingX
    let floor = type == harshyEventSmoothCorner ? harshySmoothFloorMps2 : harshySmoothCreepFloorMps2
    if ceiling < floor || magnitude < floor || magnitude > ceiling {
      return nil
    }
    return magnitude
  }

  private func updateSmoothCredits(
    t: Double,
    moving: Bool,
    loc: HarshyLocationSample?,
    speed: Double?
  ) -> [HarshyDrivingEvent] {
    var emitted: [HarshyDrivingEvent] = []
    for type in [harshyEventSmoothAccel, harshyEventSmoothBrake, harshyEventSmoothCorner] {
      let magnitude = moving ? smoothMagnitude(type: type, longitudinal: longitudinalAccelMps2, lateral: lateralAccelMps2) : nil
      guard let magnitude else {
        smoothHold.removeValue(forKey: type)
        continue
      }
      if type == harshyEventSmoothCorner {
        guard let lateral = lateralAccelMps2, lateral != 0 else {
          smoothHold.removeValue(forKey: type)
          continue
        }
        let sign = lateral > 0 ? 1 : -1
        guard let heading = latestPathHeadingDeg() else {
          smoothHold.removeValue(forKey: type)
          continue
        }
        if let hold = smoothHold[type], hold.sign == sign {
          var updated = hold
          updated.peak = max(hold.peak, magnitude)
          smoothHold[type] = updated
          let heldMs = t - updated.sinceT
          let movedM = distanceM - updated.sinceDistanceM
          if heldMs < harshySmoothHoldMs || movedM < harshySmoothHoldMinM {
            continue
          }
          guard let startHeading = updated.headingAtStartDeg,
            abs(harshyUnwrapDeltaDeg(fromDeg: startHeading, toDeg: heading)) >= harshySmoothCornerMinTurnDeg
          else {
            continue
          }
          if let lastCreditM = smoothCreditAtM[type], distanceM - lastCreditM < harshySmoothGapM {
            continue
          }
          let event = HarshyDrivingEvent(
            id: "\(type)-\(t)",
            type: type,
            t: t,
            peak: updated.peak,
            severity: 0,
            level: "light",
            lat: loc?.lat,
            lon: loc?.lon,
            speedMps: speed
          )
          events.append(event)
          smoothCreditAtM[type] = distanceM
          smoothHold.removeValue(forKey: type)
          emitted.append(event)
        } else {
          smoothHold[type] = SmoothHold(
            sinceT: t,
            sinceDistanceM: distanceM,
            peak: magnitude,
            sign: sign,
            headingAtStartDeg: heading
          )
        }
        continue
      }
      guard var hold = smoothHold[type] else {
        smoothHold[type] = SmoothHold(
          sinceT: t,
          sinceDistanceM: distanceM,
          peak: magnitude,
          sign: nil,
          headingAtStartDeg: nil,
          speedAtStartMps: speed
        )
        continue
      }
      hold.peak = max(hold.peak, magnitude)
      smoothHold[type] = hold
      let heldMs = t - hold.sinceT
      let movedM = distanceM - hold.sinceDistanceM
      let creep = hold.peak < harshySmoothFloorMps2
      if creep {
        let delta: Double
        if let speed, let start = hold.speedAtStartMps {
          delta = abs(speed - start)
        } else {
          delta = 0
        }
        if heldMs < harshySmoothCreepHoldMs ||
          movedM < harshySmoothCreepHoldMinM ||
          delta < harshySmoothCreepMinSpeedDeltaMps {
          continue
        }
      } else if heldMs < harshySmoothHoldMs || movedM < harshySmoothHoldMinM {
        continue
      }
      if let lastCreditM = smoothCreditAtM[type], distanceM - lastCreditM < harshySmoothGapM {
        continue
      }
      let event = HarshyDrivingEvent(
        id: "\(type)-\(t)",
        type: type,
        t: t,
        peak: hold.peak,
        severity: 0,
        level: "light",
        lat: loc?.lat,
        lon: loc?.lon,
        speedMps: speed
      )
      events.append(event)
      smoothCreditAtM[type] = distanceM
      smoothHold.removeValue(forKey: type)
      emitted.append(event)
    }
    return emitted
  }

  private func awardCleanKilometres(
    t: Double,
    loc: HarshyLocationSample?,
    speed: Double?
  ) -> [HarshyDrivingEvent] {
    var emitted: [HarshyDrivingEvent] = []
    while distanceM >= Double(awardedKm + 1) * 1000 {
      let index = awardedKm
      awardedKm += 1
      if kilometreSpoiled(index) {
        continue
      }
      emitted.append(awardCleanKilometre(index: index, t: t, loc: loc, speed: speed))
    }
    return emitted
  }

  /// A stop correction can change distance and move harsh marks, so kilometres from `fromKm` up are closed
  /// again from the corrected state: valid awards stay, ones no longer reached or now spoiled are taken back,
  /// and newly clean ones are awarded. Kilometres below `fromKm` were closed before the replaced fixes.
  private func reconcileCleanKilometres(
    fromKm: Int,
    t: Double,
    loc: HarshyLocationSample?,
    speed: Double?
  ) -> [HarshyDrivingEvent] {
    let completed = Int(floor(distanceM / 1000))
    var emitted: [HarshyDrivingEvent] = []
    let upTo = max(awardedKm, completed)
    if fromKm < upTo {
      for index in fromKm..<upTo {
        let clean = index < completed && !kilometreSpoiled(index)
        let awarded = cleanKilometres.contains(index)
        if awarded && !clean {
          cleanKilometres.remove(index)
          let id = cleanKilometreId(index)
          events.removeAll { $0.id == id }
        } else if !awarded && clean {
          emitted.append(awardCleanKilometre(index: index, t: t, loc: loc, speed: speed))
        }
      }
    }
    awardedKm = completed
    return emitted
  }

  private func awardCleanKilometre(
    index: Int,
    t: Double,
    loc: HarshyLocationSample?,
    speed: Double?
  ) -> HarshyDrivingEvent {
    let event = cleanKilometreEvent(index: index, t: t, loc: loc, speed: speed)
    events.append(event)
    cleanKilometres.insert(index)
    return event
  }

  private func cleanKilometreId(_ index: Int) -> String {
    "smooth_km-\(index + 1)"
  }

  private func cleanKilometreEvent(
    index: Int,
    t: Double,
    loc: HarshyLocationSample?,
    speed: Double?
  ) -> HarshyDrivingEvent {
    HarshyDrivingEvent(
      id: cleanKilometreId(index),
      type: harshyEventSmoothKm,
      t: t,
      peak: index + 1 <= 10 ? 2.0 : 1.0,
      severity: 0,
      level: "light",
      lat: loc?.lat,
      lon: loc?.lon,
      speedMps: speed
    )
  }

  private func buildMetrics(_ t: Double) -> HarshyLiveMetrics {
    let durationMs = max(0, t - startedAtMs)
    let speedMps = currentSpeed()
    let moving = speedMps != nil && speedMps! >= config.minSpeedMps
    let latAccel = lateralAccelMps2
    let cornering = moving && latAccel != nil && abs(latAccel!) >= config.harshCornerMps2
    let elevatedMs = swerveElevatedSinceT.map { t - $0 }
    let liveSwerve =
      swerveElevatedSinceT != nil &&
      elevatedMs != nil &&
      elevatedMs! <= config.swerveMaxElevatedMs &&
      harshyIsSwerveMotion(
        speedMps: swerveElevatedAtSpeed ?? speedMps,
        cornering: cornering,
        peakYawRadps: swerveElevatedPeak,
        riseJerkRadps2: swerveElevatedRiseJerk,
        elevatedMs: max(elevatedMs!, 1),
        config: config
      )
    let swerveYaw = liveSwerve ? swerveElevatedPeak : nil
    let levels = harshyLiveHarshLevels(
      moving: moving,
      longitudinal: longitudinalAccelMps2,
      lateral: lateralAccelMps2,
      yawRateRadps: swerveYaw,
      config: config
    )
    let last = lastImu
    let points = harshyScoreEvents(events, config: config, distanceM: distanceM, durationMs: durationMs)
    return HarshyLiveMetrics(
      t: t,
      speedMps: speedMps,
      speedKmh: speedMps.map(harshyMpsToKmh),
      headingDeg: heading.headingDeg,
      altitudeM: lastGoodLocation?.altitudeM,
      locationAccuracyM: lastGoodLocation?.accuracyM,
      longitudinalAccelMps2: longitudinalAccelMps2,
      lateralAccelMps2: lateralAccelMps2,
      verticalAccelMps2: last?.linearAccel?.z ?? last?.accel.z,
      accelMagnitudeMps2: last.map { harshyMagnitude($0.linearAccel ?? $0.accel) },
      gyroMagnitudeRadps: last?.gyro.map(harshyMagnitude),
      accelLevel: levels.accelLevel,
      brakeLevel: levels.brakeLevel,
      cornerLevel: levels.cornerLevel,
      yawRateRadps: yawRateRadps,
      swerveLevel: levels.swerveLevel,
      distanceM: distanceM,
      durationMs: durationMs,
      points: points,
      score: harshyRelativeScore(
        points,
        distanceM: distanceM,
        refDistanceKm: config.score.refDistanceKm,
        minDistanceKm: config.score.minDistanceKm
      )
    )
  }

  private func emitPossibleImpact(
    pending: HarshyPendingImpact,
    direction: String,
    speedMps: Double?
  ) -> HarshyDrivingEvent {
    let event = HarshyDrivingEvent(
      id: "possible_impact-\(pending.t)",
      type: harshyPossibleImpactType,
      t: pending.t,
      peak: pending.peak,
      severity: harshySeverityFromPeak(peak: pending.peak, threshold: config.impactPeakMps2),
      level: harshyEventLevel(
        peak: pending.peak,
        threshold: config.impactPeakMps2,
        mediumX: config.harshMediumX,
        heavyX: config.harshHeavyX
      ),
      lat: pending.lat,
      lon: pending.lon,
      speedMps: speedMps,
      impactDirection: direction
    )
    events.append(event)
    lastEventAt[harshyPossibleImpactType] = pending.t
    lastEventLevel[harshyPossibleImpactType] = event.level
    pendingImpact = nil
    return event
  }

  private func resolvePendingImpact(now: Double, force: Bool) -> HarshyDrivingEvent? {
    guard let pending = pendingImpact else { return nil }
    switch harshyDecidePendingImpact(
      pending: pending,
      location: location,
      now: now,
      force: force,
      config: config
    ) {
    case .wait:
      return nil
    case .discard:
      pendingImpact = nil
      return nil
    case let .emit(direction, speedMps):
      return emitPossibleImpact(pending: pending, direction: direction, speedMps: speedMps)
    }
  }

  private func acceptClosedImpactPulse(_ pulse: HarshyImpactPulse) -> HarshyDrivingEvent? {
    if pendingImpact != nil { return nil }
    switch harshyDecideClosedPulse(
      pulse: pulse,
      imu: imu,
      location: location,
      lastLat: lastGoodLocation?.lat,
      lastLon: lastGoodLocation?.lon,
      startedAtMs: startedAtMs,
      lastImpactAt: lastEventAt[harshyPossibleImpactType],
      config: config
    ) {
    case .reject:
      return nil
    case let .pending(next):
      pendingImpact = next
      return resolvePendingImpact(now: pulse.lastAboveT, force: false)
    }
  }

  private func ingestHandheldImu(_ sample: HarshyImuSample) -> [HarshyDrivingEvent] {
    let speed = currentSpeed()
    let moving = speed.map { $0 >= config.minSpeedMps } ?? false
    let stepped = harshyAdvanceHandheld(
      filter: handheld,
      open: openHandheld,
      lastClosedAt: lastEventAt[harshyPhoneHandheldType],
      sample: sample,
      moving: moving,
      speedMps: speed,
      location: lastGoodLocation,
      startedAtMs: startedAtMs,
      config: config
    )
    handheld = stepped.filter
    openHandheld = stepped.open
    if let closedAt = stepped.lastClosedAt {
      lastEventAt[harshyPhoneHandheldType] = closedAt
    }
    guard let emitted = stepped.emitted else { return [] }
    if emitted.endT == nil && !events.contains(where: { $0 === emitted }) {
      events.append(emitted)
      lastEventLevel[harshyPhoneHandheldType] = emitted.level
    } else if emitted.endT == nil {
      lastEventLevel[harshyPhoneHandheldType] = emitted.level
    }
    return [emitted]
  }

  private func flushHandheld(_ endedAtMs: Double) {
    if harshyCloseHandheldSpan(openHandheld, t: endedAtMs) != nil {
      lastEventAt[harshyPhoneHandheldType] = endedAtMs
    }
    openHandheld = nil
  }

  private func ingestImpactImu(_ sample: HarshyImuSample) -> [HarshyDrivingEvent] {
    var emitted: [HarshyDrivingEvent] = []
    if pendingImpact == nil {
      let stepped = harshyAdvanceImpactPulse(
        pulse: impactPulse,
        sample: sample,
        floorMps2: config.impactFloorMps2
      )
      impactPulse = stepped.pulse
      if let closed = stepped.closed, let event = acceptClosedImpactPulse(closed) {
        emitted.append(event)
      }
    }
    if let pending = resolvePendingImpact(now: sample.t, force: false) {
      emitted.append(pending)
    }
    return emitted
  }

  private func flushImpact(_ endedAtMs: Double) {
    if let pulse = impactPulse {
      _ = acceptClosedImpactPulse(pulse)
      impactPulse = nil
    }
    _ = resolvePendingImpact(now: endedAtMs, force: true)
  }

  private func summarizeTrip(_ endedAtMs: Double) -> HarshyTripMetrics {
    let durationMs = max(0, endedAtMs - startedAtMs)
    let points = harshyScoreEvents(events, config: config, distanceM: distanceM, durationMs: durationMs)
    return HarshyTripMetrics(
      distanceM: distanceM,
      durationMs: durationMs,
      maxSpeedMps: maxSpeedMps,
      avgSpeedMps: speedCount == 0 ? nil : speedSum / Double(speedCount),
      points: points,
      score: harshyRelativeScore(
        points,
        distanceM: distanceM,
        refDistanceKm: config.score.refDistanceKm,
        minDistanceKm: config.score.minDistanceKm
      ),
      eventCounts: harshyEventCounts(events)
    )
  }
}

public func harshyCreateTripAnalyzer(
  config: HarshyDetectorConfig?,
  sessionId: String,
  startedAtMs: Double,
  device: HarshyDeviceInfo,
  trigger: String = "manual",
  capture: HarshyNativeStartOptions? = nil,
  imuHz: Int? = nil,
  maxImuSamples: Int? = nil
) -> HarshyTripAnalyzer {
  HarshyTripAnalyzer(
    config: config,
    sessionId: sessionId,
    startedAtMs: startedAtMs,
    device: device,
    trigger: trigger,
    capture: capture,
    imuHz: imuHz,
    maxImuSamples: maxImuSamples
  )
}

public func harshyScoreExposureScale(
  distanceM: Double,
  durationMs _: Double,
  config: HarshyDetectorConfig
) -> Double {
  let km = max(distanceM / 1000, config.score.minDistanceKm)
  let exposure = km / config.score.refDistanceKm
  return harshyClamp(1 / max(exposure, 1e-6), harshyScoreExposureMin, harshyScoreExposureMax)
}

/// Points for one event: fixed bands scaled by the event's `score` weight relative to its default.
/// Distance, time, and severity do not change them. Overlaps do not add a further amount.
public func harshyEventScorePoints(
  _ event: HarshyDrivingEvent,
  config: HarshyDetectorConfig,
  distanceM _: Double
) -> Double {
  let weights = config.score
  let defaults = HarshyDetectorConfig.default.score
  switch event.type {
  case harshyEventSmoothKm:
    if event.peak >= 2.5 { return 3 }
    if event.peak >= 1.5 { return 2 }
    return 1
  case harshyEventSmoothAccel:
    return harshyWeighted(harshySmoothPoints(event.peak), weights.smoothAccel, defaults.smoothAccel)
  case harshyEventSmoothBrake:
    return harshyWeighted(harshySmoothPoints(event.peak), weights.smoothBrake, defaults.smoothBrake)
  case harshyEventSmoothCorner:
    return harshyWeighted(2, weights.smoothCorner, defaults.smoothCorner)
  case harshyEventHarshAccel:
    return harshyWeighted(
      harshyBandPoints(event.level, light: -5, medium: -8, heavy: -12), weights.harshAccel, defaults.harshAccel)
  case harshyEventHarshBrake:
    return harshyWeighted(
      harshyBandPoints(event.level, light: -8, medium: -12, heavy: -16), weights.harshBrake, defaults.harshBrake)
  case harshyEventHarshCorner:
    return harshyWeighted(
      harshyBandPoints(event.level, light: -4, medium: -8, heavy: -12), weights.harshCorner, defaults.harshCorner)
  case harshyEventSwerve:
    return harshyWeighted(
      harshyBandPoints(event.level, light: -4, medium: -7, heavy: -10), weights.swerve, defaults.swerve)
  case harshyEventJerk:
    return harshyWeighted(
      harshyBandPoints(event.level, light: -3, medium: -5, heavy: -6), weights.jerk, defaults.jerk)
  default:
    return 0
  }
}

private func harshySmoothPoints(_ peak: Double) -> Double {
  peak < harshySmoothFloorMps2 ? 1 : 2
}

/// Scales a fixed point band by the configured weight relative to its default, so defaults keep the bands.
private func harshyWeighted(_ points: Double, _ weight: Double, _ defaultWeight: Double) -> Double {
  if weight == 0 || defaultWeight == 0 { return 0 }
  return points * weight / defaultWeight
}

/// Acceleration magnitude without gravity: the linear sensor, else accelerometer minus the gravity
/// vector, else the raw magnitude minus standard gravity.
func harshyMotionAccelMagnitude(_ sample: HarshyImuSample) -> Double {
  if sample.linearAccel != nil || sample.gravity != nil {
    return harshyMagnitude(harshySampleLinearAccel(sample))
  }
  return abs(harshyMagnitude(sample.accel) - harshyStandardGravityMps2)
}

private func harshyBandPoints(_ level: String, light: Double, medium: Double, heavy: Double) -> Double {
  if level == "heavy" { return heavy }
  if level == "medium" { return medium }
  return light
}

public func harshyScoreEvents(
  _ events: [HarshyDrivingEvent],
  config: HarshyDetectorConfig,
  distanceM: Double,
  durationMs: Double
) -> Double {
  _ = durationMs
  var sum = 0.0
  for event in events {
    sum += harshyEventScorePoints(event, config: config, distanceM: distanceM)
  }
  return min(sum, harshyScoreMax)
}

public func harshyEventCounts(_ events: [HarshyDrivingEvent]) -> [String: Int] {
  var counts = harshyEmptyEventCounts()
  for event in events {
    counts[event.type, default: 0] += 1
  }
  return counts
}

public func harshyAnalyzeTrip(
  location: [HarshyLocationSample],
  imu: [HarshyImuSample],
  sessionId: String,
  startedAtMs: Double,
  endedAtMs: Double,
  device: HarshyDeviceInfo,
  config: HarshyDetectorConfig? = nil,
  trigger: String = "manual",
  capture: HarshyNativeStartOptions? = nil
) -> HarshySessionExport {
  let analyzer = harshyCreateTripAnalyzer(
    config: config,
    sessionId: sessionId,
    startedAtMs: startedAtMs,
    device: device,
    trigger: trigger,
    capture: capture
  )
  let locs = location.sorted { $0.t < $1.t }
  let imus = imu.sorted { $0.t < $1.t }
  var li = 0
  var ii = 0
  while li < locs.count || ii < imus.count {
    let loc = li < locs.count ? locs[li] : nil
    let imuSample = ii < imus.count ? imus[ii] : nil
    let takeLocation = imuSample == nil || (loc != nil && loc!.t <= imuSample!.t)
    if takeLocation, let loc {
      _ = analyzer.pushLocation(loc)
      li += 1
    } else if let imuSample {
      _ = analyzer.pushImu(imuSample)
      ii += 1
    } else {
      break
    }
  }
  return analyzer.finalize(endedAtMs: endedAtMs)
}

func harshyIsoFromEpochMs(_ ms: Double) -> String {
  let date = Date(timeIntervalSince1970: ms / 1000)
  let formatter = ISO8601DateFormatter()
  formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
  return formatter.string(from: date)
}

func harshyNewSessionId() -> String {
  "trip-\(Int(Date().timeIntervalSince1970 * 1000))-\(UUID().uuidString.prefix(8))"
}
