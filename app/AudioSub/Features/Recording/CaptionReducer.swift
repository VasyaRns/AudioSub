import Foundation

struct CaptionPhrase: Equatable, Sendable {
    var source: CaptionSource
    var id: Int
    var text: String
}

struct CaptionChannelState: Equatable, Sendable {
    var committed: [CaptionPhrase]
    var draftID: Int?
    var draft: String
}

struct CaptionReducer: Sendable {
    var session: Int
    private(set) var sys: CaptionChannelState
    private(set) var mic: CaptionChannelState
    private var sysClosed: Set<Int>
    private var micClosed: Set<Int>

    init(session: Int) {
        self.session = session
        sys = CaptionChannelState(committed: [], draftID: nil, draft: "")
        mic = CaptionChannelState(committed: [], draftID: nil, draft: "")
        sysClosed = []
        micClosed = []
    }

    mutating func begin(session: Int) {
        self.session = session
        sys = CaptionChannelState(committed: [], draftID: nil, draft: "")
        mic = CaptionChannelState(committed: [], draftID: nil, draft: "")
        sysClosed = []
        micClosed = []
    }

    mutating func apply(_ subtitle: Subtitle, session: Int) -> Bool {
        guard session == self.session else { return false }
        switch subtitle.source {
        case .sys:
            return apply(subtitle, state: &sys, closed: &sysClosed)
        case .mic:
            return apply(subtitle, state: &mic, closed: &micClosed)
        }
    }

    mutating func clearDrafts() {
        sys.draft = ""
        sys.draftID = nil
        mic.draft = ""
        mic.draftID = nil
    }

    func phraseID(for source: CaptionSource) -> Int {
        let state = source == .mic ? mic : sys
        return state.draftID ?? state.committed.last?.id ?? 0
    }

    func visibleText(for source: CaptionSource) -> String {
        let state = source == .mic ? mic : sys
        var parts = state.committed.map(\.text)
        if !state.draft.isEmpty {
            parts.append(state.draft)
        }
        return parts.reduce(into: "") { joined, piece in
            joined = Self.join(joined, piece)
        }
    }

    private mutating func apply(
        _ subtitle: Subtitle,
        state: inout CaptionChannelState,
        closed: inout Set<Int>
    ) -> Bool {
        if closed.contains(subtitle.id) {
            return false
        }
        if subtitle.partial {
            if let open = state.draftID, subtitle.id < open {
                return false
            }
            if let open = state.draftID, subtitle.id > open {
                // Скачок id не выдумывает пропущенный текст: черновик сбрасывается без записи в committed.
                state.draft = ""
            }
            state.draftID = subtitle.id
            state.draft = subtitle.text
            return true
        }
        if !subtitle.text.isEmpty {
            state.committed.append(
                CaptionPhrase(source: subtitle.source, id: subtitle.id, text: subtitle.text)
            )
        }
        state.draft = ""
        state.draftID = nil
        closed.insert(subtitle.id)
        return true
    }

    /// На стыке схлопывается только повторный пробел. Края гипотезы не обрезаются.
    private static func join(_ left: String, _ right: String) -> String {
        if left.isEmpty { return right }
        if right.isEmpty { return left }
        let leftSpace = left.last?.isWhitespace == true
        let rightSpace = right.first?.isWhitespace == true
        if leftSpace && rightSpace {
            return left + String(right.drop(while: \.isWhitespace))
        }
        if !leftSpace && !rightSpace {
            return left + " " + right
        }
        return left + right
    }
}
