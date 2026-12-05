//
// AppModel.swift
//
// Runs the loop: boat data + head direction -> HUDFrame -> phone preview and glasses.
// Sends to the glasses only when the picture changes, never overlapping sends, and
// no faster than the rate set in Settings.
//

import Foundation
import Observation
import UIKit

@Observable
@MainActor
final class AppModel {
  let bridge: BridgeClient
  let head: HeadTracker
  let glasses: GlassesController

  // Settings (saved between launches)
  var bridgeAddress: String { didSet { save(); if !useDemoData { bridge.connect(to: bridgeAddress) } } }
  var useDemoData: Bool { didSet { save(); applyDataSource() } }
  var lensMode: LensMode { didSet { save() } }
  var maxUpdatesPerSecond: Double { didSet { save() } }
  /// Size of the picture sent to the glasses: 1 = 600 px (sharpest), smaller sends faster.
  var pictureScale: Double { didSet { save() } }
  var hud: HUDSettings { didSet { save() } }
  /// Warn on the lens when the glasses' battery is at or below this (and not charging).
  var batteryWarnPercent: Int = 20
  /// For a boat with no compass that isn't moving (no heading, no course): the way the bow
  /// points, typed in. Only used while the boat sends neither.
  var useFixedHeading: Bool { didSet { save() } }
  var fixedHeadingDeg: Double { didSet { save() } }

  /// The boat data, with the fixed heading filled in when the boat sends no heading or course.
  var snapshot: BoatSnapshot? {
    guard var s = bridge.snapshot else { return nil }
    if fixedHeadingActive { s.own?.hdg = fixedHeadingDeg }
    return s
  }
  /// True while the fixed heading stands in for a missing one.
  var fixedHeadingActive: Bool {
    useFixedHeading && bridge.snapshot?.own != nil && bridge.snapshot?.referenceHeading == nil
  }

  private(set) var frame: HUDFrame = .waiting
  private(set) var preview: UIImage?
  private(set) var acknowledged: Set<String> = []
  /// Ships the wearer has picked out (by `Target.key`): boxed, always labelled, trail drawn.
  private(set) var selectedTargets: Set<String> = []

  @ObservationIgnored private var demo = DemoFeed()
  @ObservationIgnored private var loop: Task<Void, Never>?
  @ObservationIgnored private var demoLoop: Task<Void, Never>?
  @ObservationIgnored private var lastSentFrame: HUDFrame?
  @ObservationIgnored private var lastSentAt = Date.distantPast
  @ObservationIgnored private var lastPreviewAt = Date.distantPast
  @ObservationIgnored private var ackExpiry: [String: Date] = [:]
  @ObservationIgnored private let defaults = UserDefaults.standard
  /// This boat's track: the bridge's recording (or the demo's), extended as the boat moves.
  @ObservationIgnored private var ownTrack: [TrackPoint] = []
  @ObservationIgnored private var ownTrackSeed = ""
  /// Recent positions of every target, recorded as data arrives, so a ship selected now
  /// shows where it has already been.
  @ObservationIgnored private var targetTrails: [String: [TrackPoint]] = [:]
  @ObservationIgnored private var trailsFromDemo = false

  /// Call after `Wearables.configure()`.
  init() {
    bridge = BridgeClient()
    head = HeadTracker()
    glasses = GlassesController()
    let d = UserDefaults.standard
    bridgeAddress = d.string(forKey: "bridgeAddress") ?? ""
    useDemoData = d.object(forKey: "useDemoData") as? Bool ?? true
    lensMode = LensMode(rawValue: d.string(forKey: "lensMode") ?? "") ?? .picture
    maxUpdatesPerSecond = d.object(forKey: "maxUpdatesPerSecond") as? Double ?? 15
    pictureScale = d.object(forKey: "pictureScale") as? Double ?? 0.67
    useFixedHeading = d.bool(forKey: "useFixedHeading")
    fixedHeadingDeg = d.object(forKey: "fixedHeadingDeg") as? Double ?? 0
    var s = HUDSettings()
    if let v = d.object(forKey: "fovDeg") as? Double { s.fovDeg = v }
    if let v = d.object(forKey: "cpaCautionNm") as? Double { s.cpaCautionNm = v }
    if let v = d.object(forKey: "cpaDangerNm") as? Double { s.cpaDangerNm = v }
    if let v = d.object(forKey: "markRangeNm") as? Double { s.markRangeNm = v }
    if let v = d.object(forKey: "showMarks") as? Bool { s.showMarks = v }
    if let v = d.object(forKey: "dangerMarkAlarm") as? Bool { s.dangerMarkAlarm = v }
    if let v = d.object(forKey: "dangerMarkNm") as? Double { s.dangerMarkNm = v }
    if let v = d.object(forKey: "dangerPassNm") as? Double { s.dangerPassNm = v }
    if let v = d.object(forKey: "eyeHeightM") as? Double { s.eyeHeightM = v }
    if let v = d.object(forKey: "horizonDeg") as? Double { s.horizonDeg = v }
    if let v = d.object(forKey: "showRoute") as? Bool { s.showRoute = v }
    if let v = d.object(forKey: "animateRoute") as? Bool { s.animateRoute = v }
    if let v = d.object(forKey: "showTracks") as? Bool { s.showTracks = v }
    if let v = d.object(forKey: "trackRangeNm") as? Double { s.trackRangeNm = v }
    if let v = TrailMode(rawValue: d.string(forKey: "targetTrails") ?? "") { s.targetTrails = v }
    if let v = d.object(forKey: "trailMinutes") as? Double { s.trailMinutes = v }
    if let v = d.stringArray(forKey: "hiddenSources") { s.hiddenSources = Set(v) }
    if let v = LensLook(rawValue: d.string(forKey: "lensLook") ?? "") { s.lensLook = v }
    if let v = d.object(forKey: "lookAtSunset") as? Bool { s.lookAtSunset = v }
    if let v = d.object(forKey: "daylightBoost") as? Bool { s.daylightBoost = v }
    if let v = d.dictionary(forKey: "sourceColors") as? [String: String] { s.sourceColors.merge(v) { $1 } }
    hud = s
    head.reverseDirection = d.bool(forKey: "reverseDirection")
    head.predictTurns = d.object(forKey: "predictTurns") as? Bool ?? true
    if let v = d.object(forKey: "extraLeadMs") as? Double { head.extraLeadMs = v }
    head.trackPitch = d.object(forKey: "trackPitch") as? Bool ?? true
    if let src = HeadSource(rawValue: d.string(forKey: "headSource") ?? "") { head.source = src }

    head.currentBoatHeading = { [weak self] in self?.snapshot?.referenceHeading }
    glasses.onHeadSample = { [weak self] sample in self?.head.ingestGlasses(sample) }
    glasses.onGesture = { [weak self] g in self?.handle(g) }
  }

  func start() {
    guard loop == nil else { return }
    head.start()
    applyDataSource()
    loop?.cancel()
    loop = Task { [weak self] in
      while !Task.isCancelled {
        await self?.tick()
        try? await Task.sleep(for: .milliseconds(50))
      }
    }
  }

  func saveHeadSettings() {
    defaults.set(head.reverseDirection, forKey: "reverseDirection")
    defaults.set(head.predictTurns, forKey: "predictTurns")
    defaults.set(head.extraLeadMs, forKey: "extraLeadMs")
    defaults.set(head.trackPitch, forKey: "trackPitch")
    defaults.set(head.source.rawValue, forKey: "headSource")
  }

  private func save() {
    defaults.set(bridgeAddress, forKey: "bridgeAddress")
    defaults.set(useDemoData, forKey: "useDemoData")
    defaults.set(lensMode.rawValue, forKey: "lensMode")
    defaults.set(maxUpdatesPerSecond, forKey: "maxUpdatesPerSecond")
    defaults.set(pictureScale, forKey: "pictureScale")
    defaults.set(useFixedHeading, forKey: "useFixedHeading")
    defaults.set(fixedHeadingDeg, forKey: "fixedHeadingDeg")
    defaults.set(hud.fovDeg, forKey: "fovDeg")
    defaults.set(hud.cpaCautionNm, forKey: "cpaCautionNm")
    defaults.set(hud.cpaDangerNm, forKey: "cpaDangerNm")
    defaults.set(hud.markRangeNm, forKey: "markRangeNm")
    defaults.set(hud.showMarks, forKey: "showMarks")
    defaults.set(hud.dangerMarkAlarm, forKey: "dangerMarkAlarm")
    defaults.set(hud.dangerMarkNm, forKey: "dangerMarkNm")
    defaults.set(hud.dangerPassNm, forKey: "dangerPassNm")
    defaults.set(hud.eyeHeightM, forKey: "eyeHeightM")
    defaults.set(hud.horizonDeg, forKey: "horizonDeg")
    defaults.set(hud.showRoute, forKey: "showRoute")
    defaults.set(hud.animateRoute, forKey: "animateRoute")
    defaults.set(hud.showTracks, forKey: "showTracks")
    defaults.set(hud.trackRangeNm, forKey: "trackRangeNm")
    defaults.set(hud.targetTrails.rawValue, forKey: "targetTrails")
    defaults.set(hud.trailMinutes, forKey: "trailMinutes")
    defaults.set(Array(hud.hiddenSources), forKey: "hiddenSources")
    defaults.set(hud.sourceColors, forKey: "sourceColors")
    defaults.set(hud.lensLook.rawValue, forKey: "lensLook")
    defaults.set(hud.lookAtSunset, forKey: "lookAtSunset")
    defaults.set(hud.daylightBoost, forKey: "daylightBoost")
  }

  private func applyDataSource() {
    demoLoop?.cancel()
    demoLoop = nil
    if useDemoData {
      bridge.disconnect()
      demo.reset()
      demoLoop = Task { [weak self] in
        while !Task.isCancelled {
          guard let self else { return }
          // Run the demo at 10x so things happen while you watch.
          self.bridge.inject(self.demo.step(seconds: 5))
          try? await Task.sleep(for: .milliseconds(500))
        }
      }
    } else {
      bridge.connect(to: bridgeAddress)
    }
  }

  // MARK: Gestures

  func handle(_ g: GlassesGesture) {
    switch g {
    case .recenter:
      // A tap while an alarm is showing acknowledges it; otherwise it re-centres.
      if frame.alarmTitle != nil { acknowledgeAlarm() } else { head.recenter() }
    case .acknowledge:
      // Swipe down: silence an alarm; with none showing, clear the selected ships.
      if frame.alarmTitle != nil { acknowledgeAlarm() } else { clearSelection() }
    case .selectAhead: selectTargetAhead()
    case .nudgeLeft: head.nudge(-2)
    case .nudgeRight: head.nudge(2)
    }
  }

  /// Picks out the ship labelled nearest the middle of the lens, or lets it go if already picked.
  func selectTargetAhead() {
    guard let item = frame.items.filter({ $0.kind == .vessel && $0.key != nil })
      .min(by: { abs($0.x - 0.5) < abs($1.x - 0.5) }), let key = item.key else { return }
    if selectedTargets.contains(key) { selectedTargets.remove(key) } else { selectedTargets.insert(key) }
  }

  func clearSelection() { selectedTargets = [] }

  /// Adds each ship's position to its trail every 15 s (or after 50 m), keeping `trailMinutes`.
  private func recordTargetTrails(_ snap: BoatSnapshot?) {
    guard let snap, let lat = snap.own?.lat, let lon = snap.own?.lon else { return }
    if trailsFromDemo != useDemoData { targetTrails = [:]; trailsFromDemo = useDemoData }   // don't mix the two
    let now = Date().timeIntervalSince1970
    let keep = max(1, hud.trailMinutes) * 60
    var seen = Set<String>()
    for t in snap.targets ?? [] where t.isVessel {
      guard let p = HUDBuilder.targetPosition(t, ownLat: lat, ownLon: lon) else { continue }
      seen.insert(t.key)
      var pts = targetTrails[t.key] ?? []
      if pts.isEmpty, useDemoData, let sog = t.sog, let cog = t.cog, sog >= 0.5 {
        // Demo only: start with where the ship would have been, so trails show straight away.
        let a = cog * .pi / 180
        pts = stride(from: keep, to: 0, by: -15).map { s in
          let d = sog * s / 3600
          return TrackPoint(lat: p.lat - d * cos(a) / 60, lon: p.lon - d * sin(a) / (60 * cos(p.lat * .pi / 180)), t: now - s)
        }
      }
      if let last = pts.last {
        let (moved, _) = Geo.rangeBearing(fromLat: last.lat, fromLon: last.lon, toLat: p.lat, toLon: p.lon)
        if now - (last.t ?? 0) < 15 && moved < 0.027 { targetTrails[t.key] = pts; continue }
      }
      pts.append(TrackPoint(lat: p.lat, lon: p.lon, t: now))
      pts.removeAll { now - ($0.t ?? now) > keep }
      targetTrails[t.key] = pts
    }
    // Ships not heard for the whole trail time are forgotten.
    targetTrails = targetTrails.filter { seen.contains($0.key) || now - ($0.value.last?.t ?? 0) < keep }
  }

  /// Silences the current alarm for 2 minutes (it comes back if the situation persists).
  func acknowledgeAlarm() {
    guard let snap = snapshot else { return }
    let now = Date()
    for t in snap.targets ?? [] where HUDBuilder.severity(of: t, hud) != .normal {
      ackExpiry[t.key] = now.addingTimeInterval(120)
    }
    for m in HUDBuilder.markThreats(snap, hud) {
      ackExpiry[m.mark.key] = now.addingTimeInterval(120)
    }
    refreshAcknowledged()
  }

  private func refreshAcknowledged() {
    let now = Date()
    ackExpiry = ackExpiry.filter { $0.value > now }
    acknowledged = Set(ackExpiry.keys)
  }

  /// The look to draw now: the chosen one, or Day while the sun is up if it switches at sunset.
  /// Without a position it can't tell, so it keeps the last answer.
  @ObservationIgnored private var lastLook = LensLook.day
  func look(at snap: BoatSnapshot?) -> LensLook {
    guard hud.lensLook != .day, hud.lookAtSunset else { return hud.lensLook }
    if let lat = snap?.own?.lat, let lon = snap?.own?.lon {
      lastLook = Sun.isDown(lat: lat, lon: lon, at: Date()) ? hud.lensLook : .day
    }
    return lastLook
  }

  // MARK: Own track

  /// Starts from the bridge's recorded track (it keeps recording while the app is closed)
  /// and adds a point every 10 m or so between fetches.
  private func recordOwnTrack(_ snap: BoatSnapshot?, _ userData: UserData?) {
    let now = Date().timeIntervalSince1970
    if let seed = userData?.ownTrack, !seed.isEmpty {
      let key = "\(userData?.version ?? 0)-\(seed.count)-\(seed.last?.t ?? 0)"
      if key != ownTrackSeed {
        let seedEnd = seed.last?.t ?? now
        ownTrack = seed + ownTrack.filter { ($0.t ?? 0) > seedEnd }
        ownTrackSeed = key
      }
    }
    guard let lat = snap?.own?.lat, let lon = snap?.own?.lon else { return }
    if let last = ownTrack.last {
      let d = LensProjector.local(lat: lat, lon: lon, fromLat: last.lat, fromLon: last.lon)
      let nm = hypot(d.x, d.y)
      if nm > 1 { ownTrack = []; ownTrackSeed = "" }   // jumped (demo restart, new position fix)
      else if nm < 0.005 { return }
    }
    ownTrack.append(TrackPoint(lat: lat, lon: lon, t: now))
    if ownTrack.count > 3000 { ownTrack = stride(from: 0, to: ownTrack.count, by: 2).map { ownTrack[$0] } }
  }

  // MARK: Loop

  private func tick() async {
    refreshAcknowledged()
    let snap = snapshot
    // Predict ahead by the time a picture takes to reach the glasses (Text mode is quicker).
    head.predictionLead = glasses.isConnected ? glasses.lastSendMs / 1000 : 0
    let gaze = head.gaze(boatHeading: snap?.referenceHeading)
    let userData = useDemoData ? demo.userData : bridge.userData
    recordOwnTrack(snap, userData)
    recordTargetTrails(snap)
    // Looking up moves the horizon down the lens (and out of view); looking down brings near
    // water up. Rounded to half a degree so a still head doesn't trigger new pictures.
    var lensSettings = hud
    if head.trackPitch, let p = head.pitchDeg { lensSettings.horizonDeg += (p * 2).rounded() / 2 }
    var f = HUDBuilder.build(snapshot: snap, gaze: gaze, settings: lensSettings, acknowledged: acknowledged,
                             selected: selectedTargets, time: ProcessInfo.processInfo.systemUptime,
                             tracks: TrackInput(own: ownTrack, saved: userData?.tracks ?? [], targetTrails: targetTrails))
    if fixedHeadingActive, f.message == nil { f.headingText += " SET" }   // not from a compass
    f.look = look(at: snap)
    f.boost = hud.daylightBoost && f.look == .day
    // Glasses running low (and not charging), or getting hot: say so on the lens.
    if let heat = glasses.heatText, glasses.isConnected {
      f.glassesWarning = "GLASSES \(heat.uppercased())"
      f.glassesWarningUrgent = heat != "Warm"
    } else if let pct = glasses.batteryPercent, pct <= batteryWarnPercent, !glasses.isCharging, glasses.isConnected {
      f.glassesWarning = "GLASSES \(pct)%"
      f.glassesWarningUrgent = pct <= 10
    }
    frame = f

    let now = Date()
    if now.timeIntervalSince(lastPreviewAt) > 0.1 {
      preview = HUDImageRenderer.render(f, sourceColors: hud.sourceColors, scale: 1)
      lastPreviewAt = now
    }

    // Send to the glasses: changed (or 2 s heartbeat), within the rate limit, one at a time.
    let minInterval = 1.0 / max(0.5, maxUpdatesPerSecond)
    guard glasses.canSend, now.timeIntervalSince(lastSentAt) >= minInterval else { return }
    guard f != lastSentFrame || now.timeIntervalSince(lastSentAt) > 2 else { return }
    lastSentFrame = f
    lastSentAt = now
    // Draw this frame fresh for the glasses (the phone preview can be up to 0.1 s old), at the
    // chosen size: a smaller picture crosses Bluetooth faster, so the lens keeps up better.
    let image = lensMode == .picture
      ? HUDImageRenderer.render(f, sourceColors: hud.sourceColors, scale: CGFloat(pictureScale)) : nil
    let mode = lensMode
    Task { await self.glasses.send(frame: f, mode: mode, image: image) }
  }
}
