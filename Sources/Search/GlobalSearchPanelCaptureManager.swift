import Foundation

@MainActor
final class GlobalSearchPanelCaptureManager {
    private let markdownCaptureDebounceMilliseconds = 250
    private let indexProvider: () async -> SearchIndex?
    private let cancelPanelPurge: (UUID) -> Void

    private var markdownCaptureTimers: [UUID: DispatchSourceTimer] = [:]
    private var markdownCaptureTasks: [UUID: Task<Void, Never>] = [:]
    private var markdownCaptureTaskIDs: [UUID: UUID] = [:]
    /// Last indexed scrollback fingerprint per terminal panel, to skip
    /// unchanged re-captures across palette opens. Internal so tests can
    /// stand in for a scrollback capture.
    var terminalCaptureFingerprints: [UUID: UInt64] = [:]
    /// Terminal panels with a refresh in flight. `cancelCaptures` bumps the
    /// generation, and a refresh that sees it moved after an await writes no
    /// document or state back for a pane that closed under it.
    private var terminalRefreshEpochs: [UUID: TerminalRefreshEpoch] = [:]

    private struct TerminalRefreshEpoch {
        var generation = 0
        var inFlight = 0
    }

    init(
        indexProvider: @escaping () async -> SearchIndex?,
        cancelPanelPurge: @escaping (UUID) -> Void
    ) {
        self.indexProvider = indexProvider
        self.cancelPanelPurge = cancelPanelPurge
    }

    func refreshPanelContent(for context: GlobalSearchPanelContext, index: SearchIndex) async {
        if context.panel.panelType == .terminal {
            await refreshTerminalContent(for: context, index: index)
        }
    }

    private func refreshTerminalContent(for context: GlobalSearchPanelContext, index: SearchIndex) async {
        let panelID = context.panelID
        let generation = beginTerminalRefresh(forPanelID: panelID)
        defer { endTerminalRefresh(forPanelID: panelID) }

        guard isCurrentTerminalRefresh(panelID, generation: generation),
              let terminalPanel = context.panel as? TerminalPanel else {
            return
        }
        await indexTerminalPanel(terminalPanel, context: context, index: index, generation: generation)
    }

    private func beginTerminalRefresh(forPanelID panelID: UUID) -> Int {
        var epoch = terminalRefreshEpochs[panelID] ?? TerminalRefreshEpoch()
        epoch.inFlight += 1
        terminalRefreshEpochs[panelID] = epoch
        return epoch.generation
    }

    private func endTerminalRefresh(forPanelID panelID: UUID) {
        guard var epoch = terminalRefreshEpochs[panelID] else { return }
        epoch.inFlight -= 1
        terminalRefreshEpochs[panelID] = epoch.inFlight > 0 ? epoch : nil
    }

    /// Whether a terminal refresh may still write: its task isn't cancelled
    /// and the panel's captures weren't cancelled since it began.
    private func isCurrentTerminalRefresh(_ panelID: UUID, generation: Int) -> Bool {
        !Task.isCancelled && terminalRefreshEpochs[panelID]?.generation == generation
    }

    /// Drops transcript readers for sessions no panel indexes anymore.
    func pruneAgentSessionReaders() async {}

    func cancelCaptures(forPanelID panelID: UUID) {
        cancelMarkdownCapture(forPanelID: panelID)
        terminalCaptureFingerprints[panelID] = nil
        terminalRefreshEpochs[panelID]?.generation += 1
    }

    private func cancelMarkdownCapture(forPanelID panelID: UUID) {
        markdownCaptureTimers[panelID]?.cancel()
        markdownCaptureTimers[panelID] = nil
        markdownCaptureTasks[panelID]?.cancel()
        markdownCaptureTasks[panelID] = nil
        markdownCaptureTaskIDs[panelID] = nil
    }

    private func makeDebounceTimer(
        milliseconds: Int,
        handler: @escaping () -> Void
    ) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(milliseconds), leeway: .milliseconds(25))
        timer.setEventHandler(handler: handler)
        return timer
    }

    /// Indexes a live terminal's scrollback.
    ///
    /// Reads through `boundedScreenTailVT`: Ghostty applies the row and byte
    /// bounds before anything crosses the FFI, and the read itself runs on the
    /// teardown coordinator, so a 50 MB scrollback (the configured default)
    /// never lands on the main actor — the failure mode issue #5757 fixed for
    /// `surface.read_text`. Sanitizing and hashing then run off-main too.
    private func indexTerminalPanel(
        _ panel: TerminalPanel,
        context: GlobalSearchPanelContext,
        index: SearchIndex,
        generation: Int
    ) async {
        let panelID = context.panelID
        let capturedVT = await panel.surface.boundedScreenTailVT(
            maxRows: GlobalSearchIndexingLimits.maxTerminalCaptureRows,
            maxBytes: GlobalSearchIndexingLimits.maxTerminalCaptureVTBytes
        )
        guard isCurrentTerminalRefresh(panelID, generation: generation) else { return }
        guard let capturedVT else {
            // No snapshot available (hibernated or torn down): keep whatever is
            // indexed, since the hit still routes to the panel. close() purges.
            return
        }

        let prepared = await Task.detached(priority: .utility) {
            let text = GlobalSearchTerminalText.strippedVT(capturedVT)
            return (text: text, fingerprint: GlobalSearchTerminalText.fingerprint(text))
        }.value
        guard isCurrentTerminalRefresh(panelID, generation: generation) else { return }
        guard terminalCaptureFingerprints[panelID] != prepared.fingerprint else { return }

        guard let document = GlobalSearchDocuments.terminalDocument(for: context, text: prepared.text) else {
            terminalCaptureFingerprints[panelID] = nil
            await purgeTerminalDocument(forPanelID: panelID, index: index)
            return
        }

        do {
            try await index.upsert(document)
            guard isCurrentTerminalRefresh(panelID, generation: generation) else { return }
            terminalCaptureFingerprints[panelID] = prepared.fingerprint
        } catch {
#if DEBUG
            cmuxDebugLog("globalSearch.terminal.upsert failed panel=\(panelID.uuidString.prefix(5)) error=\(error.localizedDescription)")
#endif
        }
    }

    /// Indexes an open agent session's transcript in place of the pane's
    private func purgeTerminalDocument(forPanelID panelID: UUID, index: SearchIndex) async {
        let documentID = SearchIndexDocument.panelStableID(panelID: panelID, kind: .terminal)
        do {
            try await index.deleteDocument(id: documentID)
        } catch {
#if DEBUG
            cmuxDebugLog("globalSearch.terminal.purge failed panel=\(panelID.uuidString.prefix(5)) error=\(error.localizedDescription)")
#endif
        }
    }

    private func purgeMarkdownDocument(forPanelID panelID: UUID, index: SearchIndex) async {
        let documentID = SearchIndexDocument.panelStableID(panelID: panelID, kind: .markdown)
        do {
            try await index.deleteDocument(id: documentID)
        } catch {
#if DEBUG
            cmuxDebugLog("globalSearch.markdown.purge failed panel=\(panelID.uuidString.prefix(5)) error=\(error.localizedDescription)")
#endif
        }
    }
}
