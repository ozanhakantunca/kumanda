import Foundation
import os

/// Central `os.Logger` instances; the subsystem is the bundle identifier so
/// `log stream --predicate 'subsystem == "io.github.ozanhakantunca.kumanda"'` shows everything.
enum Log {
    static let subsystem = Bundle.main.bundleIdentifier ?? "io.github.ozanhakantunca.kumanda"

    static let app = Logger(subsystem: subsystem, category: "app")
    static let menu = Logger(subsystem: subsystem, category: "menu")
    static let linkWindow = Logger(subsystem: subsystem, category: "link-window")
    static let onboarding = Logger(subsystem: subsystem, category: "onboarding")
    static let loginItem = Logger(subsystem: subsystem, category: "login-item")
}
