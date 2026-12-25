#if os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import UIShared

final class QuickRecordingColorsTests: XCTestCase {
    func testActiveStagesHaveDistinctVisibleStatusColors() {
        let colors = [RecorderStatus.listening, .transcribing, .refining, .done, .error].map {
            components(QuickRecordingColors.status($0))
        }
        let background = components(QuickRecordingColors.neutrals.card)
        for index in colors.indices {
            XCTAssertGreaterThanOrEqual(contrast(colors[index], background), 3)
            for other in colors.indices where other > index {
                XCTAssertNotEqual(colors[index], colors[other])
            }
        }
    }

    func testIslandStatusAndWashUseMainUIColorsExactly() {
        for status in RecorderStatus.allCases {
            let mainColors = AtmosphereGlass.colors(for: status)
            XCTAssertEqual(QuickRecordingColors.atmosphere(status), [mainColors[0], mainColors[4], mainColors[1]])
            if status != .idle {
                XCTAssertEqual(QuickRecordingColors.status(status, colorScheme: .dark), mainColors[0])
                XCTAssertEqual(hsbHue(QuickRecordingColors.status(status, colorScheme: .light)), hsbHue(mainColors[0]), accuracy: 0.002)
            }
        }
    }

    func testMainUIStageHueOrderIsPreserved() {
        let recording = components(QuickRecordingColors.status(.listening))
        let transcription = components(QuickRecordingColors.status(.transcribing))
        let refinement = components(QuickRecordingColors.status(.refining))
        XCTAssertGreaterThan(recording[1], recording[2])
        XCTAssertGreaterThan(transcription[2], transcription[1])
        XCTAssertGreaterThan(refinement[0], transcription[0])
    }

    func testAudioEnergyIsBoundedAndOnlyAffectsRecording() {
        XCTAssertEqual(QuickRecordingColors.energy(status: .listening, audioLevel: -2), 0)
        XCTAssertEqual(QuickRecordingColors.energy(status: .listening, audioLevel: 2), 1)
        XCTAssertEqual(QuickRecordingColors.energy(status: .listening, audioLevel: .nan), 0)
        XCTAssertEqual(QuickRecordingColors.energy(status: .listening, audioLevel: .infinity), 0)
        XCTAssertEqual(QuickRecordingColors.energy(status: .refining, audioLevel: 0.8), 0)
    }

    func testAccessibilityCanDisableDecorativeColorWash() {
        XCTAssertTrue(QuickRecordingColors.allowsAtmosphere(reduceTransparency: false, increasedContrast: false))
        XCTAssertFalse(QuickRecordingColors.allowsAtmosphere(reduceTransparency: true, increasedContrast: false))
        XCTAssertFalse(QuickRecordingColors.allowsAtmosphere(reduceTransparency: false, increasedContrast: true))
    }

    func testTranscriptAndStatusContrastAtMaximumSharedWashInBothAppearances() {
        for scheme in [ColorScheme.light, .dark] {
            let background = components(QuickRecordingColors.background(for: scheme))
            let foreground = components(QuickRecordingColors.neutrals(for: scheme).text1)
            let opacity = AtmosphereGlass.washOpacity(for: scheme, energy: 1)
            for status in RecorderStatus.allCases {
                for color in AtmosphereGlass.colors(for: status).map(components) {
                    let composed = zip(color, background).map { $0 * opacity + $1 * (1 - opacity) }
                    XCTAssertGreaterThanOrEqual(contrast(foreground, composed), 4.5, "\(scheme), \(status)")
                    XCTAssertGreaterThanOrEqual(contrast(components(QuickRecordingColors.status(status, colorScheme: scheme)), composed), 3)
                }
            }
        }
    }

    func testMainAndIslandUseIdenticalSurfaceTokensAndTransition() {
        for scheme in [ColorScheme.light, .dark] {
            XCTAssertEqual(QuickRecordingColors.background(for: scheme), AtmosphereGlass.baseColor(for: scheme))
        }
        XCTAssertEqual(QuickRecordingColors.transitionDuration, AtmosphereGlass.transitionDuration)
        XCTAssertEqual(AtmosphereGlass.washOpacity(for: .light, energy: .nan), 0.12)
        XCTAssertEqual(AtmosphereGlass.washOpacity(for: .light, energy: 1), 0.20, accuracy: 0.001)
        XCTAssertEqual(AtmosphereGlass.washOpacity(for: .dark, energy: 10), 0.22, accuracy: 0.001)
        let lightBackground = components(QuickRecordingColors.background(for: .light))
        let darkBackground = components(QuickRecordingColors.background(for: .dark))
        let expectedLight = [Double(0xF7) / 255, Double(0xF8) / 255, Double(0xFA) / 255]
        let expectedDark = [Double(0x09) / 255, Double(0x0A) / 255, Double(0x0D) / 255]
        XCTAssertEqual(lightBackground.count, expectedLight.count)
        XCTAssertEqual(darkBackground.count, expectedDark.count)
        for (actual, expected) in zip(lightBackground, expectedLight) {
            XCTAssertEqual(actual, expected, accuracy: 0.001)
        }
        for (actual, expected) in zip(darkBackground, expectedDark) {
            XCTAssertEqual(actual, expected, accuracy: 0.001)
        }
    }
    func testTranscriptAndErrorLabelMeetSmallTextContrast() {
        for scheme in [ColorScheme.light, .dark] {
            let background = components(QuickRecordingColors.background(for: scheme))
            XCTAssertGreaterThanOrEqual(contrast(components(QuickRecordingColors.neutrals(for: scheme).text1), background), 4.5)
            XCTAssertGreaterThanOrEqual(contrast(components(QuickRecordingColors.primary(for: scheme).primaryText), background), 4.5)
        }
    }

    func testLiquidGlassPanelTokensStayTranslucentAndBounded() {
        for scheme in [ColorScheme.light, .dark] {
            let scrimAlpha = NSColor(QuickRecordingColors.panelScrim(for: scheme)).usingColorSpace(.sRGB)!.alphaComponent
            XCTAssertGreaterThan(scrimAlpha, 0.25, "可读性托底不得完全消失")
            XCTAssertLessThan(scrimAlpha, 0.55, "浮窗托底必须保持通透玻璃感，不得变成不透明实底")
            XCTAssertEqual(QuickRecordingColors.panelWashOpacity(for: scheme, energy: .nan),
                           AtmosphereGlass.panelWashOpacity(for: scheme, energy: 0), accuracy: 0.001)
            XCTAssertGreaterThan(QuickRecordingColors.panelWashOpacity(for: scheme, energy: 1),
                                 QuickRecordingColors.panelWashOpacity(for: scheme, energy: 0))
            for status in RecorderStatus.allCases {
                let tintAlpha = NSColor(QuickRecordingColors.panelGlassTint(for: status, colorScheme: scheme))
                    .usingColorSpace(.sRGB)!.alphaComponent
                XCTAssertGreaterThan(tintAlpha, 0)
                XCTAssertLessThan(tintAlpha, 0.30)
            }
        }
    }

    private func components(_ color: Color) -> [Double] {
        let resolved = NSColor(color).usingColorSpace(.sRGB)!
        return [Double(resolved.redComponent), Double(resolved.greenComponent), Double(resolved.blueComponent)]
    }

    private func contrast(_ foreground: [Double], _ background: [Double]) -> Double {
        func luminance(_ rgb: [Double]) -> Double {
            let linear = rgb.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return linear[0] * 0.2126 + linear[1] * 0.7152 + linear[2] * 0.0722
        }
        let a = luminance(foreground), b = luminance(background)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }
}
#endif
