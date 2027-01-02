import Foundation
import RTCore
import RTModel
import RTStyle

/// A recognizer can revise its entire buffer, including punctuation. Only the
/// unfinished tail belongs to the active caption. Audio boundaries stay intact.
struct ReadingSegmenter {
    private(set) var key: UtteranceKey?
    private var last = ""
    private var consumed = ""
    private struct Transfer {
        let consumed: String
        let lead: String
    }
    private var carry: Transfer?
    private var lead = ""
    private var revision = -1
    private var ended = false
    private var part = 0
    private(set) var continuingTail = false

    struct Piece {
        let key: UtteranceKey
        let part: Int
        let source: String
        let sealed: Bool
        let wholeFinal: Bool
    }

    /// Match through punctuation/case changes without slicing in the middle
    /// of a Unicode character. Never use a character ratio as an audio clock.
    private func remainder(_ text: String, after prefix: String) -> String? {
        guard !prefix.isEmpty else { return text }
        if text.hasPrefix(prefix) {
            if let last = prefix.last, last.isASCII && last.isLetter,
               let next = text.dropFirst(prefix.count).first, next.isASCII && next.isLetter { return nil }
            return String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let normalized = prefix.lowercased().filter { $0.isLetter || $0.isNumber }
        guard !normalized.isEmpty else { return nil }
        var index = normalized.startIndex
        for i in text.indices where text[i].isLetter || text[i].isNumber {
            guard String(text[i]).lowercased() == String(normalized[index]) else { return nil }
            index = normalized.index(after: index)
            if index == normalized.endIndex {
                if text[i].isASCII && text[i].isLetter,
                   let next = text[text.index(after: i)...].first, next.isASCII && next.isLetter { return nil }
                return String(text[text.index(after: i)...].drop(while: {
                    $0.isWhitespace || ".!?,;。！？，；".contains($0)
                }))
            }
        }
        return nil
    }

    /// Only used inside one ASR slot, or its explicit max-duration continuation.
    /// Locate the same consumed sentence boundary despite edits to earlier words.
    /// Do not search backwards for the last occurrence of a repeated phrase.
    private func alignedTail(_ text: String, after prefix: String) -> String? {
        if let tail = remainder(text, after: prefix) { return tail }
        let old = Array(TranslationText.normalized(prefix))
        guard old.count >= 8 else { return nil }
        let budget = min(16, old.count / 4)
        // A match must end at a real boundary, never partway through a word.
        var candidates: [(distance: Int, end: String.Index)] = []
        var letters = 0
        for i in text.indices {
            let ch = text[i]
            if ch.isLetter || ch.isNumber { letters += 1 }
            guard letters <= old.count + budget else { break }
            guard letters >= old.count - budget else { continue }
            let next = text.index(after: i)
            let punctuation = ".?!;。？！；，,：:".contains(ch)
            guard punctuation || (ch.isWhitespace && prefix.last?.isLetter == true) else { continue }
            if punctuation && ch.isASCII && next < text.endIndex && !text[next].isWhitespace { continue }
            let cost = CueText.editDistance(old, Array(TranslationText.normalized(String(text[..<next]))))
            if cost <= budget { candidates.append((cost, next)) }
        }
        guard let best = candidates.min(by: { $0.distance < $1.distance }) else { return nil }
        return text[best.end...].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    mutating func receive(_ raw: String, key incoming: UtteranceKey, meta: UtteranceMeta,
                          style: SubtitleStyle) -> [Piece] {
        let final = meta.isStableFinal
        guard !meta.isReplayCandidate, !raw.isEmpty else { return [] }
        continuingTail = false
        if let key, key.sessionID == incoming.sessionID {
            guard incoming.streamEpoch > key.streamEpoch
                || (incoming.streamEpoch == key.streamEpoch && incoming.seq >= key.seq) else { return [] }
        }
        if key != incoming {
            let continuing = key?.sessionID == incoming.sessionID && key?.origin == incoming.origin
                && key?.streamEpoch == incoming.streamEpoch && key?.seq == incoming.seq - 1
            key = incoming
            // An empty transferred prefix means that only the open row moved.
            continuingTail = continuing && carry.map { alignedTail(raw, after: $0.consumed) != nil } == true
            consumed = continuingTail ? (carry?.consumed ?? "") : ""
            lead = continuingTail ? (carry?.lead ?? "") : ""
            carry = nil
            // The display may straddle two history jobs. A translation of
            // the new job alone cannot replace such a composite row.
            part = consumed.isEmpty && lead.isEmpty ? 0 : 1
            last = ""
            ended = false
            revision = -1
        }
        guard !ended || final, meta.revision >= revision || (final && meta.revision == 0 && !ended) else { return [] }
        let text = lead + raw
        if final, meta.boundaryReason == "max_duration", last.count > text.count,
           let rest = alignedTail(last, after: text), !rest.isEmpty {
            // The acoustic cutter moved a suffix to the next seq. It has
            // already been shown. Transfer its consumed prefix only once.
            if let frozen = alignedTail(consumed, after: text) {
                carry = Transfer(consumed: frozen, lead: "")
            } else {
                // The forced audio cut falls *inside* the open reading row.
                // Keep its left side and the actual inter-word separator.
                let open = alignedTail(text, after: consumed) ?? ""
                let separator = last.dropLast(rest.count).last?.isWhitespace == true ? " " : ""
                carry = Transfer(consumed: "", lead: open.isEmpty ? "" : open + separator)
            }
            revision = meta.revision
            ended = true
            return []
        }
        let prior = last
        revision = meta.revision
        last = text
        ended = final
        var unconsumed = alignedTail(text, after: consumed)
        if unconsumed == nil {
            // A recognizer correction earlier than our frozen boundary must
            // not republish the entire paragraph. Re-anchor at its last words.
            let anchor = String(consumed.suffix(16))
            guard anchor.count >= 6, let match = text.range(of: anchor, options: .caseInsensitive) else { return [] }
            consumed = String(text[..<match.upperBound])
            unconsumed = remainder(text, after: consumed)
        }
        guard var tail = unconsumed else { return [] }
        if !consumed.isEmpty {
            consumed = String(text.dropLast(tail.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let stable = lead + (meta.stableText ?? "")
        let common = max(prior.commonPrefix(with: text).count, stable.commonPrefix(with: text).count)
        let rows = style.size.dynamicLines ? 2 : max(1, style.size.maxLines)
        let width = style.position.autoWidth ? 1 : min(1, max(0.25, style.position.maxWidthRatio))
        let limit = min(78, max(24, Int(36 * width * Double(rows) * 26 / max(12, style.size.fontSize))))
        var result: [Piece] = []
        while !tail.isEmpty {
            let confirmed = final ? tail.count : max(0, common - (text.count - tail.count))
            let turn = meta.turnPrefix.flatMap { prefix -> String.Index? in
                guard let suffix = remainder(text, after: lead + prefix), !suffix.isEmpty, suffix.count < tail.count else { return nil }
                return tail.index(tail.endIndex, offsetBy: -suffix.count)
            }
            let boundary = CaptionBoundary.cut(tail, limit: limit, confirmed: confirmed, turn: turn)
            let cut = boundary ?? tail.endIndex
            let source = String(tail[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !source.isEmpty {
                result.append(Piece(key: incoming, part: part, source: source, sealed: final || boundary != nil,
                                    wholeFinal: final && part == 0 && boundary == nil))
            }
            guard boundary != nil else { break }
            tail = String(tail[cut...]).trimmingCharacters(in: .whitespacesAndNewlines)
            consumed = String(text.dropLast(tail.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            part += 1
        }
        return result
    }
}

/// The reader owns live rendering only. The ordered final queue owns history,
/// speech, review and retries. They share the recognizer's identity, never a row index.
@MainActor
final class CaptionReader {
    private final class Row {
        let id: Int
        var piece: ReadingSegmenter.Piece
        var revision = 1
        var requested = 0
        var target = ""
        var translatedSource = ""
        var visibleAt: Double?
        var readableAt: Double?
        var protectUntil = 0.0
        var expires = 0.0
        var enqueued = 0.0
        var isFinal = false

        init(id: Int, piece: ReadingSegmenter.Piece) {
            self.id = id
            self.piece = piece
        }

        var source: String { piece.source }
        // Pending edits are private until a corresponding translation is ready.
        // A shorter or rewritten source must never share a frame with the old translation.
        func displaySource(showTarget: Bool) -> String {
            guard showTarget, !target.isEmpty,
                  !CueText.canExtendPreview(from: translatedSource, to: source) else { return source }
            return translatedSource
        }
        var needsTranslation: Bool { translatedSource != source || target.isEmpty }
        var provisional: Bool { !isFinal && !(piece.sealed && !target.isEmpty && translatedSource == source) }
        var key: UtteranceKey { piece.key }
    }

    private final class Track {
        var segmenter = ReadingSegmenter()
        var lastRetired: ReadingSegmenter.Piece?
        var visible: [Row] = []
        var waiting: [Row] = []
        var worker: Task<Void, Never>?
        var workingID: Int?
        var rows: [Row] { visible + waiting }
    }

    private unowned let stage: SubtitleStage
    private weak var dispatcher: TranslationDispatcher?
    private var tracks: [CaptureSourceTag?: Track] = [:]
    private var serial = 0
    private var wake: Task<Void, Never>?
    private var route = ""
    private(set) var skipped = 0
    var active: Bool { !tracks.isEmpty }
    private var style: SubtitleStyle { stage.styleStore.style }
    private var now: Double { stage.clock.now() }

    init(stage: SubtitleStage, dispatcher: TranslationDispatcher) {
        self.stage = stage
        self.dispatcher = dispatcher
    }

    func reset() {
        wake?.cancel()
        wake = nil
        for track in tracks.values {
            track.worker?.cancel()
            if let id = track.workingID { dispatcher?.cancelReadingPreview(id) }
        }
        tracks.removeAll()
        skipped = 0
        stage.showReading(OverlayContent(), lanes: [:], shownFor: 0)
    }

    func receive(_ source: String, key: UtteranceKey, meta: UtteranceMeta) {
        guard let dispatcher, !meta.isReplayCandidate else { return }
        dispatcher.syncRouteIfNeeded()
        let signature = dispatcher.currentRouteSignature()
        if active && (route != signature || (key.origin == nil) != tracks.keys.contains(nil)) { reset() }
        if let existing = tracks[key.origin], let epoch = existing.segmenter.key?.streamEpoch,
           key.streamEpoch > epoch {
            // Cancel outstanding draft work across backend/gap changes.
            existing.worker?.cancel()
            if let id = existing.workingID { dispatcher.cancelReadingPreview(id) }
            existing.worker = nil
            existing.workingID = nil
            existing.waiting.removeAll()
            // The old audio no longer accepts edits, but keep its readable
            // rows until the new stream has a replacement.
            for row in existing.visible { row.requested = row.revision }
        }
        route = signature
        let track = tracks[key.origin] ?? Track()
        tracks[key.origin] = track
        let pieces = track.segmenter.receive(source, key: key, meta: meta, style: style)
        for (index, piece) in pieces.enumerated() {
            if let retired = track.lastRetired, retired.key == piece.key,
               retired.part == piece.part, retired.source == piece.source { continue }
            let row: Row
            let current = track.rows.last
            let previousSource = current?.source
            let reissued = current.map { prior -> Bool in
                guard !prior.piece.sealed, !piece.sealed, prior.source == piece.source,
                      prior.key.sessionID == key.sessionID, prior.key.streamEpoch == key.streamEpoch,
                      prior.key.seq + 1 == key.seq else { return false }
                // A slot rollover can reissue the open decode with an adjacent
                // timestamp. Allow one capture block of jitter, never a settled repeat.
                return prior.key.overlapsAudio(key) || (0..<200).contains(key.audioStartMs - prior.key.audioEndMs)
            } ?? false
            let handoff = index == 0 && track.segmenter.continuingTail &&
                current.map { $0.key.seq + 1 == key.seq && !$0.piece.sealed } == true
            if let current, handoff || reissued || (current.key == piece.key && current.piece.part == piece.part) {
                if current.isFinal, current.visibleAt != nil, current.source != piece.source { continue }
                row = current
                if row.source != piece.source {
                    row.revision += 1
                    // Keep the last aligned pair for both target-only and bilingual displays.
                    // New results replace it in a single OverlayContent publication.
                    row.isFinal = false
                }
                row.piece = piece
            } else {
                serial -= 1   // negative IDs are reserved for reading segments, separate from history jobs
                row = Row(id: serial, piece: piece)
                row.enqueued = now
                RuntimeClock.trace("reading: accepted id=\(row.id) seq=\(row.key.seq) part=\(row.piece.part) origin=\(row.key.origin?.rawValue ?? "single") endMs=\(meta.globalAudioEndMs)")
                // Preserve short bursts in order. During sustained overload
                // discard a superseded preview before a waiting settled row.
                if track.waiting.count >= 3 {
                    let i = track.waiting.firstIndex { !$0.piece.sealed } ?? 0
                    let replaced = track.waiting.remove(at: i)
                    skipped += 1
                    RuntimeClock.trace("reading: overload coalesced id=\(replaced.id) total=\(skipped)")
                }
                track.waiting.append(row)
            }
            if style.showTarget, row.needsTranslation, let cached = dispatcher.cachedTranslation(for: piece.source, exactOnly: true),
               TranslationText.isUsableTranslation(source: piece.source, target: cached, targetLocale: stage.settings.targetLocale) {
                row.target = cached
                row.translatedSource = piece.source
                row.requested = row.revision
            }
            if row.visibleAt != nil, previousSource != piece.source && (!style.showTarget || row.target.isEmpty || !row.needsTranslation) {
                time(row)
            }
            promote(track)
        }
        refresh()
    }

    func complete(_ key: UtteranceKey?, source: String, target: String) {
        guard let key, let track = tracks[key.origin], track.segmenter.key?.streamEpoch == key.streamEpoch,
              route == dispatcher?.currentRouteSignature(),
              let row = track.rows.last(where: { $0.key == key && $0.source == source && $0.piece.wholeFinal }),
              TranslationText.isUsableTranslation(source: source, target: target, targetLocale: stage.settings.targetLocale) else { return }
        // A settled translation can fill an empty slot. Never rewrite the
        // translation of a frozen source already being read.
        if row.needsTranslation {
            row.target = target
            row.translatedSource = source
            if row.visibleAt != nil { time(row) }
        }
        row.isFinal = row.target == target
        refresh()
    }

    private func time(_ row: Row) {
        let t = now
        let firstFrame = row.visibleAt == nil
        if firstFrame { row.visibleAt = t }
        let text = style.showTarget ? row.target : (style.showSource ? row.source : "")
        if !text.isEmpty {
            row.readableAt = t
            // A short fade must not consume the reading budget.
            let fade = style.transition.mode == .fade && firstFrame ? style.transition.clampedDuration : 0
            let seconds = max(1.2, style.minimumCutSeconds(target: row.target, source: row.source)) + fade
            row.protectUntil = t + seconds
            RuntimeClock.trace("reading: readable id=\(row.id) rev=\(row.revision) chars=\(text.count) min=\(seconds)")
        } else {
            row.protectUntil = max(row.protectUntil, t + 1.5)
        }
        row.expires = max(row.protectUntil, t + style.holdSeconds(target: row.target, source: row.source))
    }

    private func promote(_ track: Track) {
        if style.showTarget && !style.showSource {
            while let first = track.waiting.first, first.target.isEmpty,
                  now - first.enqueued >= 2.4, track.waiting.dropFirst().contains(where: { !$0.target.isEmpty }) {
                track.waiting.removeFirst()
                skipped += 1
                RuntimeClock.trace("reading: missing translation id=\(first.id) total=\(skipped)")
            }
        }
        guard let next = track.waiting.first else { return }
        if style.showTarget && !style.showSource && next.target.isEmpty { return }
        let capacity = next.key.origin == nil && style.hold.keepPrevious && style.transition.mode == .fade ? 2 : 1
        while track.visible.count >= capacity, let oldest = track.visible.first {
            guard oldest.protectUntil <= now else { return }
            retire(oldest, in: track)
            track.visible.removeFirst()
        }
        track.waiting.removeFirst()
        time(next)
        track.visible.append(next)
        RuntimeClock.trace("reading: source id=\(next.id) seq=\(next.key.seq) part=\(next.piece.part) chars=\(next.source.count)")
    }

    private func retire(_ row: Row, in track: Track) {
        track.lastRetired = row.piece
        let duration = row.readableAt.map { now - $0 } ?? 0
        RuntimeClock.trace(String(format: "reading: retire id=%d readable=%.3f translated=%d",
                                  row.id, duration, row.target.isEmpty ? 0 : 1))
    }

    /// One running translation per audio source. Pending work is derived from
    /// the bounded screen, so intermediate revisions cannot accumulate.
    private func schedule(_ track: Track) {
        guard let dispatcher, !dispatcher.animProbeActive, route == dispatcher.currentRouteSignature() else { return }
        if let id = track.workingID, !style.showTarget || !track.rows.contains(where: { $0.id == id }) {
            if let row = track.rows.first(where: { $0.id == id }) {
                row.revision += 1 // Reopening the display must not reuse a cancelled job.
            }
            track.worker?.cancel()
            dispatcher.cancelReadingPreview(id)
            track.worker = nil
            track.workingID = nil
        }
        guard style.showTarget, track.worker == nil else { return }
        let rows = track.rows
        let jobs = rows.filter {
            !$0.isFinal && !$0.piece.wholeFinal && $0.revision > $0.requested && $0.needsTranslation
        }
        guard let row = jobs.first(where: { $0.visibleAt != nil }) ?? jobs.first else { return }
        let text = row.source, id = row.id, revision = row.revision
        row.requested = revision
        track.workingID = id
        let signature = route
        track.worker = Task { @MainActor [weak self, weak track, weak row, weak dispatcher] in
            guard let dispatcher, !Task.isCancelled else { return }
            // Several decodes can arrive on the same main-actor turn. If the
            // row has already moved on, let the scheduler pick the latest
            // text before occupying a model slot. No debounce on a lone row.
            guard row?.revision == revision, row?.needsTranslation == true,
                  row?.piece.wholeFinal == false, self?.style.showTarget == true else {
                if let track, track.workingID == id {
                    track.worker = nil
                    track.workingID = nil
                    self?.refresh()
                }
                return
            }
            let result = await dispatcher.translatePreview(source: text, sentenceID: id, revision: revision)
            guard let self, let track, !Task.isCancelled, track.workingID == id else { return }
            track.worker = nil
            track.workingID = nil
            guard signature == dispatcher.currentRouteSignature() else { return }
            if let row, result.isDisplayable, !row.isFinal,
               track.rows.contains(where: { $0 === row }),
               row.revision == revision || (row.target.isEmpty && !row.piece.sealed && CueText.canExtendPreview(from: text, to: row.source)) {
                let changed = row.target != result.text || row.translatedSource != text
                row.target = result.text
                row.translatedSource = text
                if changed, row.visibleAt != nil { self.time(row) }
                RuntimeClock.trace("reading: translation id=\(id) rev=\(revision) route=\(result.route.rawValue)")
            }
            self.refresh()
        }
    }

    func refresh() {
        guard active else { return }
        wake?.cancel()
        var deadline: Double?
        var lanes: [CaptureSourceTag: LaneCaption] = [:]
        var shown: [Row] = []
        for (origin, track) in tracks {
            promote(track)
            let waitingForTarget = style.showTarget && !style.showSource && track.waiting.first?.target.isEmpty == true
            let timeout = (track.waiting.first?.enqueued ?? 0) + 2.4
            let keepingLast = waitingForTarget && timeout > now
            while let row = track.visible.first, row.expires <= now, !(keepingLast && track.visible.count == 1) {
                retire(row, in: track)
                track.visible.removeFirst()
            }
            schedule(track)
            if let first = track.visible.first {
                let due = track.waiting.isEmpty || waitingForTarget ? first.expires : first.protectUntil
                if !keepingLast || track.visible.count > 1 { deadline = min(deadline ?? due, due) }
            }
            if keepingLast { deadline = min(deadline ?? timeout, timeout) }
            if let origin, let row = track.visible.last {
                lanes[origin] = LaneCaption(source: row.displaySource(showTarget: style.showTarget), target: row.target, provisional: row.provisional,
                                            sentenceID: row.id, revision: row.revision, targetLocale: stage.settings.targetLocale)
            }
            shown.append(contentsOf: track.visible)
        }
        shown.sort { $0.id > $1.id }
        let current = shown.popLast()
        let old = style.hold.keepPrevious ? shown.last : nil
        var content = OverlayContent(target: current?.target ?? "", source: current?.displaySource(showTarget: style.showTarget) ?? "",
                                     targetIsProvisional: current?.provisional ?? false,
                                     previousTarget: old?.target ?? "", previousSource: old?.displaySource(showTarget: style.showTarget) ?? "",
                                     previousProvisional: old?.provisional ?? false,
                                     origin: current?.key.origin, previousOrigin: old?.key.origin,
                                     utteranceKey: current?.key, previousUtteranceKey: old?.key)
        // The reading clock still starts on promotion. A short burst can be
        // followed live without evicting either protected pair or skipping FIFO.
        if style.showSource, current != nil {
            content.pendingSources = tracks.values.flatMap(\.waiting).sorted { $0.id > $1.id }.map {
                OverlayContent.PendingSource(id: $0.id, source: $0.source, origin: $0.key.origin)
            }
        }
        content.readingID = current?.id
        content.previousReadingID = old?.id
        let shownFor = old?.readableAt.map { max(0, now - $0) } ?? 0
        stage.showReading(content, lanes: lanes, shownFor: shownFor)
        if let deadline {
            let delay = max(0.01, deadline - now)
            wake = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.refresh()
            }
        }
    }
}
