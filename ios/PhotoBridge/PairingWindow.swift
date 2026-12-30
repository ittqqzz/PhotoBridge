import CryptoKit
import Foundation
import Combine

enum EnrollmentResult: Error { case paired, rejected }

// Only an explicit foreground action can open a pairing window.
@MainActor
final class PairingWindow: ObservableObject {
    static let shared = PairingWindow()
    @Published private(set) var code: String?
    @Published private(set) var comparison: String?
    private var approval: Bool?
    func approve(_ choice: Bool) {
        guard comparison != nil else { return }
        approval = choice
    }
    func confirm(_ value: String, generation id: UUID) async throws {
        guard id == generation, code != nil else { throw EnrollmentResult.rejected }
        approval = nil
        comparison = value
        defer { if id == generation { comparison = nil; approval = nil } }
        for _ in 0..<300 {
            guard id == generation, code != nil, Date() < deadline else { throw EnrollmentResult.rejected }
            if let approval {
                if approval { return }
                throw EnrollmentResult.rejected
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw EnrollmentResult.rejected
    }
    private var deadline = Date.distantPast
    private var failures = 0
    private var generation = UUID()
    private var timer: Task<Void, Never>?

    func show() {
        let symbols = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        var result: String
        repeat { result = String((0..<6).map { _ in symbols.randomElement()! }) }
        while !result.contains(where: \.isNumber) || !result.contains(where: \.isLetter)
        issue(result)
    }

    func issue(_ value: String, now: Date = Date()) {
        close()
        failures = 0
        code = value
        deadline = now.addingTimeInterval(180)
        timer = Task {
            do { try await Task.sleep(for: .seconds(180)) } catch { return }
            close()
        }
    }

    func close() {
        timer?.cancel()
        timer = nil
        code = nil
        comparison = nil
        approval = nil
        generation = UUID()
    }

    func request(now: Date = Date()) throws -> (String, UUID) {
        guard let code, now < deadline, failures < 5 else {
            close()
            throw EnrollmentResult.rejected
        }
        failures += 1
        return (code, generation)
    }

    func finish(_ id: UUID, success: Bool) throws {
        guard id == generation, code != nil, Date() < deadline else { throw EnrollmentResult.rejected }
        if success || failures >= 5 { close() }
        if !success { throw EnrollmentResult.rejected }
    }
}
