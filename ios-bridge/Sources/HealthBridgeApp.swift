import SwiftUI
import HealthKit

@main
struct HealthBridgeApp: App {
    @StateObject private var manager = HealthBridgeManager()

    var body: some Scene {
        WindowGroup {
            ContentView(manager: manager)
                .onAppear {
                    manager.requestAuthorizationAndStartObservers()
                }
        }
    }
}

struct ContentView: View {
    @ObservedObject var manager: HealthBridgeManager

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Mac 接收端配置")) {
                    TextField("Mac 增量接口 URL", text: $manager.serverURL)
                        .keyboardType(.URL)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    SecureField("API Key（可选，留空不校验）", text: $manager.apiKey)
                    Stepper("回溯窗口: \(manager.lookbackHours) 小时", value: $manager.lookbackHours, in: 6...168, step: 6)
                }

                Section(header: Text("同步控制")) {
                    Button(action: {
                        Task { await manager.syncNow() }
                    }) {
                        HStack {
                            Text(manager.isSyncing ? "正在增量同步..." : "立即增量同步到 Mac")
                            Spacer()
                            if manager.isSyncing {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(manager.isSyncing)

                    if let last = manager.lastSyncSummary {
                        Text(last)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }

                Section(header: Text("运行日志")) {
                    ForEach(manager.logs, id: \.self) { line in
                        Text(line)
                            .font(.system(.caption, design: .monospaced))
                    }
                }
            }
            .navigationTitle("HealthBridge 增量桥梁")
        }
    }
}

@MainActor
final class HealthBridgeManager: ObservableObject {
    @AppStorage("serverURL") var serverURL: String = "http://192.168.1.100:8766/api/v1/ingest"
    @AppStorage("apiKey") var apiKey: String = ""
    @AppStorage("lookbackHours") var lookbackHours: Int = 48

    @Published var isSyncing = false
    @Published var lastSyncSummary: String?
    @Published var logs: [String] = []

    private let store = HKHealthStore()
    private let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone.current
        f.formatOptions = [.withInternetDateTime, .withTimeZone]
        return f
    }()

    private let quantityTypes: [(HKQuantityTypeIdentifier, HKUnit, String)] = [
        (.stepCount, .count(), "count"),
        (.activeEnergyBurned, .kilocalorie(), "kcal"),
        (.basalEnergyBurned, .kilocalorie(), "kcal"),
        (.distanceWalkingRunning, .meter(), "m"),
        (.distanceCycling, .meter(), "m"),
        (.flightsClimbed, .count(), "count"),
        (.appleExerciseTime, .minute(), "min"),
        (.appleStandTime, .minute(), "min"),
        (.heartRate, HKUnit.count().unitDivided(by: .minute()), "count/min"),
        (.restingHeartRate, HKUnit.count().unitDivided(by: .minute()), "count/min"),
        (.walkingHeartRateAverage, HKUnit.count().unitDivided(by: .minute()), "count/min"),
        (.heartRateVariabilitySDNN, .secondUnit(with: .milli), "ms"),
        (.respiratoryRate, HKUnit.count().unitDivided(by: .minute()), "count/min"),
        (.oxygenSaturation, .percent(), "%"),
        (.vo2Max, HKUnit.literUnit(with: .milli).unitDivided(by: .gramUnit(with: .kilo).unitMultiplied(by: .minute())), "mL/min·kg"),
        (.appleSleepingWristTemperature, .degreeCelsius(), "degC"),
        (.timeInDaylight, .minute(), "min"),
        (.bodyMass, .gramUnit(with: .kilo), "kg"),
        (.dietaryWater, .literUnit(with: .milli), "mL"),
    ]

    private let categoryTypes: [HKCategoryTypeIdentifier] = [
        .sleepAnalysis,
        .appleStandHour,
        .mindfulSession,
    ]

    private func log(_ msg: String) {
        let ts = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        logs.insert("[\(ts)] \(msg)", at: 0)
        if logs.count > 40 { logs.removeLast() }
    }

    func requestAuthorizationAndStartObservers() {
        guard HKHealthStore.isHealthDataAvailable() else {
            log("当前设备不支持 HealthKit")
            return
        }
        var readTypes = Set<HKObjectType>()
        for (id, _, _) in quantityTypes {
            if let t = HKObjectType.quantityType(forIdentifier: id) { readTypes.insert(t) }
        }
        for id in categoryTypes {
            if let t = HKObjectType.categoryType(forIdentifier: id) { readTypes.insert(t) }
        }
        readTypes.insert(HKObjectType.workoutType())
        readTypes.insert(HKObjectType.activitySummaryType())

        store.requestAuthorization(toShare: nil, read: readTypes) { [weak self] ok, err in
            Task { @MainActor in
                if ok {
                    self?.log("HealthKit 授权成功，注册后台监听")
                    self?.enableBackgroundObservers()
                } else {
                    self?.log("HealthKit 授权失败: \(err?.localizedDescription ?? "未知")")
                }
            }
        }
    }

    private func enableBackgroundObservers() {
        let watchTriggers: [HKQuantityTypeIdentifier] = [.stepCount, .heartRate, .heartRateVariabilitySDNN]
        for id in watchTriggers {
            guard let type = HKObjectType.quantityType(forIdentifier: id) else { continue }
            let query = HKObserverQuery(sampleType: type, predicate: nil) { [weak self] _, completion, error in
                if error == nil {
                    Task { @MainActor in
                        await self?.syncNow(silent: true)
                        completion()
                    }
                } else {
                    completion()
                }
            }
            store.execute(query)
            store.enableBackgroundDelivery(for: type, frequency: .hourly) { _, _ in }
        }
    }

    func syncNow(silent: Bool = false) async {
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }

        let end = Date()
        let start = Calendar.current.date(byAdding: .hour, value: -lookbackHours, to: end) ?? end
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)

        var recordsPayload: [[String: Any]] = []
        for (id, unit, unitStr) in quantityTypes {
            if let t = HKObjectType.quantityType(forIdentifier: id) {
                let samples = await fetchQuantitySamples(type: t, predicate: predicate)
                for s in samples {
                    recordsPayload.append([
                        "type": id.rawValue,
                        "unit": unitStr,
                        "value": s.quantity.doubleValue(for: unit),
                        "sourceName": s.sourceRevision.source.name,
                        "sourceVersion": s.sourceRevision.version ?? "",
                        "startDate": isoFormatter.string(from: s.startDate),
                        "endDate": isoFormatter.string(from: s.endDate),
                    ])
                }
            }
        }

        for id in categoryTypes {
            if let t = HKObjectType.categoryType(forIdentifier: id) {
                let samples = await fetchCategorySamples(type: t, predicate: predicate)
                for s in samples {
                    recordsPayload.append([
                        "type": id.rawValue,
                        "value": "\(s.value)",
                        "sourceName": s.sourceRevision.source.name,
                        "sourceVersion": s.sourceRevision.version ?? "",
                        "startDate": isoFormatter.string(from: s.startDate),
                        "endDate": isoFormatter.string(from: s.endDate),
                    ])
                }
            }
        }

        let workouts = await fetchWorkouts(predicate: predicate)
        let workoutsPayload: [[String: Any]] = workouts.map { w in
            [
                "workoutActivityType": "HKWorkoutActivityType\(w.workoutActivityType.rawValue)",
                "duration": w.duration / 60.0,
                "durationUnit": "min",
                "totalDistance": (w.totalDistance?.doubleValue(for: .meterUnit(with: .kilo)) ?? 0),
                "totalDistanceUnit": "km",
                "totalEnergyBurned": (w.totalEnergyBurned?.doubleValue(for: .kilocalorie()) ?? 0),
                "totalEnergyBurnedUnit": "kcal",
                "sourceName": w.sourceRevision.source.name,
                "startDate": isoFormatter.string(from: w.startDate),
                "endDate": isoFormatter.string(from: w.endDate),
            ]
        }

        let body: [String: Any] = [
            "records": recordsPayload,
            "workouts": workoutsPayload,
            "activity_summaries": [],
        ]

        await postToMac(body: body, recordCount: recordsPayload.count, workoutCount: workoutsPayload.count, silent: silent)
    }

    private func postToMac(body: [String: Any], recordCount: Int, workoutCount: Int, silent: Bool) async {
        guard let url = URL(string: serverURL),
              let data = try? JSONSerialization.data(withJSONObject: body) else {
            log("URL 或 JSON 序列化失败")
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            req.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        }
        req.httpBody = data
        req.timeoutInterval = 30

        do {
            let (respData, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let respText = String(data: respData, encoding: .utf8) ?? ""
            lastSyncSummary = "HTTP \(code) · 推送 \(recordCount) 条采样, \(workoutCount) 次训练"
            if !silent || code != 200 {
                log("同步完成 (\(code)): \(respText)")
            }
        } catch {
            log("推送失败: \(error.localizedDescription)")
        }
    }

    private func fetchQuantitySamples(type: HKQuantityType, predicate: NSPredicate) async -> [HKQuantitySample] {
        await withCheckedContinuation { cont in
            let q = HKSampleQuery(sampleType: type, predicate: predicate, limit: HKObjectQueryNoLimit, sortDescriptors: nil) { _, res, _ in
                cont.resume(returning: (res as? [HKQuantitySample]) ?? [])
            }
            store.execute(q)
        }
    }

    private func fetchCategorySamples(type: HKCategoryType, predicate: NSPredicate) async -> [HKCategorySample] {
        await withCheckedContinuation { cont in
            let q = HKSampleQuery(sampleType: type, predicate: predicate, limit: HKObjectQueryNoLimit, sortDescriptors: nil) { _, res, _ in
                cont.resume(returning: (res as? [HKCategorySample]) ?? [])
            }
            store.execute(q)
        }
    }

    private func fetchWorkouts(predicate: NSPredicate) async -> [HKWorkout] {
        await withCheckedContinuation { cont in
            let q = HKSampleQuery(sampleType: .workoutType(), predicate: predicate, limit: HKObjectQueryNoLimit, sortDescriptors: nil) { _, res, _ in
                cont.resume(returning: (res as? [HKWorkout]) ?? [])
            }
            store.execute(q)
        }
    }
}
