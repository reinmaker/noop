import SwiftUI
import Foundation
import StrandDesign
import StrandAnalytics
import WhoopStore

// MARK: - Shared sleep model
//
// The value types and the pure derivation pipeline behind the Sleep tab. Extracted out of
// `SleepView` so the SAME model can be built by another host (e.g. the Today tab's hosted sleep
// card) without a `SleepView` instance. Nothing here reads view state: `SleepModel.build(_:)` is a
// pure function of its `SleepModelInputs`. The Sleep-tab renderers still live on `SleepView` and read
// the fields below; only the DATA-BUILDING moved here. Behaviour is byte-identical to the previous
// `SleepView.buildModel()` — see that call site's history for the per-line rationale.

struct Stages {
    var awake: Double
    var light: Double
    var deep: Double
    var rem: Double
    /// All stages (includes awake) — total time-in-bed minutes.
    var total: Double { awake + light + deep + rem }
    /// Asleep time = total minus awake.
    var asleep: Double { light + deep + rem }
}

struct Night {
    let session: CachedSleepSession
    let stages: Stages
    /// The REAL per-segment timeline for on-device computed nights (nil for imported nights,
    /// whose export carries totals only — those keep the synthetic reconstruction below). (#77)
    var realSegments: [SleepInterval]? = nil
    /// The actual stored block(s) this merged Night was built from. `session` above is a SYNTHETIC
    /// merge for display; an edit must target a real row, so it resolves it from here by identity
    /// rather than re-scanning by wake time. (#318)
    var sourceBlocks: [CachedSleepSession] = []

    /// Per-epoch MOTION for the MAIN-night GROUP, laid fragment-by-fragment in the SAME order `intervals`
    /// lays the group's stage timeline (#407). Empty when no group fragment has a persisted `motionJSON`
    /// (older rows) — the Sleep tab then shows an honest empty state instead of a fabricated zero trace.
    /// This is read off the already-resolved group, NOT a re-resolution of the night.
    var motionEpochs: [Double] = []

    /// The LEARNED habitual midsleep (local time-of-day seconds) the owning view loaded for the user — the
    /// SAME value the engine threaded into the daily total — so `editTarget` resolves the SAME main block
    /// the hero and the analytics rollup did, for a shift/late sleeper too. nil = cold-start band. (#547)
    var habitualMidsleepSec: Int? = nil

    /// The real stored block a sleep-time edit writes against — the day's MAIN block, resolved by the
    /// SAME shared selector (`SleepView.mainNightSession` → `SleepStageTotals.mainNightIndex`) the hero,
    /// the naps card, and `AnalyticsEngine.analyzeDay` use, so all of them and the edit affordance agree
    /// (no re-derived overnight gate). Passes the same learned habitual the hero used, so the edit target
    /// matches the hero block even for a shift/late sleeper. Its `startTs` is a genuine detected key, so
    /// `applySleepEdit` matches. nil when there's no underlying block (a synthetic stub) — the edit
    /// affordance is then hidden. (#318, #518, #547)
    var editTarget: CachedSleepSession? {
        SleepView.mainNightSession(sourceBlocks, habitualMidsleepSec: habitualMidsleepSec)
    }

    /// The `startTs` of every block in the day's bridged MAIN-night GROUP (the winning block plus the
    /// fragments bridged into it, #561), so the naps card excludes ALL of them — only blocks OUTSIDE the
    /// group are naps. Without this the tab treated every block except the single winner as a nap and a
    /// biphasic night rendered as phantom naps. (#555)
    var mainGroupStarts: Set<Int> {
        Set(SleepView.mainNightGroup(sourceBlocks, habitualMidsleepSec: habitualMidsleepSec).map { $0.startTs })
    }

    /// Total time in bed in minutes (from reconstructed stages).
    var timeInBed: Double { stages.total }

    /// The wall-clock start of the night (for the Hypnogram's clock labels).
    var onsetDate: Date { Date(timeIntervalSince1970: TimeInterval(session.effectiveStartTs)) }

    /// Stage intervals laid end-to-end across the night, in seconds from start.
    /// On-device computed nights use their REAL timeline; imported nights are reconstructed
    /// from durations only (the export has no per-epoch timeline).
    var intervals: [SleepInterval] {
        if let real = realSegments, real.count >= 2 { return real }
        var t: TimeInterval = 0
        var out: [SleepInterval] = []
        func add(_ stage: SleepStage, _ minutes: Double) {
            guard minutes > 0 else { return }
            let secs = minutes * 60
            out.append(SleepInterval(stage: stage, start: t, end: t + secs))
            t += secs
        }
        // A plausible architecture: deep early, REM later, awake last.
        add(.light, stages.light * 0.4)
        add(.deep, stages.deep)
        add(.light, stages.light * 0.3)
        add(.rem, stages.rem)
        add(.light, stages.light * 0.3)
        add(.awake, stages.awake)
        return out
    }

    var onsetText: String { Night.timeFmt.string(from: Date(timeIntervalSince1970: TimeInterval(session.effectiveStartTs))) }
    var wakeText: String { Night.timeFmt.string(from: Date(timeIntervalSince1970: TimeInterval(session.endTs))) }
    var dateLabel: String { Night.dateFmt.string(from: Date(timeIntervalSince1970: TimeInterval(session.effectiveStartTs))) }

    /// Date label that becomes a span when the night crosses midnight (onset on a different
    /// calendar day from wake) — e.g. "Fri 13 → Sat 14 Jun" — otherwise a single date. Lets an
    /// aggregated day that started the previous evening read honestly. (#170)
    var spanLabel: String {
        let onsetDay = Date(timeIntervalSince1970: TimeInterval(session.effectiveStartTs))
        let wakeDay  = Date(timeIntervalSince1970: TimeInterval(session.endTs))
        let cal = Calendar.current
        // A night that BEGINS after midnight has onset and wake on one calendar date, and naming it
        // by that date makes it repeat the date the row above already leads with: the carousel is
        // keyed by wake day, so the night before it woke on this same date. Name it by the evening it
        // belongs to instead, its wake day minus one, which is what the cross-midnight branch below
        // already leads with and what Android prints (#2199).
        //
        // `byAdding:` rather than subtracting 86_400 seconds: a DST day is 23 or 25 hours long and
        // the arithmetic form lands on the wrong calendar date.
        if cal.isDate(onsetDay, inSameDayAs: wakeDay) {
            let nightDay = cal.date(byAdding: .day, value: -1, to: wakeDay) ?? wakeDay
            return Night.dateFmt.string(from: nightDay)
        }
        return "\(Night.spanFmt.string(from: onsetDay)) → \(Night.dateFmt.string(from: wakeDay))"
    }

    /// A unix-second timestamp as a device-locale clock string ("11:42 PM" / "23:42"). Shared so the nap
    /// rows format their windows identically to the Asleep/Woke row. (#508)
    static func clockString(_ ts: Int) -> String {
        timeFmt.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
    }

    // Clock for the Asleep/Woke row — the times people read at a glance. The "jmm" skeleton
    // follows the device's 12-/24-hour setting ("11:42 PM" or "23:42") instead of forcing one
    // on everyone, matching the HR-tooltip / workout times (#337).
    /// #1821: routed through `AppClock` so the Clock format setting reaches every night time on screen -
    /// this is the formatter behind the sleep card's ASLEEP/WOKE values in the report. It used the `jmm`
    /// template, whose `j` resolves the hour from the locale, which is how a reader's explicit 12-hour
    /// choice was being discarded. `AppClock` caches per resolved template, so this is no more expensive
    /// than the `static let` it replaces and it responds when the setting changes.
    private static var timeFmt: DateFormatter { AppClock.hourMinuteFormatter() }
    private static let dateFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "EEE d MMM"; return f
    }()
    /// Onset side of a cross-midnight span — no month (the wake side carries it): "Fri 13".
    private static let spanFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "EEE d"; return f
    }()
}

/// Memoized result of every expensive SleepView derivation. Built once per data change in
/// `SleepModel.build(_:)` and read by the subviews, so full passes over the day rows / sleep sessions
/// and the Night.intervals reconstruction no longer run on every render.
struct SleepModel {
    /// (latest, latestDay, typical mean, full history) per metric — mirrors SleepView's per-tile series.
    /// `latestDay` is the yyyy-MM-dd the `latest` value was carried from (nil when there is no latest
    /// value, or when the latest value IS today's). #1946: a carried prior-day value is stamped with its
    /// day so it is not passed off as tonight's read.
    typealias Metric = (latest: Double?, latestDay: String?, typical: Double?, series: [Double])

    /// #1946: the caption for a metric tile whose `latest` value was carried from a prior day.
    /// Returns nil when the value is NOT carried (today's own, or no value) so the caller falls through
    /// to the normal "vs typical" caption. When carried, returns "Carried · <date>" so a prior night's
    /// number is never passed off as tonight's read. Pure + unit-testable. Mirror EXACTLY in Kotlin.
    static func carriedMetricCaption(latestDay: String?, latest: Double?) -> String? {
        guard let latestDay, latest != nil else { return nil }
        return String(localized: "Carried · \(Self.shortDayLabel(latestDay))")
    }

    /// "12 Jul" for a "yyyy-MM-dd" key — the SAME format `TodayView.carriedCaption` uses for the
    /// recovery carry stamp, so a carried Rest on Today and a carried metric on Sleep read identically.
    static func shortDayLabel(_ key: String) -> String {
        guard let date = dayKeyParser.date(from: key) else { return key }
        return Self.shortDayFormatter.string(from: date)
    }

    private static let dayKeyParser: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    private static let shortDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = AppLanguage.activeLocale
        f.setLocalizedDateFormatFromTemplate("dMMM")
        return f
    }()

    let night: Night
    /// Stage intervals for the hypnogram — computed once (Night.intervals is a computed
    /// property; it was previously re-derived on each access during render).
    let intervals: [SleepInterval]
    /// True when `intervals` are the stager's persisted per-epoch segments (on-device
    /// APPROXIMATE staging), not the synthesized architecture.
    let isPersistedHypnogram: Bool
    /// True when `night` is the stage-less STUB for a newest day that failed to merge (#940: e.g.
    /// an impossible hand-edit staged all-awake). The hero then renders the honest no-stage-data
    /// header for it, exactly as the navigated ◀/▶ stub path does, while the tiles / ledger /
    /// trends (all full-history) stay up. It must NEVER blank the whole tab: every older night is
    /// still in the DB and the edit/delete affordance must stay reachable to fix the bad night.
    let isStubNight: Bool

    let performance: Metric
    /// Each day's sleep performance, the figure `performance` is drawn from (`performanceByDay`), so the
    /// Rest hero can read a navigated night's own score.
    let performanceByDay: [String: Double]
    let efficiency: Metric
    let consistency: Metric
    let hoursVsNeeded: Metric
    /// What each night's need is made of, by the day it ends on, for the nights measured against the
    /// Sleep Planner's need (`nightNeeds`), so a breakdown beside Hours vs Needed adds up to its need.
    let nightNeeds: [String: NightNeed]
    let restorative: Metric
    let respiratory: Metric
    let sleepDebt: Metric

    let typicalTotalMin: Double?
    let typicalDeepMin: Double?
    let typicalRemMin: Double?
    let typicalLightMin: Double?

    let trendPoints: [TrendPoint]

    /// Recency-weighted sleep-debt estimate across the latest 14 usable nights, with
    /// raw per-night deltas for context. Computed once per data change.
    let sleepDebtLedger: SleepDebtLedger
}

/// Explicit inputs for `SleepModel.build(_:)` — a snapshot of the repository state the builder reads.
/// The Sleep tab fills these from its `Repository` + loaded session/motion state; another host can
/// supply the same fields to get a byte-identical model.
struct SleepModelInputs {
    /// The cached per-day metric rows, each day's Strain as the Strain ring shows it
    /// (`Repository.strainDays`), which a night's need reads (`SleepModel.nightNeed`).
    let days: [DailyMetric]
    /// One-per-night sessions (`Repository.sleeps`) — the `navSessions` fallback and the
    /// consistency bedtime-spread series read this directly.
    let sleeps: [CachedSleepSession]
    /// Every un-deduplicated sleep block (`SleepView.allSessions`); empty until the fuller list loads,
    /// in which case the builder falls back to `sleeps` exactly as `navSessions` did.
    let allSessions: [CachedSleepSession]
    /// Per-day imported WHOOP figures (`Repository.importedSleep`) — export-verbatim tile values.
    let importedSleep: [String: ImportedSleepFigures]
    /// The learned habitual midsleep (local seconds) the engine threaded into the daily totals.
    let habitualMidsleepSec: Int?
    /// Per-epoch motion keyed by detected block start (`SleepView.motionByStart`).
    let motionByStart: [Int: [Double]]
    /// The stored `sleep_performance` series by day, read exactly as Home's Rest reads it
    /// (`Repository.exploreSeries`). Wins per day over the figures computed here, so the Sleep screen
    /// states the score Home shows. Empty for a host that does not load it, which keeps its numbers as before.
    var storedPerformance: [String: Double] = [:]
}

/// What one night's sleep need is made of, in minutes, as the Sleep Planner adds it up
/// (`SleepModel.nightNeed`).
struct NightNeed: Equatable {
    /// The healthy minimum: 7:30, or the usual night for a long sleeper (`SleepModel.sleepNeedMin`).
    let baselineMin: Double
    /// What the previous day's Strain adds.
    let strainMin: Double
    /// The sleep debt carried into the night.
    let debtMin: Double

    var needMin: Double { baselineMin + strainMin + debtMin }
}

// MARK: - Pure derivation pipeline
//
// Every static below is the pure form of a computed that previously lived on `SleepView` and read
// `self`/`repo`. They now take their inputs explicitly, so `build(_:)` and the Sleep-tab renderer/nav
// wrappers on `SleepView` share ONE source of truth for the math (no duplication). The stage-decode
// seams (`SleepView.decodeStages` / `decodeSegments` / `decodedAsleepMinutes`) and the shared
// main-night selectors (`SleepView.mainNightGroup`, `napSleepMinutes`, `stubDaySession`) stay on
// `SleepView` because they are reused by other screens/tests; these statics call them.
extension SleepModel {

    /// The browsable DAY list: every block grouped by the calendar day it ENDS on (matching the
    /// dashboard's per-night merge), newest day first, blocks within a day oldest→newest. Each day
    /// is ONE ◀/▶ stop. Mirrors the former `SleepView.navDays`. (#170)
    static func navDays(navSessions: [CachedSleepSession]) -> [[CachedSleepSession]] {
        let cal = Calendar.current
        func endDay(_ s: CachedSleepSession) -> Date {
            cal.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(s.endTs)))
        }
        let groups = Dictionary(grouping: navSessions, by: endDay)
        return groups.keys.sorted(by: >).map { key in
            (groups[key] ?? []).sorted { $0.effectiveStartTs < $1.effectiveStartTs }
        }
    }

    /// The night's DISPLAYED onset (bedtime): the first fragment that is NOT a spurious leading
    /// pre-onset awake stub, falling back to the earliest onset when the whole group is stub-like.
    /// Mirrors the former `SleepView.nightOnsetTs`. (#736, #259)
    static func nightOnsetTs(_ group: [CachedSleepSession]) -> Int {
        guard let first = group.first else { return 0 }
        let refAsleepMin = group.map {
            SleepView.decodedAsleepMinutes($0.stagesJSON, effectiveStartTs: $0.effectiveStartTs)
        }.max() ?? 0
        for frag in group {
            if !isPreOnsetAwakeStub(frag, refAsleepMin: refAsleepMin) { return frag.effectiveStartTs }
        }
        return first.effectiveStartTs
    }

    /// Fragment-level spurious-stub test, decoding the fragment's span + asleep minutes and delegating
    /// to the shared pure rule on `SleepView`. Mirrors the former `SleepView.isPreOnsetAwakeStub(_:)`. (#736)
    static func isPreOnsetAwakeStub(_ frag: CachedSleepSession, refAsleepMin: Double = 0) -> Bool {
        let spanMin = Double(frag.endTs - frag.effectiveStartTs) / 60.0
        let asleepMin = SleepView.decodedAsleepMinutes(frag.stagesJSON,
                                                       effectiveStartTs: frag.effectiveStartTs)
        return SleepView.isPreOnsetAwakeStub(spanMin: spanMin, asleepMin: asleepMin, refAsleepMin: refAsleepMin)
    }

    /// Build the hero `Night` for a day around its MAIN-night GROUP, bridged the way
    /// `AnalyticsEngine.analyzeDay` bridges it. Mirrors the former `SleepView.mergeDay`. Returns nil
    /// if the group decodes to no usable stages. (#170, #318, #518, #555, #561, #736, #364, #407)
    static func mergeDay(_ sessions: [CachedSleepSession],
                         habitualMidsleepSec: Int?,
                         motionByStart: [Int: [Double]]) -> Night? {
        let fullGroup = SleepView.mainNightGroup(sessions, habitualMidsleepSec: habitualMidsleepSec)
        guard let last = fullGroup.last else { return nil }
        let onset = nightOnsetTs(fullGroup), wake = last.endTs
        let group = fullGroup.drop { $0.effectiveStartTs < onset }
        var stages = Stages(awake: 0, light: 0, deep: 0, rem: 0)
        var segs: [SleepInterval] = []
        var motion: [Double] = []
        for frag in group {
            if let seg = SleepView.decodeSegments(frag.stagesJSON, sessionStart: frag.effectiveStartTs), seg.stages.total > 0 {
                stages.awake += seg.stages.awake; stages.light += seg.stages.light
                stages.deep  += seg.stages.deep;  stages.rem   += seg.stages.rem
                let shift = TimeInterval(frag.effectiveStartTs - onset)
                for iv in seg.intervals {
                    segs.append(SleepInterval(stage: iv.stage, start: iv.start + shift, end: iv.end + shift))
                }
            } else if let st = SleepView.decodeStages(frag.stagesJSON), st.total > 0 {
                stages.awake += st.awake; stages.light += st.light
                stages.deep  += st.deep;  stages.rem   += st.rem
            }
            if let m = motionByStart[frag.startTs] { motion.append(contentsOf: m) }
        }
        let orderedFrags = Array(group)
        for (prev, next) in zip(orderedFrags, orderedFrags.dropFirst()) {
            let gapStart = prev.endTs, gapEnd = next.effectiveStartTs
            guard gapEnd > gapStart else { continue }
            segs.append(SleepInterval(stage: .awake,
                                      start: TimeInterval(gapStart - onset),
                                      end: TimeInterval(gapEnd - onset)))
        }
        guard stages.asleep > 0 else { return nil }
        let eff = stages.total > 0 ? stages.asleep / stages.total : nil
        let synth = CachedSleepSession(startTs: onset, endTs: wake, efficiency: eff,
                                       restingHr: nil, avgHrv: nil, stagesJSON: nil)
        let realSegs = segs.count >= 2 ? segs.sorted { $0.start < $1.start } : nil
        return Night(session: synth, stages: stages, realSegments: realSegs, sourceBlocks: sessions,
                     motionEpochs: motion, habitualMidsleepSec: habitualMidsleepSec)
    }

    /// The merged Night for the DAY `offset` stops back from the most recent (0 = last night).
    /// Mirrors the former `SleepView.decodedNight(at:)`. (#160, #170)
    static func decodedNight(at offset: Int, navDays: [[CachedSleepSession]],
                             habitualMidsleepSec: Int?, motionByStart: [Int: [Double]]) -> Night? {
        guard offset >= 0, offset < navDays.count else { return nil }
        return mergeDay(navDays[offset], habitualMidsleepSec: habitualMidsleepSec, motionByStart: motionByStart)
    }

    /// Per-local-wake-day nap credit, derived from the same day grouping and main-night selector the
    /// hero/naps card use. Mirrors the former `SleepView.napSleepMinutesByDay`.
    static func napSleepMinutesByDay(navDays: [[CachedSleepSession]], habitualMidsleepSec: Int?) -> [String: Double] {
        var result: [String: Double] = [:]
        for blocks in navDays {
            guard let endTs = blocks.first?.endTs else { continue }
            let day = Repository.localDayKey(Date(timeIntervalSince1970: TimeInterval(endTs)))
            result[day] = SleepView.napSleepMinutes(blocks, habitualMidsleepSec: habitualMidsleepSec)
        }
        return result
    }

    // MARK: Typical / need

    static func mean(_ vals: [Double]) -> Double? {
        guard !vals.isEmpty else { return nil }
        return vals.reduce(0, +) / Double(vals.count)
    }

    /// Mean total sleep duration (minutes) across nights with data — the "typical".
    static func typicalTotalMin<Days: Sequence>(days: Days) -> Double? where Days.Element == DailyMetric {
        mean(days.compactMap { $0.totalSleepMin }.filter { $0 > 0 })
    }

    /// Mean of a per-stage minutes column across days with data.
    static func typicalStageMin(days: [DailyMetric], _ key: KeyPath<DailyMetric, Double?>) -> Double? {
        mean(days.compactMap { $0[keyPath: key] }.filter { $0 > 0 })
    }

    /// The personal sleep need (minutes): mean asleep, but never below a 7.5h floor so
    /// debt/performance read sensibly even for a chronically short sleeper.
    static func sleepNeedMin<Days: Sequence>(days: Days) -> Double where Days.Element == DailyMetric {
        Swift.max(450, typicalTotalMin(days: days) ?? 450)   // 450 min = 7.5h
    }

    /// The NORMATIVE per-user sleep need (minutes) the DEBT surfaces measure against — the
    /// population-anchored, age-floored, upper-quartile `personalizedNeedHours`, the SAME estimator
    /// Rest/Intelligence score against. Deliberately NOT the descriptive `sleepNeedMin` (mean total
    /// sleep): the mean drifts DOWN toward a chronic under-sleeper's own deficit and quietly erases
    /// their debt, whereas the upper-quartile floored at the ~8 h adult target only adjusts UP for
    /// genuine long sleepers. Age isn't plumbed to this screen (age: nil → adult target); wiring it
    /// would only raise it for under-18s. One need across every debt surface, agreeing with the engine.
    /// (#242; need-unification from #464 by @vishk23. The descriptive `sleepNeedMin` still drives the
    /// non-debt "hours vs needed" performance tile.) Yoop's scores replace this ledger with WHOOP's own
    /// debt (`WhoopSleepDebt`), which measures each night against its own need instead.
    static func debtNeedMin<Days: Sequence>(days: Days) -> Double where Days.Element == DailyMetric {
        AnalyticsEngine.Rest.personalizedNeedHours(
            nightlyHours: days.compactMap { $0.totalSleepMin.map { $0 / 60.0 } },
            age: nil) * 60.0
    }

    // MARK: Per-tile series (latest, typical mean, sparkline history)

    /// Build a metric from a per-day transform, keeping only finite values.
    ///
    /// `latest` is STALENESS-BOUNDED (`Baselines.vitalCarryDays`): it is the newest value only while
    /// that value's own day is recent enough to still be presented as this night's reading, and nil
    /// otherwise. Without the bound `series.last` reached back arbitrarily far — a respiratory rate
    /// last written by a WHOOP CSV import on 30 Jul kept rendering as "Respiratory 15.6" in the Night
    /// detail card two weeks later, with no date anywhere beside it, and was read (by the project's own
    /// investigation) as a current measurement. `typical` and `series` are deliberately UNBOUNDED: they
    /// are explicitly historical — the trend line and the "vs typical" mean are supposed to span the
    /// whole history, and it is only the headline number that claims to be current.
    static func metric(days: [DailyMetric], now: Date = Date(),
                       _ transform: (DailyMetric) -> Double?) -> Metric {
        let points = days.compactMap { d -> (day: String, value: Double)? in
            guard let v = transform(d), v.isFinite else { return nil }
            return (d.day, v)
        }
        let series = points.map(\.value)
        // `BodyVitalSigns.logicalDayKey` rather than `Repository.logicalDayKey`: same 04:00 boundary,
        // but self-contained, so this stays pure and independent of the @MainActor Repository.
        let fresh = Baselines.freshestCarried(points, todayKey: BodyVitalSigns.logicalDayKey(now))
        // #1946: track the day the carried value came from so the tile can stamp it. nil when there is
        // no carried value, or when the carried value IS today's own (no stamp needed for today's read).
        let todayKey = BodyVitalSigns.logicalDayKey(now)
        let latestDay = (fresh != nil && fresh!.day != todayKey) ? fresh!.day : nil
        return (fresh?.value, latestDay, mean(series), series)
    }

    /// Sleep performance %, one value per day from `performanceByDay`. (#614 follow-up)
    static func performanceSeries(days: [DailyMetric], importedSleep: [String: ImportedSleepFigures],
                                  sleeps: [CachedSleepSession] = [], stored: [String: Double] = [:]) -> Metric {
        let byDay = performanceByDay(days: days, importedSleep: importedSleep, sleeps: sleeps, stored: stored)
        return metric(days: days) { byDay[$0.day] }
    }

    /// Each day's sleep performance %, keyed by day: the stored `sleep_performance` score when `stored`
    /// has the day (the number Home's Rest shows: the engine's score, an imported WHOOP figure winning);
    /// else the imported WHOOP figure when the export carried one; else computed here, WHOOP's formula
    /// (`WhoopScores`, against the night's own need, `nightNeeds`) when that experiment is on and the REAL
    /// resolved Rest composite otherwise.
    static func performanceByDay(days: [DailyMetric], importedSleep: [String: ImportedSleepFigures],
                                 sleeps: [CachedSleepSession] = [],
                                 stored: [String: Double] = [:]) -> [String: Double] {
        let imported = importedSleep
        // Yoop: WHOOP's Sleep Performance (hours vs needed, consistency, efficiency; `WhoopScores`).
        let whoop = PuffinExperiment.whoopScoresEnabled
        let consistency = whoop ? consistencyByWakeDay(sleeps) : [:]
        // Only the nights scored here need one: no stored score and no imported figure.
        let needMin = whoop
            ? nightNeeds(days: days, importedSleep: imported,
                         only: Set(days.filter { stored[$0.day] == nil && imported[$0.day]?.performancePct == nil }
                             .map(\.day))).needMin
            : [:]
        var out: [String: Double] = [:]
        for d in days {
            let value: Double?
            if let s = stored[d.day] {
                value = s                                                  // the score Home shows
            } else if let p = imported[d.day]?.performancePct {
                value = p                                                  // export-verbatim
            } else if whoop {
                value = needMin[d.day].flatMap {
                    WhoopScores.sleepPerformance(daily: d, needMin: $0, consistency: consistency[d.day])
                }
            } else {
                value = AnalyticsEngine.Rest.composite(daily: d)           // real resolved Rest composite
            }
            if let value, value.isFinite { out[d.day] = value }
        }
        return out
    }

    // MARK: One night's sleep performance (the Rest hero)

    /// The day keys a night's sleep performance is looked up under, in order: the local calendar day it
    /// ended on (how the engine and the WHOOP import file a night), then the logical day of the wake time
    /// (rolls at 04:00, the day Home's Today resolves to), which differs only for a wake before 04:00. The
    /// logical day is left out when a night of its own is banked under it (`totalSleepMin` in `days`), so
    /// a night that ended before 04:00 never borrows the score of the night before it.
    static func nightDayKeys(wakeTs: Int, days: [DailyMetric]) -> [String] {
        let wake = Date(timeIntervalSince1970: TimeInterval(wakeTs))
        let local = Repository.localDayKey(wake)
        // `BodyVitalSigns.logicalDayKey`: the same 04:00 boundary as `Repository.logicalDayKey`, without
        // the @MainActor Repository, so this stays pure.
        let logical = BodyVitalSigns.logicalDayKey(wake)
        guard logical != local,
              !days.contains(where: { $0.day == logical && $0.totalSleepMin != nil }) else { return [local] }
        return [local, logical]
    }

    /// One night's sleep performance, resolved so the Sleep screen states the number Home's Rest shows
    /// for that night: the stored `sleep_performance` series Home reads (`stored`) under the night's day
    /// keys, and only when it has none of them this screen's own figure (`byDay`, `performanceByDay`).
    /// Nil when neither has the night.
    static func nightPerformance(wakeTs: Int, stored: [String: Double], byDay: [String: Double],
                                 days: [DailyMetric]) -> Double? {
        let keys = nightDayKeys(wakeTs: wakeTs, days: days)
        for key in keys { if let v = stored[key] { return v } }
        for key in keys { if let v = byDay[key] { return v } }
        return nil
    }

    static func efficiencySeries(days: [DailyMetric]) -> Metric {
        metric(days: days) { d in
            guard let e = d.efficiency else { return nil }
            return e <= 1.0 ? e * 100 : e
        }
    }

    /// Consistency: prefer the imported sleep_consistency series when it covers the latest night;
    /// else the APPROXIMATE rolling bedtime-spread score.
    static func consistencySeries(days: [DailyMetric], sleeps: [CachedSleepSession],
                                  importedSleep: [String: ImportedSleepFigures]) -> Metric {
        let imported = importedSleep
        if let lastDay = days.last?.day, imported[lastDay]?.consistencyPct != nil {
            let series = days.compactMap { imported[$0.day]?.consistencyPct }
            return (series.last, nil, mean(series), series)
        }
        let scores = consistencyScores(nightWindows(sleeps)).map(\.score)
        guard !scores.isEmpty else { return (nil, nil, nil, []) }
        return (scores.last, nil, mean(scores), scores)
    }

    /// WHOOP-style consistency for each night from the second on, with the night's end: fitted to WHOOP's
    /// own nightly figures (RMSE about 6 points). Each night's bedtime and wake time against each of the
    /// three nights before it; a pair scores 1 - ((|bedtime shift| + |wake shift|) / 700 min)^0.75,
    /// floored at 0, and the night's score is the mean.
    static func consistencyScores(_ nights: [(start: Int, end: Int)]) -> [(end: Int, score: Double)] {
        let cal = Calendar.current
        func clock(_ ts: Int) -> Double {
            let comps = cal.dateComponents([.hour, .minute], from: Date(timeIntervalSince1970: TimeInterval(ts)))
            let m = Double((comps.hour ?? 0) * 60 + (comps.minute ?? 0))
            return m < 12 * 60 ? m + 24 * 60 : m   // minutes on a noon-to-noon clock
        }
        let windows = nights.map { w -> (bed: Double, wake: Double) in
            let bed = clock(w.start)
            return (bed, bed + Double(w.end - w.start) / 60)
        }
        guard windows.count >= 2 else { return [] }
        var out: [(end: Int, score: Double)] = []
        for i in 1..<windows.count {
            let previous = windows[Swift.max(0, i - 3)..<i]
            let pairScores = previous.map { p -> Double in
                let shift = abs(windows[i].bed - p.bed) + abs(windows[i].wake - p.wake)
                return Swift.max(0, 1 - pow(shift / 700, 0.75))
            }
            out.append((nights[i].end, pairScores.reduce(0, +) / Double(pairScores.count) * 100))
        }
        return out
    }

    /// WHOOP-style consistency keyed by the day each night ends on.
    static func consistencyByWakeDay(_ sleeps: [CachedSleepSession]) -> [String: Double] {
        var out: [String: Double] = [:]
        for night in consistencyScores(nightWindows(sleeps)) {
            out[BodyVitalSigns.logicalDayKey(Date(timeIntervalSince1970: TimeInterval(night.end)))] = night.score
        }
        return out
    }

    /// One sleep window per night, oldest first, timed the way WHOOP times it: from falling asleep to
    /// waking. Records less than two hours apart are one night; its main sleep is the bridged main-night
    /// group the Sleep page shows (`SleepStageTotals.mainNightGroupIndices`: a night stored as several
    /// records, split by a short wake, is one night), from its first to its last minute asleep, so time
    /// lying awake before falling asleep or after waking does not count (WHOOP put 7 Oct at 3:33 to 9:44
    /// where the records ran 23:52 to 10:27). The longest record alone made a night split by a wake read
    /// as ending at the first record's end (19 Oct 2026: 01:57 to 06:26 on Home and in the consistency
    /// bars, against 8:40 in bed on the Sleep page). Windows under three hours (naps) are left out. `last`
    /// limits the work to the most recent nights.
    static func nightWindows(_ sleeps: [CachedSleepSession], last: Int? = nil) -> [(start: Int, end: Int)] {
        var groups: [[CachedSleepSession]] = []
        var groupEnd = Int.min
        for s in sleeps.sorted(by: { $0.effectiveStartTs < $1.effectiveStartTs }) {
            if !groups.isEmpty, s.effectiveStartTs - groupEnd < 2 * 3600 {
                groups[groups.count - 1].append(s)
                groupEnd = Swift.max(groupEnd, s.endTs)
            } else {
                groups.append([s])
                groupEnd = s.endTs
            }
        }
        // Over-fetch a little: a recent group can turn out to be a nap and drop out.
        let recent = last.map { Array(groups.suffix($0 + 3)) } ?? groups
        let nights = recent.compactMap { group -> (start: Int, end: Int)? in
            let blocks = group.map { SleepStageTotals.NightBlock(start: $0.effectiveStartTs, end: $0.endTs) }
            let night = SleepStageTotals.mainNightGroupIndices(blocks, offsetSec: SleepView.tzOffsetSec)
                .map { $0.map { group[$0] } } ?? group
            let windows = night.map(asleepWindow)
            guard let start = windows.map(\.start).min(), let end = windows.map(\.end).max(),
                  end - start >= 3 * 3600 else { return nil }
            return (start, end)
        }
        return last.map { Array(nights.suffix($0)) } ?? nights
    }

    /// The window of the night that ended on `wakeDay` (a logical `yyyy-MM-dd` key), as `nightWindows` times it,
    /// nil with none. Reads only the records near that day.
    static func nightWindow(_ sleeps: [CachedSleepSession], wakeDay: String) -> (start: Int, end: Int)? {
        func key(_ ts: Int) -> String { BodyVitalSigns.logicalDayKey(Date(timeIntervalSince1970: TimeInterval(ts))) }
        let ends = sleeps.filter { key($0.endTs) == wakeDay }.map(\.endTs)
        guard let first = ends.min(), let last = ends.max() else { return nil }
        // A night split by a wake has an earlier record, which can end before the logical day turns.
        let near = sleeps.filter { $0.endTs >= first - 12 * 3600 && $0.endTs <= last }
        return nightWindows(near).last { key($0.end) == wakeDay }
    }

    /// A record's first to last minute asleep, from its stage data; its own bounds when it has none.
    static func asleepWindow(_ s: CachedSleepSession) -> (start: Int, end: Int) {
        let asleep = SleepView.decodeSegments(s.stagesJSON, sessionStart: s.effectiveStartTs)?
            .intervals.filter { $0.stage != .awake } ?? []
        guard let first = asleep.map(\.start).min(), let lastEnd = asleep.map(\.end).max() else {
            return (s.effectiveStartTs, s.endTs)
        }
        return (s.effectiveStartTs + Int(first), s.effectiveStartTs + Int(lastEnd))
    }

    /// Hours vs needed % = asleep / the night's need (`nightNeeds`): the imported sleep_need_min wins per
    /// day; else, with Yoop's scores on, the need the Sleep Planner set for the night; else the
    /// APPROXIMATE personal-mean need.
    static func hoursVsNeededSeries(days: [DailyMetric], importedSleep: [String: ImportedSleepFigures]) -> Metric {
        hoursVsNeededSeries(days: days, needMin: nightNeeds(days: days, importedSleep: importedSleep).needMin)
    }

    /// Hours vs needed % against `needMin`, each night's need by the day it ends on.
    static func hoursVsNeededSeries(days: [DailyMetric], needMin: [String: Double]) -> Metric {
        metric(days: days) { d in
            guard let asleep = d.totalSleepMin, asleep > 0, let need = needMin[d.day], need > 0 else { return nil }
            return asleep / need * 100
        }
    }

    // MARK: One night's sleep need

    /// Minutes of need each point of the previous day's Strain above `needStrainFloor` adds, on the NOOP
    /// ledger's path; with Yoop's scores on the need uses `WhoopSleepDebt.needMinPerStrainPoint`.
    static let needMinPerStrainPoint = 7.3
    /// The Strain, on WHOOP's 0-21 axis, above which a day adds to the next night's need.
    static let needStrainFloor = 10.0

    /// The sleep the night ending on `wakeDay` needs: the one figure the Sleep Planner sets for it that
    /// evening and Hours vs Needed and Sleep Performance measure it against the next morning. The healthy
    /// minimum (`sleepNeedMin`) + 7.3 min for each point of the previous day's Strain above 10 + the sleep
    /// debt carried into the night. With Yoop's scores on that debt is WHOOP's (`WhoopSleepDebt`: half of
    /// the last night's shortfall against that night's own need); otherwise it is the NOOP ledger's
    /// (`sleepDebtSeries`, latest). It reads only the days before `wakeDay`, so the night's own sleep,
    /// banked by morning, cannot move it. `days` carry each day's Strain as the Strain ring shows it
    /// (`Repository.strainDays`, effort ratings included).
    static func nightNeed(wakeDay: String, days: [DailyMetric],
                          importedSleep: [String: ImportedSleepFigures]) -> NightNeed {
        if PuffinExperiment.whoopScoresEnabled {
            return WhoopSleepDebt.need(endingOn: wakeDay, days: days, importedSleep: importedSleep)
        }
        return nightNeed(wakeDay: wakeDay, prior: days.filter { $0.day < wakeDay }.sorted { $0.day < $1.day }[...],
                         importedSleep: importedSleep)
    }

    /// `nightNeed` over `prior`, the days before the wake day, oldest first, with the NOOP ledger's debt
    /// (Yoop's scores off). The debt is the latest value of `sleepDebtSeries(days: prior)`, which depends
    /// only on the last 14 nights with sleep (its window) and the need of the whole history, so it is
    /// worked out over that tail alone: a long history costs one pass for the need, not one ledger per night.
    private static func nightNeed(wakeDay: String, prior: ArraySlice<DailyMetric>,
                                  importedSleep: [String: ImportedSleepFigures]) -> NightNeed {
        let previousDay = WeeklyDigestEngine.addDays(wakeDay, -1)
        var strain = 0.0
        for d in prior.reversed() {
            if d.day == previousDay { strain = d.strain.map { UnitFormatter.effortValue($0, scale: .whoop) } ?? 0 }
            if d.day <= previousDay { break }
        }
        var tailStart = prior.endIndex
        var withSleep = 0
        while tailStart > prior.startIndex, withSleep < SleepDebt.defaultWindowNights {
            tailStart -= 1
            if (prior[tailStart].totalSleepMin ?? 0) > 0 { withSleep += 1 }
        }
        let debt = sleepDebtSeries(days: Array(prior[tailStart...]), importedSleep: importedSleep,
                                   napSleepMinByDay: [:], needMin: debtNeedMin(days: prior)).latest ?? 0
        return NightNeed(baselineMin: sleepNeedMin(days: prior),
                         strainMin: needMinPerStrainPoint * Swift.max(0, strain - needStrainFloor),
                         debtMin: Swift.max(0, debt))
    }

    /// The need each night with sleep in `days` is measured against, by the day it ends on: WHOOP's own
    /// (`sleep_need_min`) for an imported night; with Yoop's scores on (`WhoopScores`), the Sleep Planner's
    /// need for it (`nightNeed`, the nights of `WhoopSleepDebt` resolved as one chain), whose parts
    /// `planned` keeps; else the personal-mean `sleepNeedMin`, as before. `only`, when given, limits the
    /// result to those nights, though a night's need always reads the whole history before it.
    static func nightNeeds(days: [DailyMetric], importedSleep: [String: ImportedSleepFigures],
                           only: Set<String>? = nil) -> (needMin: [String: Double], planned: [String: NightNeed]) {
        var needMin: [String: Double] = [:]
        var planned: [String: NightNeed] = [:]
        if PuffinExperiment.whoopScoresEnabled {
            for night in WhoopSleepDebt.nights(days: days, importedSleep: importedSleep)
            where only.map({ $0.contains(night.day) }) ?? true {
                needMin[night.day] = night.needMin
                if !night.hasImportedNeed { planned[night.day] = night.planned }
            }
            return (needMin, planned)
        }
        let fallbackNeed = sleepNeedMin(days: days)
        for d in days.sorted(by: { $0.day < $1.day }) {
            guard (d.totalSleepMin ?? 0) > 0, only.map({ $0.contains(d.day) }) ?? true else { continue }
            needMin[d.day] = importedSleep[d.day]?.needMin ?? fallbackNeed
        }
        return (needMin, planned)
    }

    /// Restorative % = (deep + REM) / asleep — the share of the night that does the work.
    static func restorativeSeries(days: [DailyMetric]) -> Metric {
        metric(days: days) { d in
            guard let deep = d.deepMin, let rem = d.remMin,
                  let asleep = d.totalSleepMin, asleep > 0 else { return nil }
            return (deep + rem) / asleep * 100
        }
    }

    static func respiratorySeries(days: [DailyMetric]) -> Metric {
        metric(days: days) { $0.respRateBpm }
    }

    /// Sleep debt (minutes): imported `sleep_debt_min` remains export-verbatim. Otherwise use
    /// the same recency-weighted ledger as the card, including nap credit and its 14-night window. With
    /// Yoop's scores on it is WHOOP's debt instead (`whoopDebtSeries`), and `napSleepMinByDay` and
    /// `needMin` play no part.
    static func sleepDebtSeries(days: [DailyMetric], importedSleep: [String: ImportedSleepFigures],
                                napSleepMinByDay: [String: Double], needMin: Double? = nil) -> Metric {
        if PuffinExperiment.whoopScoresEnabled {
            let series = whoopDebtSeries(days: days, importedSleep: importedSleep).map(\.value)
            return (series.last, nil, mean(series), series)
        }
        // #242: normative need, not the self-referential mean. `needMin` lets a caller that passes only the
        // tail of the history (`nightNeed`) keep the need of the whole of it.
        let need = needMin ?? debtNeedMin(days: days)
        let credited = days.map { d in
            (day: d.day, totalSleepMin: SleepDebt.creditedSleepMin(
                mainSleepMin: d.totalSleepMin,
                napSleepMin: napSleepMinByDay[d.day] ?? 0))
        }
        let importedDebt = importedSleep.compactMapValues(\.debtMin)
        let series = SleepDebt.debtSeries(
            series: credited,
            needHours: need / 60.0,
            importedDebtMin: importedDebt
        ).map(\.value)
        return (series.last, nil, mean(series), series)
    }

    /// Yoop: the sleep debt each day of `days` ends with, oldest first, in WHOOP's terms (`WhoopSleepDebt`):
    /// half of the night's shortfall against its own need, which is the debt the next night starts with. So
    /// the latest value is the debt tonight's plan carries (`nightNeed`, `WhoopSleepPlan.debtMin`), and the
    /// Sleep Debt tile and the ledger read it from here and nowhere else. An imported WHOOP debt for a day
    /// stays export-verbatim for that day (WHOOP's figure for the night, what it started with); a day
    /// with no sleep total and no imported debt has no value.
    static func whoopDebtSeries(days: [DailyMetric],
                                importedSleep: [String: ImportedSleepFigures]) -> [(day: String, value: Double)] {
        let left = Dictionary(WhoopSleepDebt.nights(days: days, importedSleep: importedSleep).map { ($0.day, $0.leftMin) },
                              uniquingKeysWith: { _, newer in newer })
        return days.compactMap { d -> (day: String, value: Double)? in
            guard let value = importedSleep[d.day]?.debtMin ?? left[d.day] else { return nil }
            return (d.day, value)
        }
    }

    // MARK: Trend points

    /// Trailing total-sleep trend, plotted in HOURS. Single source of truth shared with the Today
    /// host (`AsleepDurationCard`), so the Sleep-tab trend and the hosted copy are byte-identical.
    static func durationTrendPoints(days: [DailyMetric]) -> [TrendPoint] {
        AsleepDurationData.build(days: days).points
    }

    // MARK: Sleep-debt ledger

    /// The 14-night recency-weighted estimate from cached daily metrics. It measures against the
    /// normative `debtNeedMin` (the engine's `personalizedNeedHours`) — the SAME need and recurrence
    /// the local "Sleep Debt" tile uses — and credits actual asleep minutes from separate naps. (#242)
    ///
    /// With Yoop's scores on the balance is the Sleep Debt tile's own latest value (`whoopDebtSeries`), so
    /// the two cannot differ: the bars are each night's sleep against the healthy minimum (`sleepNeedMin`),
    /// which is the figure the footer names, and a nap earns no credit, as WHOOP gives none.
    static func debtLedger(days: [DailyMetric], napSleepMinByDay: [String: Double],
                           importedSleep: [String: ImportedSleepFigures] = [:]) -> SleepDebtLedger {
        if PuffinExperiment.whoopScoresEnabled {
            let healthyMin = sleepNeedMin(days: days)
            let nights = days.compactMap { d -> SleepDebtNight? in
                guard let slept = d.totalSleepMin, slept > 0 else { return nil }
                return SleepDebtNight(day: d.day, sleptMin: slept, deltaMin: slept - healthyMin)
            }.suffix(SleepDebt.defaultWindowNights)
            let debt = whoopDebtSeries(days: days, importedSleep: importedSleep).last?.value ?? 0
            return SleepDebtLedger(balanceMin: debt > 0 ? -debt : 0, nights: Array(nights), needMin: healthyMin)
        }
        return SleepDebt.ledger(
            series: days.map { day in
                (day: day.day, totalSleepMin: SleepDebt.creditedSleepMin(
                    mainSleepMin: day.totalSleepMin,
                    napSleepMin: napSleepMinByDay[day.day] ?? 0))
            },
            needHours: debtNeedMin(days: days) / 60.0)
    }

    // MARK: - Build

    /// Build every expensive derivation exactly once, as a pure function of `inputs`. Returns nil when
    /// there is no usable latest night (the caller renders the empty state). This is the former
    /// `SleepView.buildModel()` body, re-expressed over explicit inputs. (#940)
    static func build(_ inputs: SleepModelInputs) -> SleepModel? {
        // Replicate `navSessions`: fall back to the one-per-night list until the fuller list loads.
        let navSessions = inputs.allSessions.isEmpty ? inputs.sleeps : inputs.allSessions
        let dayGroups = navDays(navSessions: navSessions)
        let habitual = inputs.habitualMidsleepSec

        // #940: ONE un-mergeable newest day must not blank the whole tab. Degrade to the SAME honest
        // stage-less stub the ◀/▶ browse shows, keeping the edit/delete affordances reachable. nil
        // only when there is genuinely no day to show.
        let night: Night
        let isStub: Bool
        if let merged = decodedNight(at: 0, navDays: dayGroups,
                                     habitualMidsleepSec: habitual, motionByStart: inputs.motionByStart) {
            night = merged
            isStub = false
        } else {
            let blocks0 = dayGroups.indices.contains(0) ? dayGroups[0] : []
            if let stubSession = SleepView.stubDaySession(blocks0, habitualMidsleepSec: habitual) {
                night = Night(session: stubSession, stages: Stages(awake: 0, light: 0, deep: 0, rem: 0),
                              sourceBlocks: blocks0, habitualMidsleepSec: habitual)
                isStub = true
            } else {
                return nil
            }
        }

        let napSleepMinByDay = napSleepMinutesByDay(navDays: dayGroups, habitualMidsleepSec: habitual)
        // Built once and read twice: the Rest tile's series and the Rest hero's per-night lookup.
        let perfByDay = performanceByDay(days: inputs.days, importedSleep: inputs.importedSleep,
                                         sleeps: inputs.sleeps, stored: inputs.storedPerformance)
        // Resolved once and read twice: the Hours vs Needed series and the breakdown of each night's need.
        let needs = nightNeeds(days: inputs.days, importedSleep: inputs.importedSleep)
        return SleepModel(
            night: night,
            intervals: night.intervals,
            isPersistedHypnogram: (night.realSegments?.count ?? 0) >= 2,
            isStubNight: isStub,
            performance: metric(days: inputs.days) { perfByDay[$0.day] },
            performanceByDay: perfByDay,
            efficiency: efficiencySeries(days: inputs.days),
            consistency: consistencySeries(days: inputs.days, sleeps: inputs.sleeps, importedSleep: inputs.importedSleep),
            hoursVsNeeded: hoursVsNeededSeries(days: inputs.days, needMin: needs.needMin),
            nightNeeds: needs.planned,
            restorative: restorativeSeries(days: inputs.days),
            respiratory: respiratorySeries(days: inputs.days),
            sleepDebt: sleepDebtSeries(days: inputs.days, importedSleep: inputs.importedSleep, napSleepMinByDay: napSleepMinByDay),
            typicalTotalMin: typicalTotalMin(days: inputs.days),
            typicalDeepMin: typicalStageMin(days: inputs.days, \.deepMin),
            typicalRemMin: typicalStageMin(days: inputs.days, \.remMin),
            typicalLightMin: typicalStageMin(days: inputs.days, \.lightMin),
            trendPoints: durationTrendPoints(days: inputs.days),
            sleepDebtLedger: debtLedger(days: inputs.days, napSleepMinByDay: napSleepMinByDay,
                                        importedSleep: inputs.importedSleep))
    }
}
