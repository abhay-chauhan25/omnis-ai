import CoreLocation
import Foundation
import Intents

/// Runs one of OMNIS's fixed scripts against an app. The script is never built from what a model
/// wrote: values are handed over beside it, after "--", and never become part of it.
struct AppScript: Sendable {
    let app: String
    let runner: CommandRunner
    private static let osascript = URL(fileURLWithPath: "/usr/bin/osascript")

    func run(_ script: String, _ arguments: [String] = []) async throws -> String {
        let result = await runner(Self.osascript, ["-e", script, "--"] + arguments, nil)
        guard result.status == 0 else {
            throw ToolRefusal(result.output.contains("-1743")
                ? "OMNIS has not been allowed to use \(app). You can allow it in System Settings, under Privacy & Security, Automation"
                : result.output.contains("-1712") ? "\(app) took too long to answer" : "\(app) did not do that")
        }
        return result.output.trimmingCharacters(in: .newlines)
    }
}

// MARK: - Contacts

/// Looking a person up in the user's contacts. Reading only.
public final class ContactsTools: AssistantTools, Sendable {
    public let service = "contacts"
    public let toolNames: Set<String> = ["contacts_find"]
    private let directory: ContactsDirectory

    public init(directory: ContactsDirectory = SystemContacts()) {
        self.directory = directory
    }

    public func run(tool: String, arguments: [String: String], access: ToolAccess) async throws -> ToolOutcome {
        guard tool == "contacts_find" else { throw ToolRefusal("that is not something OMNIS can do with contacts") }
        let name = CalendarFormatter.clean(arguments["name"] ?? "")
        guard name.count >= 2, name.count <= 80 else { throw ToolRefusal("say whose details to look up, by name") }
        let found = try await directory.find(name)
        guard !found.isEmpty else { return .read(content: "Nobody called \"\(name)\" is in the user's contacts.", note: "Looked in your contacts") }
        let lines = found.prefix(8).map { person in
            let details = person.handles.prefix(6).map { handle in
                handle.label.isEmpty ? CalendarFormatter.clean(handle.value) : "\(CalendarFormatter.clean(handle.label)): \(CalendarFormatter.clean(handle.value))"
            }
            return "\(CalendarFormatter.clean(person.name)) | " + (details.isEmpty ? "no number or email saved" : details.joined(separator: "; "))
        }
        return .read(content: ToolArguments.fenced("From the user's contacts.", lines.joined(separator: "\n")), note: "Looked in your contacts")
    }

    public func perform(_ proposal: ActionProposal) async throws -> String {
        throw ToolRefusal("OMNIS only reads contacts")
    }
}

// MARK: - Location

/// Where the Mac is, as a place name and a rough position.
public struct Whereabouts: Equatable, Sendable {
    public var place: String
    public var latitude: Double
    public var longitude: Double
    public init(place: String, latitude: Double, longitude: Double) {
        self.place = place
        self.latitude = latitude
        self.longitude = longitude
    }
}

public protocol Locating: Sendable {
    func whereabouts() async throws -> Whereabouts
}

/// Where the user is, for "near me" questions. Asked only when a question needs it; never kept, and
/// never followed in the background. What it gives is rounded to about a kilometre.
public final class LocationTools: AssistantTools, Sendable {
    public let service = "location"
    public let toolNames: Set<String> = ["location_now"]
    private let locator: Locating

    public init(locator: Locating = SystemLocator()) {
        self.locator = locator
    }

    public func run(tool: String, arguments: [String: String], access: ToolAccess) async throws -> ToolOutcome {
        guard tool == "location_now" else { throw ToolRefusal("that is not something OMNIS can do with location") }
        let found = try await locator.whereabouts()
        let text = "\(CalendarFormatter.clean(found.place)) (about \(String(format: "%.2f", found.latitude)), \(String(format: "%.2f", found.longitude)))"
        return .read(content: "The user is near: \(text). This is where their Mac is now. Use the place name, not the numbers, in a web search.",
                     note: "Checked where you are")
    }

    public func perform(_ proposal: ActionProposal) async throws -> String {
        throw ToolRefusal("OMNIS only reads the location")
    }
}

/// Asks macOS once for the Mac's position and the name of the place.
public final class SystemLocator: NSObject, Locating, CLLocationManagerDelegate, @unchecked Sendable {
    private var manager: CLLocationManager?
    private var waiting: [CheckedContinuation<CLLocation, Error>] = []
    /// Counts up each time the waiting requests are answered, so an old request's time limit cannot end a newer one.
    private var round = 0

    public func whereabouts() async throws -> Whereabouts {
        let location = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CLLocation, Error>) in
            DispatchQueue.main.async {
                self.waiting.append(continuation)
                if self.manager == nil {
                    let made = CLLocationManager()
                    made.delegate = self
                    made.desiredAccuracy = kCLLocationAccuracyKilometer
                    self.manager = made
                }
                let status = self.manager?.authorizationStatus ?? .notDetermined
                if status == .denied || status == .restricted { self.finish(.failure(Self.notAllowed)) }
                else if status == .notDetermined { self.manager?.requestWhenInUseAuthorization() }
                else { self.manager?.requestLocation() }
                // Location can take a while indoors; it is not waited for without end.
                let mine = self.round
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
                    if mine == self.round { self.finish(.failure(ToolRefusal("the Mac could not work out where it is just now"))) }
                }
            }
        }
        let placemark = try? await CLGeocoder().reverseGeocodeLocation(location).first
        let place = [placemark?.locality, placemark?.administrativeArea, placemark?.country].compactMap { $0 }.joined(separator: ", ")
        return Whereabouts(place: place.isEmpty ? "a place whose name could not be found" : place,
                           latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
    }

    private static let notAllowed = ToolRefusal("OMNIS has not been allowed to know where the Mac is. You can allow it in System Settings, under Privacy & Security, Location Services")

    private func finish(_ result: Result<CLLocation, Error>) {
        let all = waiting
        waiting = []
        round += 1
        for continuation in all { continuation.resume(with: result) }
    }

    public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard !waiting.isEmpty else { return }
        switch manager.authorizationStatus {
        case .denied, .restricted: finish(.failure(Self.notAllowed))
        case .notDetermined: break
        default: manager.requestLocation()
        }
    }

    public func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        if let last = locations.last { finish(.success(last)) }
    }

    public func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        finish(.failure(ToolRefusal("the Mac could not work out where it is just now")))
    }
}

// MARK: - Focus

/// Whether a Focus (Do Not Disturb, Work, Sleep and so on) is switched on. macOS tells an app only
/// that one is on, not which.
public final class FocusTools: AssistantTools, Sendable {
    public let service = "focus"
    public let toolNames: Set<String> = ["focus_status"]
    public let holdsPersonalData = false
    /// True, false, or nil when macOS will not say.
    private let status: @Sendable () async -> Bool?

    public init(status: @escaping @Sendable () async -> Bool? = FocusTools.system) {
        self.status = status
    }

    public static let system: @Sendable () async -> Bool? = {
        let centre = INFocusStatusCenter.default
        if centre.authorizationStatus == .notDetermined {
            _ = await withCheckedContinuation { (continuation: CheckedContinuation<INFocusStatusAuthorizationStatus, Never>) in
                centre.requestAuthorization { continuation.resume(returning: $0) }
            }
        }
        guard centre.authorizationStatus == .authorized else { return nil }
        return centre.focusStatus.isFocused
    }

    public func run(tool: String, arguments: [String: String], access: ToolAccess) async throws -> ToolOutcome {
        guard tool == "focus_status" else { throw ToolRefusal("that is not something OMNIS can do with Focus") }
        guard let on = await status() else {
            throw ToolRefusal("macOS has not let OMNIS see the Focus status. It can be allowed in System Settings, under Privacy & Security, Focus; "
                              + "if OMNIS is not listed there, this Mac will not share it with OMNIS as it is built")
        }
        return .read(content: on ? "A Focus is switched on, so notifications are being held back. macOS does not say which Focus."
                     : "No Focus is switched on.", note: "Checked your Focus")
    }

    public func perform(_ proposal: ActionProposal) async throws -> String {
        throw ToolRefusal("OMNIS only reads the Focus status")
    }
}
