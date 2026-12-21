import AppKit
import SwiftUI

/// Renders every pill state into one PNG contact sheet, for visual QA.
enum PreviewRenderer {
    private struct Sample {
        let label: String
        let model: DictationModel
        /// Pinned clock (seconds), so the frame is repeatable and the sheen lands on the grey words.
        var clock: Double = 1_000.7
        var lightBackdrop = false
    }

    @MainActor static func render(to path: String) {
        PillRenderMode.preview = true
        let samples = makeSamples()
        let sheet = VStack(alignment: .leading, spacing: 0) {
            ForEach(samples.indices, id: \.self) { i in
                let s = samples[i]
                PillView(model: s.model)
                    .environment(\.pillClock, s.clock)
                    .background(s.lightBackdrop ? LightWindow() : nil)
                    .clipped() // what the panel window would clip
                    .overlay(alignment: .topLeading) {
                        Text(s.label)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundColor(s.lightBackdrop ? Color.black.opacity(0.45) : Color.white.opacity(0.35))
                            .padding(.leading, 40)
                            .padding(.top, 14)
                    }
            }
        }
        .padding(.vertical, 12)
        .background(Color(red: 0.115, green: 0.112, blue: 0.125))
        .environment(\.colorScheme, .dark)

        let renderer = ImageRenderer(content: sheet)
        renderer.scale = 2
        guard let cg = renderer.cgImage else {
            Log.info("PreviewRenderer: render failed")
            return
        }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        do {
            try png.write(to: URL(fileURLWithPath: path))
        } catch {
            Log.info("PreviewRenderer: write failed: \(error)")
        }
    }

    @MainActor private static func makeSamples() -> [Sample] {
        func model(_ configure: (DictationModel) -> Void) -> DictationModel {
            let m = DictationModel()
            m.phase = .listening
            configure(m)
            return m
        }
        let long = "So the plan for tomorrow is to finish the onboarding flow, send the build to Priya for review, "
            + "then sit down with the design team and walk through the new settings screen together before lunch"
        return [
            Sample(label: "toggle · Claude · speaking", model: model {
                $0.mode = .toggle; $0.committed = "Hey, can you go ahead"; $0.interim = " and"; $0.level = 0.06
            }),
            Sample(label: "toggle · loud (max glow)", model: model {
                $0.mode = .toggle; $0.committed = "Okay, let\u{2019}s ship it"; $0.interim = " today"; $0.level = 0.35
            }, clock: 999.0),
            Sample(label: "hold · release to send", model: model {
                $0.mode = .hold; $0.committed = "Running five minutes late"; $0.interim = " sorry"; $0.level = 0.03
            }, clock: 999.18),
            Sample(label: "hold · On-device · release to insert", model: model {
                $0.mode = .hold; $0.engine = "On-device"; $0.enterOnRelease = false
                $0.committed = "Remind me to call the bank"; $0.level = 0.012
            }),
            Sample(label: "pending · empty", model: model {
                $0.mode = .pending; $0.level = 0.002
            }, clock: 998.8),
            Sample(label: "finishing", model: model {
                $0.phase = .finishing; $0.mode = .toggle
                $0.committed = "Hey, can you go ahead and book the room for"; $0.interim = " Thursday"
            }),
            Sample(label: "success · Sent", model: model {
                $0.phase = .idle; $0.succeeded = true; $0.sentWithReturn = true
                $0.committed = "Hey, can you go ahead and book the room for Thursday"
            }),
            Sample(label: "success · Inserted · On-device", model: model {
                $0.phase = .idle; $0.succeeded = true; $0.sentWithReturn = false; $0.engine = "On-device"
                $0.committed = "Remind me to call the bank at nine"
            }),
            Sample(label: "hold \u{00B7} release to copy", model: model {
                $0.mode = .hold; $0.enterOnRelease = false; $0.pastes = false
                $0.committed = "Remind me to call the bank"; $0.level = 0.03
            }),
            Sample(label: "success \u{00B7} Copied", model: model {
                $0.phase = .idle; $0.succeeded = true; $0.copied = true
                $0.committed = "Remind me to call the bank at nine"
            }),
            Sample(label: "error", model: model {
                $0.phase = .idle
                $0.error = "Microphone isn\u{2019}t available. Allow it in System Settings \u{2192} Privacy \u{2192} Microphone."
            }),
            Sample(label: "long text · truncated at the head", model: model {
                $0.mode = .toggle; $0.committed = long; $0.interim = " if that works for everyone"; $0.level = 0.05
            }, clock: 999.48),
            Sample(label: "over a light window", model: model {
                $0.mode = .toggle; $0.committed = "Hey, can you go ahead"; $0.interim = " and"; $0.level = 0.06
            }, lightBackdrop: true),
        ]
    }

    /// A white document window behind the pill, to judge it over light content.
    private struct LightWindow: View {
        var body: some View {
            ZStack(alignment: .topLeading) {
                Color(white: 0.96)
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(0..<6, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.black.opacity(0.08))
                            .frame(width: CGFloat([520, 470, 540, 380, 500, 300][i]), height: 9)
                    }
                }
                .padding(.leading, 60)
                .padding(.top, 40)
            }
        }
    }
}
