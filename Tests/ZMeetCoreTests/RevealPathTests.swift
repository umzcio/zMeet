import Foundation
import Testing
@testable import ZMeetCore

private func session(note: String? = nil, transcript: String? = nil, audio: String = "/m/2026-11-30 Standup/audio.m4a") -> MeetingSession {
    MeetingSession(id: "1", title: "Standup", sourceApp: nil, startedAt: Date(), endedAt: nil,
                   status: .recorded, audioPath: audio, transcriptPath: transcript, notePath: note,
                   recorderLogPath: nil, errorMessage: nil)
}

@Test func revealPrefersTheNoteWhenItExists() {
    let s = session(note: "/m/x/note.md", transcript: "/m/x/transcript.md")
    #expect(s.revealPath(fileExists: { _ in true }) == "/m/x/note.md")
}

@Test func revealFallsBackWhileTheMeetingIsStillProcessing() {
    // No note yet: the transcript, then the audio, then the meeting folder.
    let existing: Set<String> = ["/m/x/transcript.md", "/m/2026-11-30 Standup/audio.m4a", "/m/2026-11-30 Standup"]
    #expect(session(transcript: "/m/x/transcript.md").revealPath(fileExists: existing.contains) == "/m/x/transcript.md")
    #expect(session().revealPath(fileExists: existing.contains) == "/m/2026-11-30 Standup/audio.m4a")
    #expect(session().revealPath(fileExists: { $0 == "/m/2026-11-30 Standup" }) == "/m/2026-11-30 Standup")
}

@Test func revealSkipsPathsThatAreRecordedButMissing() {
    let s = session(note: "/m/x/deleted-note.md")
    #expect(s.revealPath(fileExists: { $0 == "/m/2026-11-30 Standup/audio.m4a" }) == "/m/2026-11-30 Standup/audio.m4a")
    #expect(s.revealPath(fileExists: { _ in false }) == nil)
}
