import Foundation
import MacProviderCore

// Muse-Glimmer output scanners. Each reads its text once, byte by byte, and
// keeps no more than a partial tag back, so the streaming steps feed only the
// bytes a token added and the final parse feeds the whole text to the same
// code. Tags are ASCII, start with `<` and hold no other `<`.

/// Finds tags in a byte stream.
struct MuseTagMatcher {
    enum Event {
        /// The byte may still belong to a tag.
        case pending
        /// The byte itself, outside any tag.
        case byte
        /// The byte completed `tags[index]`.
        case tag(Int)
    }

    let tags: [[UInt8]]
    private var candidate = 0
    private var length = 0

    init(_ tags: [String]) { self.tags = tags.map { Array($0.utf8) } }

    /// The start of a possible tag, held until the next bytes decide.
    var held: ArraySlice<UInt8> { tags[candidate][..<length] }

    /// `released`: held bytes that turned out to be ordinary text; they come
    /// before `event`.
    mutating func feed(_ byte: UInt8) -> (released: ArraySlice<UInt8>, event: Event) {
        let none = tags[candidate][..<0]
        guard length > 0 else {
            guard byte == UInt8(ascii: "<") else { return (none, .byte) }
            length = 1
            return (none, .pending)
        }
        let start = held
        for (index, tag) in tags.enumerated()
        where tag.count > length && tag[length] == byte && tag[..<length] == start {
            if tag.count == length + 1 {
                length = 0
                return (none, .tag(index))
            }
            candidate = index
            length += 1
            return (none, .pending)
        }
        length = byte == UInt8(ascii: "<") ? 1 : 0
        return (start, length == 1 ? .pending : .byte)
    }

    static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }
}

/// Which bytes of a growing text a scanner still has to read. A text that no
/// longer starts with the bytes already read restarts the scanner.
struct MuseFeedCursor {
    private var previous = ""
    private(set) var fed = 0
    private(set) var restartCount = 0

    /// `text` must have contiguous UTF-8.
    mutating func advance(_ text: String) -> (restarted: Bool, added: Substring.UTF8View) {
        let restarted = fed > 0
            && !ModelRuntime.IncrementalStreamFilter.sharesPrefix(previous, text, utf8Count: fed)
        if restarted {
            restartCount += 1
            fed = 0
        }
        previous = text
        let from = text.utf8.index(text.utf8.startIndex, offsetBy: fed)
        fed = text.utf8.count
        return (restarted, text[from...].utf8)
    }
}

/// The inside of one ATEM block, from just after its first
/// `<atem:invoke name="`:
///
///     block  := OPEN ws (invoke ws)* CLOSE
///     invoke := <atem:invoke name="NAME"> ws (param ws)* </atem:invoke>
///     param  := <atem:parameter name="KEY">VALUE</atem:parameter>
///
/// `</atem:parameter>` ends a value only when the next non-whitespace text is
/// another parameter or `</atem:invoke>`; every other tag in a value is data.
/// Anything else out of place is malformed: the current invoke stays
/// incomplete and the block runs to the next `</atem:function_calls>`, so a
/// bad call never hides a later block.
struct MuseATEMScan {
    struct Parameter {
        let key: Range<Int>
        let value: Range<Int>
    }

    struct Invoke {
        /// Nil when the header was unreadable.
        var name: Range<Int>?
        var parameters: [Parameter] = []
        var isComplete = false
    }

    static let maxNameUTF8 = 256

    private enum Phase {
        case name(start: Int, isParameter: Bool)
        case nameEnd(name: Range<Int>, isParameter: Bool)
        case parameters
        case value(key: Range<Int>, start: Int)
        case valueEnd(key: Range<Int>, start: Int, end: Int)
        case betweenInvokes
        case malformed
    }

    private static let tags = [
        ToolCallParser.museBlockClose, ToolCallParser.museInvokeOpen, ToolCallParser.museInvokeClose,
        ToolCallParser.museParamOpen, ToolCallParser.museParamClose,
    ]
    private static let newMatcher = MuseTagMatcher(tags)

    private var matcher = Self.newMatcher
    private var phase: Phase
    /// The offset of the next text not yet acted on.
    private(set) var offset: Int
    private(set) var invokes: [Invoke] = []
    private(set) var isClosed = false

    /// `start`: the offset just after `<atem:invoke name="`.
    init(nameStart start: Int) {
        offset = start
        phase = .name(start: start, isParameter: false)
    }

    /// The name of the last call, when its header was read.
    var lastInvokeName: Range<Int>? { invokes.last?.name }

    mutating func feed(_ byte: UInt8) {
        guard !isClosed else { return }
        let step = matcher.feed(byte)
        for released in step.released { read(released) }
        switch step.event {
        case .pending: break
        case .byte: read(byte)
        case .tag(let index): read(tag: index)
        }
    }

    private mutating func read(_ byte: UInt8) {
        defer { offset += 1 }
        switch phase {
        case .name(let start, let isParameter):
            if byte == UInt8(ascii: "\"") {
                phase = .nameEnd(name: start..<offset, isParameter: isParameter)
            } else if offset - start >= Self.maxNameUTF8 {
                markMalformed()
            }
        case .nameEnd(let name, let isParameter):
            guard byte == UInt8(ascii: ">") else { return markMalformed() }
            if isParameter {
                phase = .value(key: name, start: offset + 1)
            } else {
                invokes.append(Invoke(name: name))
                phase = .parameters
            }
        case .parameters, .betweenInvokes:
            if !MuseTagMatcher.isSpace(byte) { markMalformed() }
        case .valueEnd(let key, let start, _):
            if !MuseTagMatcher.isSpace(byte) { phase = .value(key: key, start: start) }
        case .value, .malformed:
            break
        }
    }

    private mutating func read(tag index: Int) {
        let tag = Self.tags[index]
        let start = offset
        offset += tag.utf8.count
        switch phase {
        case .value(let key, let valueStart):
            if tag == ToolCallParser.museParamClose {
                phase = .valueEnd(key: key, start: valueStart, end: start)
            }
            return
        case .valueEnd(let key, let valueStart, let end):
            switch tag {
            case ToolCallParser.museParamOpen, ToolCallParser.museInvokeClose:
                invokes[invokes.count - 1].parameters.append(Parameter(key: key, value: valueStart..<end))
                phase = .parameters
            case ToolCallParser.museParamClose:
                phase = .valueEnd(key: key, start: valueStart, end: start)
                return
            default:
                phase = .value(key: key, start: valueStart)
                return
            }
        default:
            break
        }
        if tag == ToolCallParser.museBlockClose {
            markMalformedUnlessBetweenInvokes()
            isClosed = true
            return
        }
        switch phase {
        case .parameters where tag == ToolCallParser.museParamOpen:
            phase = .name(start: offset, isParameter: true)
        case .parameters where tag == ToolCallParser.museInvokeClose:
            invokes[invokes.count - 1].isComplete = true
            phase = .betweenInvokes
        case .betweenInvokes where tag == ToolCallParser.museInvokeOpen:
            phase = .name(start: offset, isParameter: false)
        case .name(let nameStart, let isParameter):
            // An opener's own quote ends the name; a close tag is part of it.
            if tag == ToolCallParser.museInvokeOpen || tag == ToolCallParser.museParamOpen {
                phase = .nameEnd(name: nameStart..<(offset - 1), isParameter: isParameter)
            }
        case .malformed:
            break
        default:
            markMalformed()
        }
    }

    private mutating func markMalformedUnlessBetweenInvokes() {
        if case .betweenInvokes = phase { return }
        markMalformed()
    }

    private mutating func markMalformed() {
        switch phase {
        case .malformed:
            return
        case .name(_, isParameter: false), .nameEnd(_, isParameter: false), .betweenInvokes:
            invokes.append(Invoke(name: nil))
        default:
            break
        }
        phase = .malformed
    }
}

/// Muse answer text as prose and ATEM blocks. `<atem:function_calls>` opens a
/// block only when `<atem:invoke name="` or the block's close follows it
/// (after whitespace); otherwise it is prose. A block belongs to one frame: a
/// frame break (`ReasoningOutput.Muse.frameBreak`) cuts an open one.
struct MuseBlockReader {
    struct Block {
        let range: Range<Int>
        let invokes: [MuseATEMScan.Invoke]
    }

    private static let newMatcher = MuseTagMatcher(
        [ToolCallParser.museBlockOpen, ToolCallParser.museInvokeOpen, ToolCallParser.museBlockClose])

    private static let frameBreak = Array(ReasoningOutput.Muse.frameBreak.utf8)

    /// What a cut block becomes: a dropped call, or (a request without tools)
    /// the text it was.
    private let dropsCutBlocks: Bool
    private var matcher = Self.newMatcher
    private var offset = 0
    private var opener: Int?
    private var scan: MuseATEMScan?
    /// The text from `opener` on, until the block closes or proves prose.
    private var held: [UInt8] = []
    private var run: [UInt8] = []
    /// Everything outside blocks, up to the text still undecided.
    private(set) var prose = ""
    private(set) var blocks: [Block] = []

    /// The text ends inside a block, or just after an opener.
    var endsInsideBlock: Bool { opener != nil }
    var openBlockStart: Int? { opener }
    var openInvokeName: Range<Int>? { scan?.lastInvokeName }

    init(dropsCutBlocks: Bool) { self.dropsCutBlocks = dropsCutBlocks }

    mutating func feed(_ bytes: some Sequence<UInt8>) {
        for byte in bytes { feed(byte) }
        if !run.isEmpty {
            prose += String(decoding: run, as: UTF8.self)
            run.removeAll(keepingCapacity: true)
        }
    }

    private mutating func feed(_ byte: UInt8) {
        if scan != nil {
            held.append(byte)
            offset += 1
            scan!.feed(byte)
            if scan!.isClosed {
                closeBlock(invokes: scan!.invokes)
            } else if byte == Self.frameBreak.last, held.suffix(Self.frameBreak.count) == Self.frameBreak[...] {
                cutBlock()
            }
            return
        }
        let step = matcher.feed(byte)
        for released in step.released { read(released) }
        switch step.event {
        case .pending: break
        case .byte: read(byte)
        case .tag(let index): read(tag: index)
        }
    }

    private mutating func read(_ byte: UInt8) {
        offset += 1
        if opener != nil, MuseTagMatcher.isSpace(byte) {
            held.append(byte)
        } else {
            releaseHeld()
            run.append(byte)
        }
    }

    private mutating func read(tag index: Int) {
        let tag = matcher.tags[index]
        let start = offset
        offset += tag.count
        switch index {
        case 0:
            releaseHeld()
            opener = start
            held = tag
        case 1 where opener != nil:
            held += tag
            scan = MuseATEMScan(nameStart: offset)
        case 2 where opener != nil:
            closeBlock(invokes: [])
        default:
            run += tag
        }
    }

    private mutating func releaseHeld() {
        guard opener != nil else { return }
        run += held
        held = []
        opener = nil
    }

    private mutating func cutBlock() {
        if dropsCutBlocks {
            offset -= Self.frameBreak.count
            closeBlock(invokes: [MuseATEMScan.Invoke(name: scan!.lastInvokeName)])
            offset += Self.frameBreak.count
        } else {
            scan = nil
            releaseHeld()
        }
    }

    private mutating func closeBlock(invokes: [MuseATEMScan.Invoke]) {
        blocks.append(Block(range: opener!..<offset, invokes: invokes))
        opener = nil
        scan = nil
        held = []
    }

    /// The prose at the end of the text, which cuts a block still open.
    var finishedProse: String {
        if dropsCutBlocks, opener != nil { return prose }
        return prose + String(decoding: held + matcher.held, as: UTF8.self)
    }
}

extension ReasoningOutput {
    /// Muse-Glimmer output frames. The model writes recipient-routed channels:
    /// an implicit first header (` to=self<|message|>…`) or an explicit
    /// `<|start|>assistant to=user<|message|>…` frame, each ended by `<|eom|>`
    /// or `<|eot|>`. Bodies of `to=self` frames are reasoning; every other
    /// body (a tool body holds an ATEM block) is answer text for the parser.
    ///
    /// Channel markers never reach either text: a marker that frames nothing
    /// is removed and the text around it stays; text outside a frame is answer
    /// text. A marker is always structure, also inside an ATEM block: the four
    /// are special tokens, and one a call argument spells in ordinary tokens
    /// carries `ControlTextShield.mark`, so it is not read here. A header cut
    /// by the end of the output is dropped when a frame could start there.
    /// Request stops run over the answer only.
    enum Muse {
        static let start = "<|start|>"
        static let message = "<|message|>"
        static let eot = "<|eot|>"
        static let eom = "<|eom|>"
        static let tags = [start, message, eot, eom]

        /// Stands between two answer frames in a split's `answer`, so quoting
        /// and call blocks end with their frame. Two `ControlTextShield`
        /// marks: a scan writes no other pair, and the marks are removed
        /// where text leaves the runtime.
        static let frameBreak = ControlTextShield.markString + ControlTextShield.markString
        private static let markUTF8 = Array(ControlTextShield.markString.utf8)
        private static let frameBreakUTF8 = Array(frameBreak.utf8)

        enum Lead: Equatable {
            case undecided
            case thinking
            case answer
        }

        private enum Header: Equatable {
            case blank
            case partial
            case complete(recipient: String)
            case invalid
        }

        private static let maxHeaderUTF8 = 320

        private static func header(_ bytes: [UInt8], isExplicit: Bool) -> Header {
            guard bytes.count <= maxHeaderUTF8 else { return .invalid }
            var rest = bytes[...].drop(while: MuseTagMatcher.isSpace)
            if rest.isEmpty { return .blank }
            var whenEmpty = Header.blank
            if isExplicit, rest.first == UInt8(ascii: "a") {
                let role = Array("assistant".utf8)
                guard rest.count >= role.count else { return role.starts(with: rest) ? .partial : .invalid }
                guard rest.starts(with: role) else { return .invalid }
                rest = rest.dropFirst(role.count)
                whenEmpty = .complete(recipient: "user")
                guard rest.first.map(MuseTagMatcher.isSpace) ?? true else { return .invalid }
                rest = rest.drop(while: MuseTagMatcher.isSpace)
            }
            if rest.isEmpty { return whenEmpty }
            let to = Array("to=".utf8)
            guard rest.count > to.count else { return to.starts(with: rest) ? .partial : .invalid }
            guard rest.starts(with: to) else { return .invalid }
            rest = rest.dropFirst(to.count)
            let recipient = rest.prefix { !MuseTagMatcher.isSpace($0) }
            guard !recipient.isEmpty, !recipient.contains(UInt8(ascii: "<")),
                  rest.dropFirst(recipient.count).allSatisfy(MuseTagMatcher.isSpace) else { return .invalid }
            return .complete(recipient: String(decoding: recipient, as: UTF8.self))
        }

        /// One contiguous run of the output that reached a visible text.
        struct Piece {
            let isReasoning: Bool
            var raw: Range<Int>
            /// Where the run starts in the reasoning or the answer.
            let start: Int
        }

        /// The split of a text read so far.
        struct Scan {
            private enum State: Equatable {
                /// The reply's start: an implicit header or unframed text.
                case lead
                /// After `<|start|>`. `atBoundary`: a frame could start there.
                case header(atBoundary: Bool)
                case body
                /// After a terminator.
                case ended
            }

            private static let newMatcher = MuseTagMatcher(tags)

            private let keepsReasoning: Bool
            private let marksFrames: Bool
            private var matcher = Self.newMatcher
            private var state = State.lead
            /// A frame began or ended since the last answer byte.
            private var betweenFrames = false
            /// The last bytes of the answer, up to a mark and most of another.
            private var recent: [UInt8] = []
            private var offset = 0
            private var inReasoning = false
            private var held: [UInt8] = []
            private var heldStart = 0
            private var run: [UInt8] = []
            private var reasoningUTF8 = 0
            private var answerUTF8 = 0

            private(set) var reasoning = ""
            private(set) var answer = ""
            private(set) var pieces: [Piece] = []
            /// The output held a `to=self` frame.
            private(set) var reasoned = false

            /// `keepsReasoning: false` leaves `reasoning` empty, so a long
            /// `to=self` body costs no copy per step. `marksFrames: false`
            /// joins the answer frames as the buyer reads them.
            init(keepsReasoning: Bool = true, marksFrames: Bool = true) {
                self.keepsReasoning = keepsReasoning
                self.marksFrames = marksFrames
            }

            var lead: Lead {
                switch state {
                case .lead, .header(atBoundary: true): return .undecided
                default: return inReasoning ? .thinking : .answer
                }
            }

            var split: Split {
                Split(reasoning: reasoning, answer: answer, closed: !inReasoning)
            }

            mutating func feed(_ bytes: some Sequence<UInt8>) {
                for byte in bytes { feed(byte) }
                flush()
            }

            private mutating func feed(_ byte: UInt8) {
                let step = matcher.feed(byte)
                for released in step.released { read(released) }
                switch step.event {
                case .pending: break
                case .byte: read(byte)
                case .tag(let index): read(tag: index)
                }
            }

            private mutating func read(_ byte: UInt8) {
                defer { offset += 1 }
                switch state {
                case .lead:
                    hold(byte)
                    if header(held, isExplicit: false) == .invalid { releaseHeld() }
                case .header:
                    hold(byte)
                    if header(held, isExplicit: true) == .invalid { releaseHeld() }
                case .ended where MuseTagMatcher.isSpace(byte):
                    hold(byte)
                case .ended:
                    releaseHeld()
                    append(byte, at: offset)
                case .body:
                    append(byte, at: offset)
                }
            }

            private mutating func read(tag index: Int) {
                offset += matcher.tags[index].count
                switch index {
                case 0:
                    var atBoundary = true
                    switch state {
                    case .lead where header(held, isExplicit: false) != .blank:
                        releaseHeld()
                        atBoundary = false
                    case .header(atBoundary: false):
                        releaseHeld()
                        atBoundary = false
                    case .body:
                        atBoundary = false
                    default:
                        held = []
                    }
                    state = .header(atBoundary: atBoundary)
                case 1:
                    switch state {
                    case .lead:
                        switch header(held, isExplicit: false) {
                        case .blank: beginBody(recipient: "user")
                        case .complete(let recipient): beginBody(recipient: recipient)
                        case .partial, .invalid: releaseHeld()
                        }
                    case .header:
                        if case .complete(let recipient) = header(held, isExplicit: true) {
                            beginBody(recipient: recipient)
                        } else {
                            releaseHeld()
                        }
                    case .body, .ended:
                        break
                    }
                default:
                    switch state {
                    case .lead where header(held, isExplicit: false) != .blank: releaseHeld()
                    case .header(atBoundary: false): releaseHeld()
                    case .ended: return
                    default: held = []
                    }
                    // The frame is over: text before the next one is unframed.
                    flush()
                    inReasoning = false
                    betweenFrames = true
                    state = .ended
                }
            }

            private mutating func hold(_ byte: UInt8) {
                if held.isEmpty { heldStart = offset }
                held.append(byte)
            }

            /// Held text that framed nothing goes to the current recipient, or
            /// to the answer outside a frame.
            private mutating func releaseHeld() {
                for (index, byte) in held.enumerated() { append(byte, at: heldStart + index) }
                held = []
                state = .body
            }

            private mutating func beginBody(recipient: String) {
                flush()
                inReasoning = recipient == "self"
                reasoned = reasoned || inReasoning
                betweenFrames = true
                held = []
                state = .body
            }

            private mutating func append(_ byte: UInt8, at raw: Int) {
                if marksFrames, !inReasoning {
                    if betweenFrames, answerUTF8 > 0 {
                        run += Muse.frameBreakUTF8
                        answerUTF8 += Muse.frameBreakUTF8.count
                        recent = Muse.markUTF8
                    }
                    betweenFrames = false
                    recent.append(byte)
                    if recent.count > Muse.frameBreakUTF8.count { recent.removeFirst() }
                    if recent == Muse.frameBreakUTF8 {
                        // The output's own second mark: the pair is a break's.
                        dropPartialMark()
                        return
                    }
                }
                if let last = pieces.last, last.isReasoning == inReasoning, last.raw.upperBound == raw {
                    pieces[pieces.count - 1].raw = last.raw.lowerBound..<(raw + 1)
                } else {
                    pieces.append(Piece(
                        isReasoning: inReasoning, raw: raw..<(raw + 1), start: inReasoning ? reasoningUTF8 : answerUTF8))
                }
                if inReasoning { reasoningUTF8 += 1 } else { answerUTF8 += 1 }
                if !inReasoning || keepsReasoning { run.append(byte) }
            }

            /// Takes back the bytes of a mark but its last.
            private mutating func dropPartialMark() {
                let count = Muse.markUTF8.count - 1
                run.removeLast(count)
                answerUTF8 -= count
                recent = Muse.markUTF8
                let last = pieces.count - 1
                pieces[last].raw = pieces[last].raw.lowerBound..<(pieces[last].raw.upperBound - count)
                if pieces[last].raw.isEmpty { pieces.removeLast() }
            }

            private mutating func flush() {
                guard !run.isEmpty else { return }
                let text = String(decoding: run, as: UTF8.self)
                if inReasoning { reasoning += text } else { answer += text }
                run.removeAll(keepingCapacity: true)
            }

            /// Settles what the text's end leaves undecided.
            mutating func finish() {
                for byte in Array(matcher.held) { read(byte) }
                matcher = Self.newMatcher
                switch state {
                case .lead:
                    // `to=…` can only be a header the end cut.
                    let rest = held[...].drop(while: MuseTagMatcher.isSpace)
                    if rest.starts(with: Array("to=".utf8)) { held = [] } else { releaseHeld() }
                case .header(atBoundary: false):
                    releaseHeld()
                case .header, .ended:
                    held = []
                case .body:
                    break
                }
                flush()
            }
        }

        /// The whole text.
        static func finished(_ text: String, keepsReasoning: Bool = true, marksFrames: Bool = true) -> Scan {
            var scan = Scan(keepsReasoning: keepsReasoning, marksFrames: marksFrames)
            scan.feed(text.utf8)
            scan.finish()
            return scan
        }

        static func split(_ text: String) -> Split { finished(text).split }

        /// Incremental twin: `IncrementalMuseReasoningSplit`.
        static func splitStreamingPrefix(_ text: String) -> Split {
            var scan = Scan()
            scan.feed(text.utf8)
            return scan.split
        }

        static func reasoned(_ text: String) -> Bool { finished(text, keepsReasoning: false).reasoned }

        /// Decided by the first header, so this reads a short prefix.
        static func lead(_ text: String) -> Lead {
            var scan = Scan()
            for byte in text.utf8 {
                scan.feed(CollectionOfOne(byte))
                if scan.lead != .undecided { break }
            }
            return scan.lead
        }

        struct RequestStop: Equatable {
            /// UTF-8 offset in the output, framing included.
            let offset: Int
            let stop: String
        }

        /// The earliest buyer request stop in the answer of a finished text.
        static func requestStop(in text: String, requestStops: [String]) -> RequestStop? {
            requestStop(in: finished(text, keepsReasoning: false, marksFrames: false), requestStops: requestStops, searched: 0)
        }

        /// `searched`: no stop starts before this offset of the answer.
        fileprivate static func requestStop(in scan: Scan, requestStops: [String], searched: Int) -> RequestStop? {
            let answer = scan.answer
            let from = IncrementalEmitterText.breakIndex(answer, atOrBefore: searched, floor: answer.startIndex)
            let window = String(answer[from...])
            guard let found = ModelRuntime.earliestRequestStop(in: window, requestStops: requestStops),
                  let stop = requestStops.first(where: { !$0.isEmpty && window[found...].hasPrefix($0) })
            else { return nil }
            let offset = IncrementalEmitterText.offset(answer, from) + IncrementalEmitterText.offset(window, found)
            return rawOffset(offset, in: scan).map { RequestStop(offset: $0, stop: stop) }
        }

        /// Where in the output the answer's byte `offset` was read.
        fileprivate static func rawOffset(_ offset: Int, in scan: Scan) -> Int? {
            guard let piece = scan.pieces.last(where: { !$0.isReasoning && $0.start <= offset }) else { return nil }
            return piece.raw.lowerBound + offset - piece.start
        }

        /// Tokens overlapping any `to=self` body, computed from decoded
        /// UTF-8 offsets; a token shared by two bodies counts once.
        static func reasoningTokenCount(tokenIDs: [Int], decode: ([Int]) -> String) -> Int {
            guard !tokenIDs.isEmpty else { return 0 }
            let bodies = finished(decode(tokenIDs), keepsReasoning: false).pieces.filter(\.isReasoning).map(\.raw)
            func tokens(past bytes: Int) -> Int {
                var low = 1
                var high = tokenIDs.count
                while low < high {
                    let mid = (low + high) / 2
                    if decode(Array(tokenIDs.prefix(mid))).utf8.count > bytes { high = mid } else { low = mid + 1 }
                }
                return low
            }
            var count = 0
            var counted = 0
            for body in bodies {
                let before = max(counted, tokens(past: body.lowerBound) - 1)
                let end = tokens(past: body.upperBound - 1)
                count += max(0, end - before)
                counted = max(counted, end)
            }
            return count
        }
    }
}

/// Incremental twin of `ReasoningOutput.Muse.splitStreamingPrefix`.
struct IncrementalMuseReasoningSplit {
    private let keepsReasoning: Bool
    private var cursor = MuseFeedCursor()
    private var scan: ReasoningOutput.Muse.Scan

    var restartCount: Int { cursor.restartCount }

    /// `keepsReasoning: false` gives the same `answer` and `closed` with an
    /// empty `reasoning` (the tool-stop path reads only the answer).
    init(keepsReasoning: Bool = true) {
        self.keepsReasoning = keepsReasoning
        scan = ReasoningOutput.Muse.Scan(keepsReasoning: keepsReasoning)
    }

    mutating func splitStreamingPrefix(_ text: String) -> ReasoningOutput.Split {
        var text = text
        text.makeContiguousUTF8()
        let step = cursor.advance(text)
        if step.restarted { scan = ReasoningOutput.Muse.Scan(keepsReasoning: keepsReasoning) }
        scan.feed(step.added)
        return scan.split
    }
}

/// The earliest request stop in the answer of a growing Muse output.
struct IncrementalMuseRequestStop {
    private let requestStops: [String]
    /// Longer than any stop in any canonically equivalent spelling.
    private let overlap: Int
    private var cursor = MuseFeedCursor()
    private var scan = ReasoningOutput.Muse.Scan(keepsReasoning: false, marksFrames: false)
    private var searched = 0
    private var found: ReasoningOutput.Muse.RequestStop?
    /// Where in the output an answer tail starts that may still become a
    /// request stop, after the last `find`.
    private(set) var candidateStart: Int?

    init(requestStops: [String]) {
        self.requestStops = requestStops
        overlap = 4 * (requestStops.map(\.utf8.count).max() ?? 0) + 16
    }

    mutating func find(in text: String) -> ReasoningOutput.Muse.RequestStop? {
        var text = text
        text.makeContiguousUTF8()
        let step = cursor.advance(text)
        if step.restarted {
            scan = ReasoningOutput.Muse.Scan(keepsReasoning: false, marksFrames: false)
            searched = 0
            found = nil
        }
        scan.feed(step.added)
        if found == nil {
            found = ReasoningOutput.Muse.requestStop(in: scan, requestStops: requestStops, searched: searched)
            searched = max(0, scan.answer.utf8.count - overlap)
        }
        candidateStart = nil
        if found == nil, !scan.answer.isEmpty {
            let answer = scan.answer
            let from = IncrementalEmitterText.breakIndex(answer, atOrBefore: searched, floor: answer.startIndex)
            let window = String(answer[from...])
            let kept = ModelRuntime.withoutStopCandidatePrefixTail(window, candidates: requestStops)
            if kept.utf8.count < window.utf8.count {
                candidateStart = ReasoningOutput.Muse.rawOffset(
                    IncrementalEmitterText.offset(answer, from) + kept.utf8.count, in: scan)
            }
        }
        return found
    }
}
