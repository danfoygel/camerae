import Foundation
import Testing
@testable import CamCore

struct CatalogTests {
    @Test(arguments: [
        ("TV316 -- I-80 : 6th Street", "I-80 · 6th Street"),
        ("I-110 : (196) Avenue 26 Off Ramp", "I-110 · Avenue 26 Off Ramp"),
        ("(C526) I-125: SB JNO Blossom Ln - T", "I-125 · SB JNO Blossom Ln - T"),
        ("90 - EB SR-152 Dinosaur Point", "EB SR-152 Dinosaur Point"),
        ("I80 @ East Verdi", "I80 @ East Verdi"),
    ])
    func displayNameDropsOperatorCodes(name: String, expected: String) {
        let camera = Camera(id: "x", source: "test", name: name, lat: 0, lon: 0)
        #expect(camera.displayName == expected)
    }

    @Test func decodesBuilderOutput() throws {
        let json = """
        {"version":1,"generatedAt":"2026-11-18T00:00:00+00:00",
         "sources":[{"id":"nevada","name":"Nevada DOT","attribution":"Courtesy of NDOT","infoURL":"https://www.nvroads.com/"}],
         "cameras":[{"id":"nv-2","source":"nevada","name":"McCarran & Lakeside","place":null,"lat":39.48,"lon":-119.85,
                     "road":"McCarran & Lakeside","direction":null,"snapshotURL":"https://www.nvroads.com/map/Cctv/2",
                     "snapshotRefreshSeconds":60,"hlsURL":null}]}
        """
        let catalog = try CameraCatalog.decode(from: Data(json.utf8))
        #expect(catalog.cameras.count == 1)
        #expect(catalog.source(for: catalog.cameras[0])?.attribution == "Courtesy of NDOT")
        #expect(catalog.cameras[0].hlsURL == nil)
    }

    @Test func readsFacingWhenTheCatalogHasOne() throws {
        let json = """
        {"version":1,"generatedAt":"2027-01-10T00:00:00+00:00","sources":[],
         "cameras":[{"id":"a","source":"s","name":"I-5 : Main St","lat":38,"lon":-121,"snapshotRefreshSeconds":60,"facing":172},
                    {"id":"b","source":"s","name":"I-5 : Main St","lat":38,"lon":-121,"snapshotRefreshSeconds":60},
                    {"id":"c","source":"s","name":"Looking North","lat":38,"lon":-121,"snapshotRefreshSeconds":60,"facing":172}]}
        """
        let cameras = try CameraCatalog.decode(from: Data(json.utf8)).cameras
        // The name outranks the worked-out facing.
        #expect(cameras.map(\.viewBearing) == [172, nil, 0])
    }

    @Test func listsSourcesAsCoverage() {
        let sources = ["California (Caltrans)", "Nevada (NDOT)", "Illinois (IDOT)"].map {
            CameraCatalog.Source(id: $0, name: $0, attribution: "", infoURL: nil)
        }
        let catalog = CameraCatalog(version: 1, generatedAt: "", sources: sources, cameras: [])
        #expect(catalog.coverageDescription == "California (Caltrans), Nevada (NDOT), and Illinois (IDOT)")
    }

    @Test func rejectsOtherSchemaVersions() {
        let json = #"{"version":2,"builtAt":"2027-01-01T00:00:00+00:00","cameras":[]}"#
        #expect(throws: CameraCatalog.DecodeError.unsupportedVersion(2)) {
            try CameraCatalog.decode(from: Data(json.utf8))
        }
    }

    @Test func comparesBuildTimes() {
        let older = catalog(generatedAt: "2026-11-18T23:00:00+00:00")
        let newer = catalog(generatedAt: "2026-11-19T01:15:07+00:00")
        let unparseable = catalog(generatedAt: "yesterday")
        #expect(newer.isNewer(than: older))
        #expect(!older.isNewer(than: newer))
        #expect(!newer.isNewer(than: newer))
        #expect(older.isNewer(than: unparseable))
        #expect(!unparseable.isNewer(than: older))
    }

    private func catalog(generatedAt: String) -> CameraCatalog {
        CameraCatalog(version: CameraCatalog.schemaVersion, generatedAt: generatedAt, sources: [], cameras: [])
    }
}
