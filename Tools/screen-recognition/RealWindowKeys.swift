// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreGraphics

/// Sends ordinary TurnOver keys to one explicitly identified public-sample window.
@main @MainActor
enum RealWindowKeys {
    static func main() {
        do {
            try run(Array(CommandLine.arguments.dropFirst()))
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func run(_ arguments: [String]) throws {
        if arguments.count == 2, arguments[0] == "--list", let pid = pid_t(arguments[1]), pid > 0 {
            for row in windows(ownedBy: pid) {
                let id = (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0
                print(id, row[kCGWindowName as String] as? String ?? "")
            }
            return
        }
        guard arguments.count >= 3, let pid = pid_t(arguments[0]), pid > 0,
              let window = CGWindowID(arguments[1]), window > 0 else { throw Failure.usage }
        let commands = try arguments.dropFirst(2).map { name in
            guard let command = Command(rawValue: name) else { throw Failure.usage }
            return command
        }
        guard CGPreflightPostEventAccess() else { throw Failure.permission }
        let layer: CGEventFlags = [.maskCommand, .maskControl]
        let voiceOver: CGEventFlags = [.maskControl, .maskAlternate]
        for command in commands {
            try requireForeground(pid: pid, window: window)
            switch command {
            case .recognize, .inspect:
                try press(43, flags: layer)
                Thread.sleep(forTimeInterval: 0.18)
                try requireForeground(pid: pid, window: window)
                try press(command == .inspect ? 31 : 14, flags: [])
            case .next: try press(124, flags: voiceOver)
            case .previous: try press(123, flags: voiceOver)
            case .activate: try press(49, flags: voiceOver)
            case .click: try press(49, flags: voiceOver.union(.maskShift))
            case .interact: try press(125, flags: voiceOver.union(.maskShift))
            case .stopInteraction: try press(126, flags: voiceOver.union(.maskShift))
            case .tab: try press(48, flags: [])
            case .previousTab: try press(48, flags: .maskShift)
            case .up: try press(126, flags: [])
            case .down: try press(125, flags: [])
            case .left: try press(123, flags: [])
            case .right: try press(124, flags: [])
            case .space: try press(49, flags: [])
            }
            print(command.rawValue)
            Thread.sleep(forTimeInterval: 0.115)
        }
    }

    private static func requireForeground(pid: pid_t, window: CGWindowID) throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let first = windows(ownedBy: pid).first,
              (first[kCGWindowNumber as String] as? NSNumber)?.uint32Value == window else { throw Failure.foreground }
    }

    private static func windows(ownedBy pid: pid_t) -> [[String: Any]] {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return rows.filter { row in
            guard (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let box = row[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: box) else { return false }
            // A floating tooltip can share its main window's owning process and layer.
            return bounds.width >= 80 && bounds.height >= 60
        }
    }

    private static func press(_ code: CGKeyCode, flags: CGEventFlags) throws {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
            throw Failure.event
        }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.05)
        up.post(tap: .cghidEventTap)
    }

    private enum Command: String {
        case recognize, inspect, next, previous, activate, click, interact
        case stopInteraction = "stop-interaction"
        case tab, up, down, left, right, space
        case previousTab = "previous-tab"
    }

    private enum Failure: LocalizedError {
        case usage, permission, foreground, event

        var errorDescription: String? {
            switch self {
            case .usage: "Use real-window-keys --list PID, or real-window-keys PID WINDOW COMMAND ... "
                + "(recognize, inspect, next, previous, activate, click, interact, stop-interaction, "
                + "tab, previous-tab, up, down, left, right, space)."
            case .permission: "Permission to post keyboard events is unavailable."
            case .foreground: "The scoped process and window are no longer in the foreground."
            case .event: "Could not create the keyboard event."
            }
        }
    }
}
