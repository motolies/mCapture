import AppKit
@preconcurrency import ScreenCaptureKit
import MCaptureCore

/// 디스플레이 하나를 캡처한 결과
struct ScreenShot {
    let screen: NSScreen
    let image: CGImage

    /// 이미지 픽셀 / 논리 포인트
    var scale: CGFloat {
        CGFloat(image.width) / max(screen.frame.width, 1)
    }
}

enum CaptureError: LocalizedError {
    case noDisplay
    case windowNotFound
    case overlayFilterUnavailable

    var errorDescription: String? {
        switch self {
        case .noDisplay: "캡처할 디스플레이를 찾지 못했습니다."
        case .windowNotFound: "창을 찾지 못했습니다. 이미 닫혔을 수 있습니다."
        case .overlayFilterUnavailable: "선택 화면을 제외하는 캡처 필터를 준비하지 못했습니다."
        }
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// 마우스 커서가 있는 화면
    static var underMouse: NSScreen? {
        let location = NSEvent.mouseLocation
        return screens.first { NSMouseInRect(location, $0.frame, false) } ?? main
    }
}

/// ScreenCaptureKit으로 디스플레이 전체를 네이티브 해상도로 캡처한다
@MainActor
enum ScreenCapturer {
    // 화면 이미지는 보관하지 않는다. 두 필터를 함께 준비해 옵션 변경도 재조회 없이 반영한다.
    private struct DisplayFilters {
        let includingApp: SCContentFilter
        let excludingApp: SCContentFilter
    }
    private static var displayFilters: [CGDirectDisplayID: DisplayFilters] = [:]
    private static var excludesOwnApplication = false
    private static var preparation: Task<Void, Error>?
    private static var generation = UUID()
    private static var requestedWindowIDs: Set<CGWindowID> = []
    private static var excludedWindowIDs: Set<CGWindowID> = []
    private static var displayFrames: [CGDirectDisplayID: CGRect] = [:]

    /// 표시할 패널의 제외가 확인된 요청만 즉시 선택 경로에 넘긴다.
    struct OverlayCapture {
        fileprivate let screens: [NSScreen]
        fileprivate let filters: [CGDirectDisplayID: SCContentFilter]
        fileprivate let windowIDs: Set<CGWindowID>
        fileprivate let includeAppWindows: Bool
        fileprivate let generation: UUID
    }

    /// 권한이 이미 있으면 앱 시작 시 목록 조회를 미리 끝낸다. 화면 캡처나 권한 요청은 하지 않는다.
    static func prepare(excludingWindowIDs windowIDs: Set<CGWindowID> = []) {
        if requestedWindowIDs != windowIDs {
            invalidate()
            requestedWindowIDs = windowIDs
        }
        guard ScreenRecordingPermission.isGranted else { return }
        Task { try? await prepareFilters() }
    }

    /// 화면 구성 변경·잠자기 복귀 시 이전 디스플레이 객체를 폐기한다.
    static func invalidate() {
        generation = UUID()
        preparation?.cancel()
        preparation = nil
        displayFilters.removeAll()
        excludesOwnApplication = false
        excludedWindowIDs.removeAll()
        displayFrames.removeAll()
    }

    /// 화면·패널 식별자와 제외 옵션이 모두 맞는 준비된 필터만 동기적으로 꺼낸다.
    static func preparedOverlayCapture(
        screens: [NSScreen], excludingWindowIDs windowIDs: Set<CGWindowID>, includeAppWindows: Bool
    ) -> OverlayCapture? {
        guard !screens.isEmpty, !windowIDs.isEmpty, windowIDs.isSubset(of: excludedWindowIDs),
              includeAppWindows || excludesOwnApplication else { return nil }
        var filters: [CGDirectDisplayID: SCContentFilter] = [:]
        for screen in screens {
            guard let id = screen.displayID, let prepared = displayFilters[id], displayFrames[id] == screen.frame else { return nil }
            filters[id] = includeAppWindows ? prepared.includingApp : prepared.excludingApp
        }
        return OverlayCapture(screens: screens, filters: filters, windowIDs: windowIDs,
                              includeAppWindows: includeAppWindows, generation: generation)
    }

    /// 선택 패널을 제외한 요청을 실행하고, 실패 시에도 같은 패널의 제외를 재확인한 뒤 한 번만 재시도한다.
    static func capture(_ request: OverlayCapture) async throws -> [ScreenShot] {
        try Task.checkCancellation()
        guard generation == request.generation else { throw CancellationError() }
        do {
            return try await captureImages(screens: request.screens, filters: request.filters)
        } catch {
            try Task.checkCancellation()
            guard !(error is CancellationError), generation == request.generation else { throw CancellationError() }
            invalidate()
            try await prepareFilters()
            try Task.checkCancellation()
            guard let refreshed = preparedOverlayCapture(
                screens: request.screens, excludingWindowIDs: request.windowIDs, includeAppWindows: request.includeAppWindows
            ) else { throw CaptureError.overlayFilterUnavailable }
            return try await captureImages(screens: refreshed.screens, filters: refreshed.filters)
        }
    }

    /// 같은 화면 구성의 필터 조회를 합치고, 준비 중 구성이 바뀌면 새 조회를 기다린다.
    private static func prepareFilters() async throws {
        while displayFilters.isEmpty {
            try Task.checkCancellation()
            let currentGeneration = generation
            let task: Task<Void, Error>
            if let preparation {
                task = preparation
            } else {
                task = Task {
                    let windowIDs = requestedWindowIDs
                    let frames = Dictionary(uniqueKeysWithValues: NSScreen.screens.compactMap { screen in
                        screen.displayID.map { ($0, screen.frame) }
                    })
                    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: windowIDs.isEmpty)
                    try Task.checkCancellation()
                    guard generation == currentGeneration else { return }
                    let ownApps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
                    excludesOwnApplication = !ownApps.isEmpty
                    let overlayWindows = content.windows.filter { windowIDs.contains($0.windowID) }
                    excludedWindowIDs = Set(overlayWindows.map(\.windowID))
                    displayFrames = frames
                    guard !content.displays.isEmpty else { throw CaptureError.noDisplay }
                    displayFilters = Dictionary(uniqueKeysWithValues: content.displays.map {
                        ($0.displayID, DisplayFilters(
                            includingApp: SCContentFilter(display: $0, excludingWindows: overlayWindows),
                            excludingApp: SCContentFilter(display: $0, excludingApplications: ownApps, exceptingWindows: [])
                        ))
                    })
                }
                preparation = task
            }
            do {
                try await task.value
            } catch {
                try Task.checkCancellation()
                // 준비 도중 화면 구성이 바뀌었으면 새 조회에 합류한다.
                if generation != currentGeneration { continue }
                preparation = nil
                throw error
            }
            if generation == currentGeneration { preparation = nil }
        }
    }

    /// 지정한 화면들(기본: 모든 화면)을 동시에 캡처한다. 커서는 제외하고 자기 앱 창은 옵션에 따른다.
    /// 오래된 필터로 실패하면 목록을 새로 읽고 한 번만 재시도한다.
    static func capture(screens: [NSScreen] = NSScreen.screens, includeAppWindows: Bool = false) async throws -> [ScreenShot] {
        do {
            return try await captureDisplays(screens: screens, includeAppWindows: includeAppWindows)
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw error }
            invalidate()
            return try await captureDisplays(screens: screens, includeAppWindows: includeAppWindows)
        }
    }

    /// 캐시한 필터로 화면을 병렬 캡처한다. 자기 앱 창이 새로 나타났을 때만 제외 목록을 보완한다.
    private static func captureDisplays(screens: [NSScreen], includeAppWindows: Bool) async throws -> [ScreenShot] {
        let started = ContinuousClock.now
        // 창이 없으면 제외할 것도 없다. 메뉴바 아이콘만 있는 동안에는 준비한 필터를 재사용하고,
        // 이후 에디터·설정·핀 등이 나타나면 자기 앱을 제외할 수 있도록 다시 조회한다.
        if !includeAppWindows && !excludesOwnApplication,
           NSApp.windows.contains(where: { $0.isVisible && $0.level != .statusBar }) {
            displayFilters.removeAll()
        }
        try await prepareFilters()
        let contentTime = ContinuousClock.now - started

        let filters = displayFilters.mapValues { includeAppWindows ? $0.includingApp : $0.excludingApp }
        let shots = try await captureImages(screens: screens, filters: filters)
        let total = ContinuousClock.now - started
        Log.capture.info("캡처 \(shots.count)개 디스플레이: content \(contentTime.milliseconds, format: .fixed(precision: 1))ms, 전체 \(total.milliseconds, format: .fixed(precision: 1))ms")
        return shots
    }

    /// 화면 이미지 요청만 병렬 실행한다. 필터 조회와 재시도 정책은 호출자가 정한다.
    private static func captureImages(screens: [NSScreen], filters: [CGDirectDisplayID: SCContentFilter]) async throws -> [ScreenShot] {
        try Task.checkCancellation()
        let jobs: [(CGDirectDisplayID, SCContentFilter, SCStreamConfiguration)] = screens.compactMap { screen in
            guard let id = screen.displayID, let filter = filters[id] else { return nil }
            let config = SCStreamConfiguration()
            let pixelScale = CGFloat(filter.pointPixelScale)
            config.width = Int((filter.contentRect.width * pixelScale).rounded())
            config.height = Int((filter.contentRect.height * pixelScale).rounded())
            config.showsCursor = false
            config.captureResolution = .best
            return (id, filter, config)
        }
        guard !jobs.isEmpty, jobs.count == screens.count else { throw CaptureError.noDisplay }

        let images = try await withThrowingTaskGroup(of: (CGDirectDisplayID, SendableImage).self) { group in
            for (id, filter, config) in jobs {
                group.addTask {
                    try Task.checkCancellation()
                    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                    try Task.checkCancellation()
                    return (id, SendableImage(image))
                }
            }
            var result: [CGDirectDisplayID: CGImage] = [:]
            for try await (id, image) in group {
                result[id] = image.cgImage
            }
            return result
        }

        try Task.checkCancellation()
        return screens.compactMap { screen in
            screen.displayID.flatMap { images[$0] }.map { ScreenShot(screen: screen, image: $0) }
        }
    }

    /// 창 그림자가 창 밖으로 퍼지는 최대 거리보다 넉넉한 여유 (포인트)
    private static let shadowPadding: CGFloat = 150

    /// 창 하나를 다른 창에 가려지지 않은 상태로 네이티브 해상도로 캡처한다
    /// 배경은 투명하고, includeShadow면 창 그림자를 포함한다. 배율은 창이 있는 디스플레이 기준
    static func captureWindow(id: CGWindowID, includeShadow: Bool) async throws -> (image: CGImage, scale: CGFloat) {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let window = content.windows.first(where: { $0.windowID == id }) else { throw CaptureError.windowNotFound }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        config.width = Int((filter.contentRect.width * scale).rounded())
        config.height = Int((filter.contentRect.height * scale).rounded())
        config.showsCursor = false
        config.captureResolution = .best
        config.ignoreShadowsSingleWindow = !includeShadow
        config.shouldBeOpaque = false
        if includeShadow {
            // 출력 크기가 창 크기면 그림자까지 넣으려고 창을 줄인다. 그림자 여유를 두고 확대 없이 받은 뒤 투명 가장자리를 잘라낸다
            config.width = Int(((filter.contentRect.width + shadowPadding * 2) * scale).rounded())
            config.height = Int(((filter.contentRect.height + shadowPadding * 2) * scale).rounded())
            config.scalesToFit = false
        }
        var image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let raw = CGSize(width: image.width, height: image.height)
        if includeShadow, let visible = ImageSampler.visibleBounds(of: image), let trimmed = image.cropping(to: visible) {
            image = trimmed
        }
        Log.capture.info("창 캡처 \(id): \(Int(raw.width))×\(Int(raw.height)) → \(image.width)×\(image.height), contentRect \(filter.contentRect.debugDescription, privacy: .public), 그림자 \(includeShadow)")
        return (image, scale)
    }
}
