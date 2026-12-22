import Foundation

/// A local display value only. No Codable conformance or public constructor.
public struct AmbiguousAppChoice: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let requested: String
    public let candidates: [String]

    /// Keep original indices for callbacks without offering invalid literals.
    package var displayCandidates: [String] {
        candidates.indices.map { goal(at: $0) == nil ? "" : candidates[$0] }
    }

    /// Submit exactly one quoted literal. Do not let a bundle's display name
    /// turn into another instruction or fall through to a planner.
    package func goal(at index: Int) -> String? {
        guard candidates.indices.contains(index) else { return nil }
        let name = candidates[index]
        guard name.unicodeScalars.count <= 200, name.utf8.count <= 512,
              name.first?.isLetter == true || name.first?.isNumber == true,
              !name.hasSuffix(" "), !name.contains(" -"),
              name.unicodeScalars.allSatisfy({
                  CharacterSet.alphanumerics.contains($0) || CharacterSet.nonBaseCharacters.contains($0)
                      || " -".unicodeScalars.contains($0)
              }),
              name.range(of: #"(?i)(?:^| )(?:then|phir|फिर)(?: |$)"#, options: .regularExpression) == nil,
              candidates.filter({ $0.localizedCaseInsensitiveCompare(name) == .orderedSame }).count == 1
        else { return nil }
        let goal = "Open \"\(name)\""
        guard RequestGuard.allows(goal), OpenGoalReview.check(goal, isPrivate: false) == .unchanged else { return nil }
        return goal
    }
}
