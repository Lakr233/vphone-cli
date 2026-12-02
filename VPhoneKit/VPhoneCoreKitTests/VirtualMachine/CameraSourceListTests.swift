import Testing
@testable import VPhoneCoreKit

struct CameraSourceListTests {
    private let pattern = VPhoneCameraSource(kind: .testPattern)
    private let video = VPhoneCameraSource(kind: .videoFile, videoPath: "/tmp/a.mov")
    private let camera = VPhoneCameraSource(kind: .systemCamera, cameraDeviceID: "cam", rotation: 1)

    /// (front, back) for each source.
    private func sides(_ list: VPhoneCameraSourceList) -> [[Bool]] {
        list.sources.map { [$0.front, $0.back] }
    }

    private func threeSources() -> VPhoneCameraSourceList {
        var list = VPhoneCameraSourceList()
        list.add(pattern)
        list.add(video)
        list.add(camera)
        return list
    }

    @Test func `the first source gets both sides and later ones none`() {
        var list = VPhoneCameraSourceList()
        list.add(VPhoneCameraSource(kind: .testPattern, front: false, back: false))
        #expect(sides(list) == [[true, true]])
        list.add(VPhoneCameraSource(kind: .videoFile, videoPath: "/tmp/a.mov", front: true, back: true))
        #expect(sides(list) == [[true, true], [false, false]])
    }

    @Test func `assigning a side moves it from whichever source had it`() {
        var list = threeSources()
        list.assign(.front, to: 1)
        #expect(sides(list) == [[false, true], [true, false], [false, false]])
        list.assign(.back, to: 2)
        #expect(sides(list) == [[false, false], [true, false], [false, true]])
        list.assign(.front, to: 2)
        #expect(sides(list) == [[false, false], [false, false], [true, true]])
    }

    @Test func `assigning a side the source already has changes nothing`() {
        var list = threeSources()
        list.assign(.front, to: 1)
        let before = list
        list.assign(.front, to: 1)
        #expect(list == before)
    }

    @Test func `assigning out of range changes nothing`() {
        var list = threeSources()
        let before = list
        list.assign(.back, to: 3)
        list.assign(.front, to: -1)
        #expect(list == before)
    }

    @Test func `removing a source moves its sides to the first remaining`() {
        var list = threeSources()
        list.assign(.front, to: 2)
        list.remove(at: 2)
        #expect(sides(list) == [[true, true], [false, false]])

        list.assign(.back, to: 1)
        list.remove(at: 0)
        #expect(sides(list) == [[true, true]])
        #expect(list.sources[0].kind == .videoFile)
    }

    @Test func `removing a source without sides keeps the others`() {
        var list = threeSources()
        list.remove(at: 1)
        #expect(sides(list) == [[true, true], [false, false]])
        #expect(list.sources.map(\.kind) == [.testPattern, .systemCamera])
    }

    @Test func `removing the last source leaves none`() {
        var list = VPhoneCameraSourceList()
        list.add(pattern)
        list.remove(at: 0)
        #expect(list.sources.isEmpty)
    }

    @Test func `removing out of range changes nothing`() {
        var list = threeSources()
        let before = list
        list.remove(at: 5)
        #expect(list == before)
    }

    @Test func `init gives each side to the first source holding it`() {
        let list = VPhoneCameraSourceList([
            VPhoneCameraSource(kind: .testPattern, front: false, back: true),
            VPhoneCameraSource(kind: .videoFile, videoPath: "/a", front: true, back: true),
            VPhoneCameraSource(kind: .systemCamera, front: true, back: false),
        ])
        #expect(sides(list) == [[false, true], [true, false], [false, false]])
    }

    @Test func `init gives an unheld side to the first source`() {
        let list = VPhoneCameraSourceList([
            VPhoneCameraSource(kind: .testPattern),
            VPhoneCameraSource(kind: .videoFile, videoPath: "/a", front: true),
        ])
        #expect(sides(list) == [[false, true], [true, false]])
    }

    @Test func `init with no sources leaves none`() {
        #expect(VPhoneCameraSourceList([]).sources.isEmpty)
    }

    @Test func `cams lists the sides back first`() {
        #expect(VPhoneCameraSource(kind: .testPattern, front: true).cams == [1])
        #expect(VPhoneCameraSource(kind: .testPattern, back: true).cams == [0])
        #expect(VPhoneCameraSource(kind: .testPattern, front: true, back: true).cams == [0, 1])
        #expect(VPhoneCameraSource(kind: .testPattern).cams == [])
    }

    @Test func `only sources holding a side have cams`() {
        var list = threeSources()
        list.assign(.front, to: 1)
        #expect(list.sources.map(\.cams) == [[0], [1], []])
    }
}
