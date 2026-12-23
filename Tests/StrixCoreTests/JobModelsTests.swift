import Foundation
import Testing
@testable import StrixCore

/// Unfinished jobs are saved and restored across launches (UserDefaults "pendingJobs").
/// If the saved format changes by accident, an update would silently drop everyone's queue.
@Suite("Job models")
struct JobModelsTests {
    @Test(arguments: [
        JobKind.transcribe(translateAfter: true),
        .transcribe(translateAfter: false),
        .translate(subtitlePath: "/v/a.ja.srt", sourceLang: "ja"),
        .cutAds,
    ])
    func roundTripsEveryKind(_ kind: JobKind) throws {
        var job = Job(videoID: 42, title: "영상", kind: kind)
        job.state = .paused
        job.progress = 0.4
        job.engineCategory = .aiTranslate
        job.engineBadge = "gpt"
        let back = try JSONDecoder().decode(Job.self, from: JSONEncoder().encode(job))
        #expect(back == job)
    }

    /// A job saved by the current version, written out by hand: decoding it must keep working.
    @Test func decodesSavedQueueFormat() throws {
        let saved = #"""
        [{"id":"6F1A0B6E-2C1D-4E8A-9B7C-0D1E2F3A4B5C","videoID":7,"title":"강의 1","kind":{"transcribe":{"translateAfter":true}},
          "state":"running","progress":0.25,"message":"음성 인식 중"},
         {"id":"0A1B2C3D-4E5F-4061-8728-394A5B6C7D8E","videoID":8,"title":"강의 2","kind":{"translate":{"subtitlePath":"/v/b.ko.srt","sourceLang":"ko"}},
          "state":"queued","progress":0,"message":"","note":"메모","engineCategory":"onDeviceTranslate"},
         {"id":"1B2C3D4E-5F60-4718-8293-A4B5C6D7E8F9","videoID":9,"title":"광고","kind":{"cutAds":{}},
          "state":"failed","progress":1,"message":"","error":"오류"}]
        """#
        let jobs = try JSONDecoder().decode([Job].self, from: Data(saved.utf8))
        #expect(jobs.count == 3)
        #expect(jobs[0].kind == .transcribe(translateAfter: true))
        #expect(jobs[0].state == .running)
        #expect(jobs[1].kind == .translate(subtitlePath: "/v/b.ko.srt", sourceLang: "ko"))
        #expect(jobs[1].note == "메모")
        #expect(jobs[1].engineCategory == .onDeviceTranslate)
        #expect(jobs[2].kind == .cutAds)
        #expect(jobs[2].error == "오류")
    }

    @Test func activeStates() {
        #expect(JobState.queued.isActive && JobState.running.isActive && JobState.paused.isActive)
        #expect(!JobState.done.isActive && !JobState.failed.isActive && !JobState.cancelled.isActive)
    }

    @Test func categoryFollowsKindUnlessSet() {
        #expect(Job(videoID: 1, title: "", kind: .transcribe(translateAfter: false)).effectiveCategory == .transcribe)
        #expect(Job(videoID: 1, title: "", kind: .translate(subtitlePath: "", sourceLang: "")).effectiveCategory == .onDeviceTranslate)
        #expect(Job(videoID: 1, title: "", kind: .cutAds).effectiveCategory == .cutAds)
        var ai = Job(videoID: 1, title: "", kind: .translate(subtitlePath: "", sourceLang: ""))
        ai.engineCategory = .aiTranslate
        #expect(ai.effectiveCategory == .aiTranslate)
    }

    @Test func displayOrderPutsWorkFirstAndNewestFinishedNext() {
        func job(_ t: String, _ s: JobState) -> Job { var j = Job(videoID: 1, title: t, kind: .cutAds); j.state = s; return j }
        let list = [job("done1", .done), job("q1", .queued), job("run", .running), job("failed", .failed),
                    job("q2", .queued), job("paused", .paused)]
        #expect(JobOrdering.displayOrder(list).map(\.title) == ["run", "paused", "q1", "q2", "failed", "done1"])
    }
}
