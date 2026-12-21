import Foundation
import UIKit
import WebKit

/// WKWebView benchmark experiment loading the engine's own three.js viewer for a design.
struct WebRenderExperiment: Experiment {
    let id = "render-web"
    let question = "WKWebView with the engine's own three.js viewer: first frame, rAF callbacks/s?"
    let needs: Set<ExperimentNeed> = [.engine, .design]

    func run(engine: Engine?) async -> ExperimentResult {
        let overallStart = CFAbsoluteTimeGetCurrent()
        guard let engine else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .skipped,
                durationMs: elapsedMs(since: overallStart),
                notes: "no engine"
            )
        }

        let projectID: String
        do {
            guard let found = try await RenderingSupport.firstProjectID(engine: engine) else {
                return ExperimentResult(
                    id: id,
                    question: question,
                    status: .skipped,
                    durationMs: elapsedMs(since: overallStart),
                    notes: "no design"
                )
            }
            projectID = found
        } catch {
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs(since: overallStart),
                notes: error.localizedDescription
            )
        }

        var components = URLComponents(url: engine.baseURL, resolvingAgainstBaseURL: false)
        components?.fragment = "p=\(projectID)"
        guard let targetURL = components?.url else {
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs(since: overallStart),
                notes: "Could not build viewer URL"
            )
        }

        let cookies = engine.cookieStorage.cookies ?? []
        let outcome = await runWebProbe(url: targetURL, cookies: cookies, bearerToken: engine.bearerToken)

        let memoryReason = "WebContent is out of process; phys_footprint does not see it"
        switch outcome {
        case .failure(let message):
            return ExperimentResult(
                id: id,
                question: question,
                status: .fail,
                durationMs: elapsedMs(since: overallStart),
                metrics: ["memory_note": .string(memoryReason)],
                notes: "\(message); \(memoryReason)"
            )
        case .success(let measurement):
            var metrics: [String: JSONValue] = [
                "memory_note": .string(memoryReason),
                "raf_callbacks": .number(Double(measurement.orbitFrames))
            ]
            if let firstFrameMs = measurement.firstFrameMs {
                metrics["first_frame_ms"] = .number(RenderingSupport.round2(firstFrameMs))
            }
            if let fps = measurement.rafCallbacksPerSecond {
                metrics["raf_callbacks_per_s"] = .number(RenderingSupport.round2(fps))
            }

            let samples: [JSONValue] = [
                .object([
                    "project_id": .string(projectID),
                    "orbit_ms": .number(RenderingSupport.round2(measurement.orbitElapsedMs)),
                    "raf_callbacks": .number(Double(measurement.orbitFrames))
                ])
            ]

            return ExperimentResult(
                id: id,
                question: question,
                status: .pass,
                durationMs: elapsedMs(since: overallStart),
                metrics: metrics,
                samples: samples,
                notes: "project=\(projectID); \(memoryReason)"
            )
        }
    }

    private func elapsedMs(since start: CFAbsoluteTime) -> Int {
        max(0, Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0))
    }

    @MainActor
    private func runWebProbe(url: URL, cookies: [HTTPCookie], bearerToken: String?) async -> WebProbeOutcome {
        guard let host = RenderingSupport.makeOverlayHost() else {
            return .failure("No active UIWindowScene")
        }
        defer { RenderingSupport.tearDownOverlayHost(host.window) }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        for cookie in cookies {
            await config.websiteDataStore.httpCookieStore.setCookie(cookie)
        }

        let userContentController = WKUserContentController()
        let script = WKUserScript(
            source: Self.probeScriptSource,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        userContentController.addUserScript(script)

        let coordinator = WebProbeCoordinator()
        userContentController.add(coordinator, name: "probe")
        config.userContentController = userContentController
        defer {
            userContentController.removeScriptMessageHandler(forName: "probe")
        }

        let webView = WKWebView(frame: host.rootView.bounds, configuration: config)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.navigationDelegate = coordinator
        host.rootView.addSubview(webView)

        var request = URLRequest(url: url)
        if let bearerToken, !bearerToken.isEmpty {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        webView.load(request)

        let outcome = await coordinator.waitForCompletion(timeoutSeconds: 20.0)
        webView.navigationDelegate = nil
        webView.stopLoading()
        webView.removeFromSuperview()
        return outcome
    }

    private static let probeScriptSource = """
    (function () {
      const post = (payload) => {
        try {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.probe) {
            window.webkit.messageHandlers.probe.postMessage(payload);
          }
        } catch (e) {}
      };

      const startMs = performance.now();
      let sentFirst = false;

      function waitForViewer() {
        const canvas = document.querySelector('#viewport canvas');
        const form = window.__form;
        if (canvas && form && form.viewer && form.viewer.camera) {
          if (!sentFirst) {
            sentFirst = true;
            post({ type: 'firstFrame', ms: performance.now() - startMs });
            startOrbit(form.viewer);
          }
          return;
        }
        if (performance.now() - startMs > 15000) {
          post({ type: 'error', message: 'Timed out waiting for three.js canvas' });
          return;
        }
        requestAnimationFrame(waitForViewer);
      }

      function startOrbit(viewer) {
        const orbitStart = performance.now();
        let frames = 0;
        const cam = viewer.camera;
        const target = (viewer.controls && viewer.controls.target) ? viewer.controls.target : { x: 0, y: 0, z: 0 };
        const dx = cam.position.x - target.x;
        const dy = cam.position.y - target.y;
        const radius = Math.max(10, Math.hypot(dx, dy));
        const z = cam.position.z;

        function tick() {
          const now = performance.now();
          const elapsed = now - orbitStart;
          frames += 1;
          const angle = elapsed * 0.0012;
          cam.position.x = target.x + Math.cos(angle) * radius;
          cam.position.y = target.y + Math.sin(angle) * radius;
          cam.position.z = z;
          cam.lookAt(target.x, target.y, target.z);
          if (typeof viewer.requestRender === 'function') {
            viewer.requestRender();
          }
          if (elapsed >= 5000) {
            post({ type: 'orbitDone', frames: frames, elapsedMs: elapsed });
            return;
          }
          requestAnimationFrame(tick);
        }
        requestAnimationFrame(tick);
      }

      requestAnimationFrame(waitForViewer);
    })();
    """
}

private enum WebProbeOutcome {
    case success(WebProbeMeasurement)
    case failure(String)
}

private struct WebProbeMeasurement {
    let firstFrameMs: Double?
    let rafCallbacksPerSecond: Double?
    let orbitFrames: Int
    let orbitElapsedMs: Double
}

@MainActor
private final class WebProbeCoordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private var firstFrameMs: Double?
    private var continuation: CheckedContinuation<WebProbeOutcome, Never>?
    private var timeoutTask: Task<Void, Never>?

    func waitForCompletion(timeoutSeconds: TimeInterval) async -> WebProbeOutcome {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                self?.finish(.failure("Timed out waiting for web viewer probe"))
            }
        }
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else {
            return
        }

        switch type {
        case "firstFrame":
            if let ms = body["ms"] as? Double {
                firstFrameMs = ms
            }
        case "orbitDone":
            let frames = (body["frames"] as? NSNumber)?.intValue ?? 0
            let elapsedMs = (body["elapsedMs"] as? NSNumber)?.doubleValue ?? 5000.0
            let fps = elapsedMs > 0 ? Double(frames) / (elapsedMs / 1000.0) : nil
            finish(.success(WebProbeMeasurement(
                firstFrameMs: firstFrameMs,
                rafCallbacksPerSecond: fps,
                orbitFrames: frames,
                orbitElapsedMs: elapsedMs
            )))
        case "error":
            let msg = (body["message"] as? String) ?? "Web viewer script error"
            finish(.failure(msg))
        default:
            break
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error.localizedDescription))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error.localizedDescription))
    }

    private func finish(_ outcome: WebProbeOutcome) {
        timeoutTask?.cancel()
        timeoutTask = nil
        let cont = continuation
        continuation = nil
        cont?.resume(returning: outcome)
    }
}
