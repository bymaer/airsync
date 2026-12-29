import Foundation

enum Route: String, CaseIterable {
    case both = "Mac + AirPlay"
    case local = "Mac only"
    case remote = "AirPlay only"
}

struct Routing {
    var fallback: Route
    var overrides: [String: Route]

    init(_ defaults: UserDefaults, direct: Bool = false) {
        if direct {
            fallback = defaults.string(forKey:"directFallback").flatMap(Route.init(rawValue:)) ?? .local
            if let saved = defaults.dictionary(forKey:"directRoutes") as? [String:String] {
                overrides = saved.compactMapValues(Route.init(rawValue:))
            } else {
                overrides = Routing(defaults).overrides
            }
            return
        }
        if let value = defaults.string(forKey: "fallbackRoute").flatMap(Route.init(rawValue:)) {
            fallback = value
        } else {
            fallback = defaults.object(forKey: "othersOnMac") as? Bool == false ? .remote : .local
        }
        if let stored = defaults.dictionary(forKey: "routes") as? [String:String] {
            overrides = stored.compactMapValues(Route.init(rawValue:))
        } else {
            overrides = Dictionary(uniqueKeysWithValues: Set(defaults.stringArray(forKey: "mirrorApps") ?? ["com.spotify.client"]).map { ($0, Route.both) })
        }
    }

    func save(_ defaults: UserDefaults, direct: Bool = false) {
        if direct {
            defaults.set(fallback.rawValue,forKey:"directFallback")
            defaults.set(overrides.mapValues(\.rawValue),forKey:"directRoutes")
            return
        }
        defaults.set(fallback.rawValue, forKey: "fallbackRoute")
        defaults.set(overrides.mapValues(\.rawValue), forKey: "routes")
    }

    func route(_ id: String) -> Route { overrides[id] ?? fallback }

    /// An explicit choice equal to the fallback is saved for future changes,
    /// but it must not flush the current delay line.
    func sameOutputs(as other: Routing) -> Bool {
        fallback == other.fallback &&
        overrides.allSatisfy { other.route($0.key) == $0.value } &&
        other.overrides.allSatisfy { route($0.key) == $0.value }
    }

    // Global taps exclude exceptions. Selective taps include only matching apps.
    func members(_ route: Route) -> Set<String> {
        Set(overrides.compactMap { ($0.value == route) != (fallback == route) ? $0.key : nil })
    }
}
