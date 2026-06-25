import { readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import {
	parseMacDisplayIdFromSourceId,
	parseMacWindowIdFromSourceId,
	remapNormalizedCoordinatesBetweenBounds,
} from "./nativeMacRecording";

describe("nativeMacRecording source parsing", () => {
	it("parses Electron window source ids into ScreenCaptureKit window ids", () => {
		expect(parseMacWindowIdFromSourceId("window:12345:0")).toBe(12345);
		expect(parseMacWindowIdFromSourceId("window:987")).toBe(987);
	});

	it("rejects non-window source ids for window parsing", () => {
		expect(parseMacWindowIdFromSourceId("screen:1:0")).toBeNull();
		expect(parseMacWindowIdFromSourceId("window:not-a-number:0")).toBeNull();
		expect(parseMacWindowIdFromSourceId(null)).toBeNull();
	});

	it("parses Electron display source ids into ScreenCaptureKit display ids", () => {
		expect(parseMacDisplayIdFromSourceId("screen:1:0")).toBe(1);
		expect(parseMacDisplayIdFromSourceId("screen:69733248")).toBe(69733248);
	});

	it("rejects non-display source ids for display parsing", () => {
		expect(parseMacDisplayIdFromSourceId("window:123:0")).toBeNull();
		expect(parseMacDisplayIdFromSourceId("screen:not-a-number:0")).toBeNull();
		expect(parseMacDisplayIdFromSourceId(undefined)).toBeNull();
	});

	it("remaps native cursor coordinates from display bounds into captured window bounds", () => {
		const remapped = remapNormalizedCoordinatesBetweenBounds(
			0.507421875,
			0.9055555555555556,
			{ x: 0, y: 0, width: 2560, height: 720 },
			{ x: 600, y: 100, width: 733, height: 663 },
		);

		expect(remapped?.cx).toBeCloseTo(0.9536, 4);
		expect(remapped?.cy).toBeCloseTo(0.8326, 4);
	});

	it("ignores invalid native cursor remap bounds", () => {
		expect(
			remapNormalizedCoordinatesBetweenBounds(
				0.5,
				0.5,
				{ x: 0, y: 0, width: 0, height: 720 },
				{ x: 600, y: 100, width: 733, height: 663 },
			),
		).toBeNull();
	});

	it("mixes native system and microphone tracks before the editor opens the recording", () => {
		const helperSource = readFileSync(
			join(
				process.cwd(),
				"electron/native/screencapturekit/Sources/OpenScreenScreenCaptureKitHelper/main.swift",
			),
			"utf-8",
		);

		expect(helperSource).toContain("mixAudioTracksIfNeeded");
		expect(helperSource).toContain("audioTrackCount");
		expect(helperSource).toContain("sourceAudioTrackTimeRange");
		expect(helperSource).toContain("intersectingTimeRange(audioTimeRange, with: videoTimeRange)");
		expect(helperSource).toContain("currentRecordingStartTime");
		expect(helperSource).toContain("startMicrophoneCaptureIfNeeded()");
		expect(helperSource).toContain("channelCount: 1");
		expect(helperSource).toContain("AVVideoAllowFrameReorderingKey: false");
		expect(helperSource).toContain('"sourceBounds"');
		expect(helperSource).toContain("sourceFrame: window.frame");
		expect(helperSource).toContain("AVCaptureAudioDataOutput");
		expect(helperSource).toContain("microphone-selected");
		expect(helperSource).not.toContain(
			'emit(["event": "ready", "schemaVersion": 1])\n\t\tstartMicrophoneCaptureIfNeeded()',
		);
		expect(helperSource).not.toContain("setCaptureMicrophone");
		expect(helperSource).not.toContain('emit(["event": "recording-stopped"');
	});

	it("rejects native helper completion when requested audio disappears", () => {
		const handlerSource = readFileSync(join(process.cwd(), "electron/ipc/handlers.ts"), "utf-8");

		expect(handlerSource).toContain("requestedNativeMacAudioTrackCount");
		expect(handlerSource).toContain("audioTrackCount");
		expect(handlerSource).toContain("Native macOS capture produced no audio tracks");
		expect(handlerSource).toContain("remapPendingCursorTelemetryBounds");
		expect(handlerSource).toContain(
			'nativeMacShouldRemapCursorToCaptureBounds = request.source.type === "window"',
		);
	});
});
