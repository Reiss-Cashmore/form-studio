import XCTest
@testable import FormShell

private struct ViewMeshPayload: Decodable {
    let feature: String
    let part: String?
    let positions: String
    let indices: String
}

private struct ViewPayload: Decodable {
    let bbox: [[Double]]?
    let mesh: [ViewMeshPayload]
    let edges: String?
}

final class GeometryTests: XCTestCase {
    func testRecordedViewFixtureDecodesWithIndicesInRange() throws {
        let bundle = Bundle(for: GeometryTests.self)
        let fixtureURL = try XCTUnwrap(
            bundle.url(forResource: "view-sample", withExtension: "json")
                ?? bundle.url(forResource: "view-sample", withExtension: "json", subdirectory: "Fixtures"),
            "Missing Fixtures/view-sample.json in test bundle"
        )

        let jsonData = try Data(contentsOf: fixtureURL)
        let payload = try JSONDecoder().decode(ViewPayload.self, from: jsonData)
        XCTAssertFalse(payload.mesh.isEmpty, "View payload must contain at least one mesh")

        var totalVertices = 0
        var totalTriangles = 0

        for part in payload.mesh {
            XCTAssertFalse(part.feature.isEmpty)
            let positions = try decodeFloat32Array(base64: part.positions)
            let indices = try decodeUInt32Array(base64: part.indices)

            XCTAssertEqual(positions.count % 3, 0, "Positions must be 3 Float32s per vertex")
            XCTAssertEqual(indices.count % 3, 0, "Indices must be 3 UInt32s per triangle")

            let vertexCount = positions.count / 3
            let triangleCount = indices.count / 3
            XCTAssertGreaterThan(vertexCount, 0)
            XCTAssertGreaterThan(triangleCount, 0)

            for index in indices {
                XCTAssertLessThan(Int(index), vertexCount, "Vertex index \(index) out of bounds (\(vertexCount))")
            }

            totalVertices += vertexCount
            totalTriangles += triangleCount
        }

        XCTAssertEqual(totalVertices, 4)
        XCTAssertEqual(totalTriangles, 4)

        if let edgesBase64 = payload.edges {
            let edges = try decodeFloat32Array(base64: edgesBase64)
            XCTAssertEqual(edges.count % 6, 0, "Edges must be 6 Float32s per line segment")
            XCTAssertEqual(edges.count / 6, 6)
        }
    }

    func testRealViewFixtureDecodesWithDesignViewLoader() throws {
        let bundle = Bundle(for: GeometryTests.self)
        let fixtureURL = try XCTUnwrap(
            bundle.url(forResource: "view-sample.real", withExtension: "json")
                ?? bundle.url(forResource: "view-sample.real", withExtension: "json", subdirectory: "Fixtures"),
            "Missing Fixtures/view-sample.real.json in test bundle"
        )

        let jsonData = try Data(contentsOf: fixtureURL)
        let decoded = try DesignViewLoader.decode(data: jsonData, projectID: "coupon")

        XCTAssertEqual(decoded.projectID, "coupon")
        XCTAssertEqual(decoded.features.map(\.feature), ["bar", "origin", "slots"])
        XCTAssertEqual(decoded.totalVertices, 150)
        XCTAssertEqual(decoded.totalTriangles, 96)
        XCTAssertLessThan(decoded.boundsMin.x, decoded.boundsMax.x)
        XCTAssertLessThan(decoded.boundsMin.y, decoded.boundsMax.y)
        XCTAssertLessThan(decoded.boundsMin.z, decoded.boundsMax.z)
    }

    private func decodeFloat32Array(base64: String) throws -> [Float32] {
        let data = try XCTUnwrap(Data(base64Encoded: base64), "Invalid base64 for Float32 array")
        let wordSize = MemoryLayout<UInt32>.size
        XCTAssertEqual(data.count % wordSize, 0, "Float32 byte count must be divisible by 4")

        var values: [Float32] = []
        values.reserveCapacity(data.count / wordSize)

        var offset = data.startIndex
        while offset < data.endIndex {
            let next = data.index(offset, offsetBy: wordSize)
            let bits = littleEndianUInt32(in: data, at: offset)
            values.append(Float32(bitPattern: bits))
            offset = next
        }
        return values
    }

    private func decodeUInt32Array(base64: String) throws -> [UInt32] {
        let data = try XCTUnwrap(Data(base64Encoded: base64), "Invalid base64 for UInt32 array")
        let wordSize = MemoryLayout<UInt32>.size
        XCTAssertEqual(data.count % wordSize, 0, "UInt32 byte count must be divisible by 4")

        var values: [UInt32] = []
        values.reserveCapacity(data.count / wordSize)

        var offset = data.startIndex
        while offset < data.endIndex {
            let next = data.index(offset, offsetBy: wordSize)
            values.append(littleEndianUInt32(in: data, at: offset))
            offset = next
        }
        return values
    }

    private func littleEndianUInt32(in data: Data, at offset: Data.Index) -> UInt32 {
        let b0 = UInt32(data[offset])
        let b1 = UInt32(data[data.index(offset, offsetBy: 1)]) << 8
        let b2 = UInt32(data[data.index(offset, offsetBy: 2)]) << 16
        let b3 = UInt32(data[data.index(offset, offsetBy: 3)]) << 24
        return b0 | b1 | b2 | b3
    }
}
