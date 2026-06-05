import Testing
@testable import PanoMetadata

struct MetadataTests {

    @Test("GPano XMP round-trips through build → parse")
    func gpanoRoundTrip() throws {
        let original = GPanoMetadata.fullSphere(
            width: 16384, height: 8192, heading: 217, pitch: -3, roll: 1.5)

        let packet = original.xmpPacket()
        // Spec-required fields are present.
        #expect(packet.contains("GPano:ProjectionType=\"equirectangular\""))
        #expect(packet.contains("GPano:UsePanoramaViewer=\"True\""))
        #expect(packet.contains("ns.google.com/photos/1.0/panorama/"))

        let parsed = try #require(GPanoParser.parse(xmp: packet))
        #expect(parsed.fullPanoWidthPixels == 16384)
        #expect(parsed.fullPanoHeightPixels == 8192)
        #expect(parsed.croppedAreaImageWidthPixels == 16384)
        #expect(parsed.projectionType == "equirectangular")
        #expect(parsed.usePanoramaViewer == true)
        #expect(parsed.poseHeadingDegrees == 217)
        #expect(parsed.posePitchDegrees == -3)
        #expect(parsed.poseRollDegrees == 1.5)
    }

    @Test("Cropped sub-image fields survive a round-trip")
    func croppedRoundTrip() throws {
        let m = GPanoMetadata(
            fullPanoWidthPixels: 8000, fullPanoHeightPixels: 4000,
            croppedAreaImageWidthPixels: 6000, croppedAreaImageHeightPixels: 2500,
            croppedAreaLeftPixels: 1000, croppedAreaTopPixels: 700)
        let parsed = try #require(GPanoParser.parse(xmp: m.xmpPacket()))
        #expect(parsed.croppedAreaLeftPixels == 1000)
        #expect(parsed.croppedAreaTopPixels == 700)
        #expect(parsed.croppedAreaImageHeightPixels == 2500)
    }
}
