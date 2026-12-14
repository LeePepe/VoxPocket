import Foundation

struct FocusedContextSnapshotReader {
    enum Classification: Equatable {
        case textInput
        case other
        case secure
        case unreadable
    }

    struct Operations {
        let classify: () -> Classification
        let selectedRange: () -> CFRange?
        let stringForRange: (CFRange) -> String?
        let elementIdentifier: () -> String?
        let numberOfCharacters: () -> Int?

        init(
            classify: @escaping () -> Classification,
            selectedRange: @escaping () -> CFRange?,
            stringForRange: @escaping (CFRange) -> String?,
            elementIdentifier: @escaping () -> String?,
            numberOfCharacters: @escaping () -> Int? = { nil }
        ) {
            self.classify = classify
            self.selectedRange = selectedRange
            self.stringForRange = stringForRange
            self.elementIdentifier = elementIdentifier
            self.numberOfCharacters = numberOfCharacters
        }
    }

    private static let selectedCharacterLimit = 1_200
    private static let prefixCharacterLimit = 200
    private static let suffixCharacterLimit = 100

    static func classify(role: String?, subrole: String?, subroleReadFailed: Bool = false) -> Classification {
        guard let role, !subroleReadFailed else { return .unreadable }
        if isSensitiveRole(role) || (subrole.map(isSensitiveRole) == true) { return .secure }

        let textRoles = [
            "AXTextField",
            "AXTextArea",
            "AXComboBox",
            "AXSearchField"
        ]
        return textRoles.contains(role) ? .textInput : .other
    }

    static func read(
        application: FocusedApplicationIdentity,
        operations: Operations
    ) -> FocusedContextSnapshot? {
        guard operations.classify() == .textInput else { return nil }

        guard let selectedRange = operations.selectedRange(),
              selectedRange.length <= selectedCharacterLimit,
              let ranges = contextRanges(for: selectedRange, totalLength: operations.numberOfCharacters()),
              let selected = selectedRange.length == 0 ? "" : operations.stringForRange(selectedRange) else { return nil }

        let prefix: String
        if ranges.prefix.length == 0 {
            prefix = ""
        } else {
            guard let value = operations.stringForRange(ranges.prefix) else { return nil }
            prefix = String(value.suffix(prefixCharacterLimit))
        }

        let suffix: String
        if ranges.suffix.length == 0 {
            suffix = ""
        } else {
            guard let suffixValue = operations.stringForRange(ranges.suffix) else { return nil }
            suffix = String(suffixValue.prefix(suffixCharacterLimit))
        }
        return FocusedContextSnapshot(
            application: application,
            elementIdentifier: operations.elementIdentifier(),
            prefix: prefix,
            selected: String(selected.prefix(selectedCharacterLimit)),
            suffix: suffix,
            selectionRange: NSRange(location: selectedRange.location, length: selectedRange.length)
        )
    }

    private static func contextRanges(for selectedRange: CFRange, totalLength: Int?) -> (prefix: CFRange, suffix: CFRange)? {
        guard selectedRange.location >= 0, selectedRange.length >= 0 else { return nil }
        let prefixLocation = max(0, selectedRange.location - prefixCharacterLimit)
        let prefixLength = min(prefixCharacterLimit, selectedRange.location)
        let (suffixLocation, suffixOverflow) = selectedRange.location.addingReportingOverflow(selectedRange.length)
        guard !suffixOverflow else { return nil }
        let suffixLength: Int
        if let totalLength {
            guard totalLength >= 0, suffixLocation <= totalLength else { return nil }
            suffixLength = min(suffixCharacterLimit, totalLength - suffixLocation)
        } else {
            let (_, suffixEndOverflow) = suffixLocation.addingReportingOverflow(suffixCharacterLimit)
            guard !suffixEndOverflow else { return nil }
            suffixLength = suffixCharacterLimit
        }
        return (
            CFRange(location: prefixLocation, length: prefixLength),
            CFRange(location: suffixLocation, length: suffixLength)
        )
    }

    private static func isSensitiveRole(_ value: String) -> Bool {
        let normalized = value.lowercased()
        return normalized.contains("secure") || normalized.contains("password")
    }
}
