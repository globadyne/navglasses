//
// HeadTracker.swift
//
// Works out the true bearing the wearer is looking at.
//
//   gaze = boat heading when calibrated + head turn since calibration + fine tune
//
// Using the heading at calibration (not the live heading) is deliberate: the
// glasses' orientation is measured against the world, so when the boat turns
// under a still head, the head's world direction does not change and labels
// stay on their targets.
//
// Sources:
//   .glasses - Motion samples from the Ray-Ban Display (the real thing)
//   .phone   - the iPhone's own motion sensors; hold the phone up like a
//              viewfinder to test at your desk
//   .manual  - a slider on the phone, no sensors
//

import CoreMotion
import Foundation
import Observation

enum HeadSource: String, CaseIterable, Identifiable, Sendable {
  case glasses, phone, manual
  var id: String { rawValue }
  var label: String {
    switch self {
    case .glasses: "Glasses"
    case .phone: "Phone"
    case .manual: "Slider"
    }
  }
}

@Observable
@MainActor
final class HeadTracker {
  var source: HeadSource = .glasses {
    didSet { if source != oldValue { sourceChanged() } }
  }
  /// Slider value for .manual, degrees from the bow (negative = port).
  var manualTurnDeg: Double = 0
  /// Small correction the wearer can add by swiping (degrees, positive = starboard).
  var fineTuneDeg: Double = 0
  var reverseDirection = false
  /// Draw where the head will be pointing when the picture reaches the glasses, not where it was.
  var predictTurns = true
  /// How far ahead to predict, seconds. AppModel sets it from the measured time to send a picture.
  @ObservationIgnored var predictionLead: Double = 0
  /// Added to the measured send time: the motion sample's own trip from the glasses, the wait
  /// for the next frame and the lens drawing it aren't in that measurement. Milliseconds.
  var extraLeadMs: Double = 120

  private(set) var headTurnDeg: Double?
  /// Degrees above level (positive = looking up), once "Set looking up" has been done.
  private(set) var pitchDeg: Double?
  /// Move things up and down the lens as the head tilts (needs "Set looking up" once per session).
  var trackPitch = true
  private(set) var status = "Waiting for motion data"
  private(set) var samplesPerSecond: Double = 0
  private(set) var lastSampleAt: Date?

  @ObservationIgnored private var math = HeadMath()
  @ObservationIgnored private var headingAtCalibration: Double?
  @ObservationIgnored private var pendingCalibration = true
  @ObservationIgnored private let phoneMotion = CMMotionManager()
  @ObservationIgnored private var rateCount = 0
  @ObservationIgnored private var rateWindowStart = Date()
  /// Smoothed head turn rate, degrees per second (positive = turning to starboard).
  @ObservationIgnored private var turnRateDps: Double = 0
  @ObservationIgnored private var lastTurn: (deg: Double, t: Int64)?

  /// Called with the boat's current heading whenever it is known.
  @ObservationIgnored var currentBoatHeading: () -> Double? = { nil }

  init() {}

  /// True bearing the wearer is looking at, or nil if not known yet.
  func gaze(boatHeading: Double?) -> Double? {
    switch source {
    case .manual:
      guard let h = boatHeading else { return nil }
      return Geo.wrap360(h + manualTurnDeg + fineTuneDeg)
    case .glasses, .phone:
      guard let turn = headTurnDeg else { return nil }
      if headingAtCalibration == nil, let h = boatHeading {
        // Calibrated before the boat's heading arrived: assume the boat hasn't turned since.
        headingAtCalibration = h
      }
      let base = headingAtCalibration ?? boatHeading ?? 0
      var ahead = turn
      if predictTurns, let at = lastSampleAt, Date().timeIntervalSince(at) < 0.25 {
        // Lead the turn by the send delay, capped so a jerk of the head can't throw labels far off.
        let lead = min(max(predictionLead, 0) + extraLeadMs / 1000, 0.45)
        ahead += max(-35, min(35, turnRateDps * lead))
      }
      let signed = reverseDirection ? -ahead : ahead
      return Geo.wrap360(base + signed + fineTuneDeg)
    }
  }

  /// Head turn relative to the bow right now (for the phone UI), degrees.
  func turnFromBow(boatHeading: Double?) -> Double? {
    guard let g = gaze(boatHeading: boatHeading), let h = boatHeading else {
      return source == .manual ? manualTurnDeg : headTurnDeg
    }
    return Geo.wrap180(g - h)
  }

  /// "I'm looking at the bow now."
  func recenter() {
    fineTuneDeg = 0
    if source == .manual {
      manualTurnDeg = 0
      return
    }
    headingAtCalibration = currentBoatHeading()
    math.calibrate()
    pendingCalibration = !math.isCalibrated
    headTurnDeg = math.isCalibrated ? 0 : nil
    lastTurn = nil
    turnRateDps = 0
    status = math.isCalibrated ? "Tracking" : "Waiting for motion data"
  }

  func nudge(_ deg: Double) { fineTuneDeg += deg }

  /// Second step after re-centring with the eyes on the horizon: look up at the sky and call this.
  /// Teaches the app which way the glasses' sensor nods, which Meta doesn't document.
  @discardableResult
  func setLookingUp() -> Bool {
    guard source != .manual else { return false }
    let ok = math.setLookingUp()
    pitchDeg = math.pitchDegrees()
    status = ok ? "Tracking, up and down too" : "Look up further (at least 10°), then try again"
    return ok
  }

  /// Feed a sample from the glasses (via GlassesController).
  func ingestGlasses(_ sample: HeadSample) {
    guard source == .glasses else { return }
    ingest(sample)
  }

  private func ingest(_ sample: HeadSample) {
    let turn = math.ingest(sample)
    if pendingCalibration {
      // First samples: assume the wearer is facing the bow until they recenter.
      recenter()
    } else {
      headTurnDeg = turn
      updateTurnRate(turn, at: sample.timestampNs)
      pitchDeg = math.pitchDegrees()
    }
    countRate()
  }

  /// Turn rate from successive samples, lightly smoothed so sensor jitter doesn't make labels shake.
  private func updateTurnRate(_ turn: Double?, at t: Int64) {
    guard let turn else { lastTurn = nil; turnRateDps = 0; return }
    defer { lastTurn = (turn, t) }
    guard let prev = lastTurn, t > prev.t else { return }
    let dt = Double(t - prev.t) / 1e9
    guard dt > 0, dt < 0.2 else { turnRateDps = 0; return }
    let rate = Geo.wrap180(turn - prev.deg) / dt
    turnRateDps = turnRateDps * 0.6 + rate * 0.4
    if abs(turnRateDps) < 3 { turnRateDps = 0 }  // still: no prediction, no wobble
  }

  private func countRate() {
    lastSampleAt = Date()
    rateCount += 1
    let elapsed = Date().timeIntervalSince(rateWindowStart)
    if elapsed >= 1 {
      samplesPerSecond = Double(rateCount) / elapsed
      rateCount = 0
      rateWindowStart = Date()
    }
  }

  private func sourceChanged() {
    phoneMotion.stopDeviceMotionUpdates()
    math.reset()
    headTurnDeg = nil
    pendingCalibration = true
    fineTuneDeg = 0
    samplesPerSecond = 0
    switch source {
    case .manual:
      status = "Using the slider"
    case .glasses:
      status = "Waiting for motion data from the glasses"
    case .phone:
      startPhoneMotion()
    }
  }

  private func startPhoneMotion() {
    guard phoneMotion.isDeviceMotionAvailable else {
      status = "This phone has no motion sensors"
      return
    }
    status = "Using the phone's motion sensors"
    phoneMotion.deviceMotionUpdateInterval = 1.0 / 60
    phoneMotion.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] motion, _ in
      guard let self, let m = motion else { return }
      let q = m.attitude.quaternion
      // CoreMotion gravity points down; flip it to match an accelerometer at rest (points up).
      let sample = HeadSample(
        timestampNs: Int64(m.timestamp * 1e9),
        orientation: Quat(w: q.w, x: q.x, y: q.y, z: q.z),
        accelerometer: Vec3(x: -m.gravity.x, y: -m.gravity.y, z: -m.gravity.z),
        gyroscope: Vec3(x: m.rotationRate.x, y: m.rotationRate.y, z: m.rotationRate.z)
      )
      MainActor.assumeIsolated { self.ingest(sample) }
    }
  }

  /// Call once at launch to start whichever source is selected.
  func start() { sourceChanged() }
}
