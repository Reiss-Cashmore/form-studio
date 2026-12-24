import XCTest
@testable import FormShell

final class StudioModelTests: XCTestCase {
    func testDecodeStudioSnapshot() throws {
        let json = """
        {
          "env": {"remote": true, "version": "1.2.1"},
          "projects": [
            {
              "id": "coupon",
              "name": "Fit coupon",
              "recipe": "coupon",
              "head": 1,
              "revisions": 1,
              "updated": 1734900000.0,
              "approved_rev": 1,
              "purpose": "print",
              "checks": {"pass": 8, "warn": 0, "fail": 0, "rev": 1},
              "parts": null
            },
            {
              "id": "bin",
              "name": "Gridfinity 2x2",
              "recipe": "gridfinity_bin",
              "head": 3,
              "revisions": 3,
              "updated": 1734900100.0,
              "approved_rev": null,
              "purpose": "print",
              "checks": {"pass": 8, "warn": 1, "fail": 1, "rev": 3}
            }
          ],
          "trash": 0,
          "recipe_titles": {"coupon": "Fit coupon"}
        }
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let snapshot = try JSONDecoder().decode(StudioSnapshot.self, from: data)
        XCTAssertEqual(snapshot.projects.count, 2)
        XCTAssertEqual(snapshot.projects[0].id, "coupon")
        XCTAssertEqual(snapshot.projects[0].approvedRev, 1)
        XCTAssertEqual(snapshot.projects[1].checks?.fail, 1)
        XCTAssertEqual(snapshot.trash, 0)
    }

    func testDecodeProjectDetail() throws {
        let json = """
        {
          "purpose": {"kind": "print", "label": "3D print", "is_model": false},
          "project": {
            "id": "bin",
            "name": "Gridfinity 2x2",
            "recipe": "gridfinity_bin",
            "head": 3,
            "created": 1734800000.0,
            "updated": 1734900100.0
          },
          "status": {
            "geometry": {"state": "current", "key": "abc123"},
            "checks": {"state": "current", "key": "def456"},
            "slice": {"state": "current", "key": "ghi789"}
          },
          "gate": {
            "ready": false,
            "reasons": ["Check failed: Thinnest wall (1.20 mm)."],
            "warnings": [{"id": "fit", "label": "Fit outside window", "value": "90%"}],
            "failures": [{"id": "wall", "label": "Thinnest wall", "value": "1.20 mm"}],
            "blocking": [],
            "can_override": true,
            "evidence_level": "Geometry computed · slice simulated · not physically validated",
            "physical": 0
          },
          "checks": {
            "rev": 3,
            "rollup": {"PASS": 8, "WARN": 1, "FAIL": 1},
            "checks": [
              {"id": "wall", "label": "Thinnest wall", "status": "FAIL", "value": "1.20 mm", "evidence": "computed"}
            ]
          },
          "releases": ["r01-abcdef"]
        }
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let detail = try JSONDecoder().decode(ProjectDetail.self, from: data)
        XCTAssertEqual(detail.project?.id, "bin")
        XCTAssertEqual(detail.project?.head, 3)
        XCTAssertFalse(detail.isDone)
        XCTAssertEqual(detail.openItems, ["Check failed: Thinnest wall (1.20 mm)."])
        XCTAssertEqual(detail.checks?.checks.first?.status, "FAIL")
        XCTAssertEqual(detail.gate?.canOverride, true)
    }

    func testDecodeOutputsRevisionsJobAndApprove() throws {
        let outputsJSON = """
        {
          "folder": "/home/pi/FORM/coupon/outputs",
          "revision": 1,
          "files": [
            {"file": "coupon_r01.stl", "kind": "stl", "bytes": 4884, "url": "/api/projects/coupon/file/outputs/coupon_r01.stl"}
          ]
        }
        """
        let outputs = try JSONDecoder().decode(ProjectOutputsResponse.self, from: XCTUnwrap(outputsJSON.data(using: .utf8)))
        XCTAssertEqual(outputs.revision, 1)
        XCTAssertEqual(outputs.files.first?.file, "coupon_r01.stl")
        XCTAssertEqual(outputs.files.first?.bytes, 4884)

        let revisionsJSON = """
        {
          "head": 1,
          "revisions": [
            {"n": 1, "ts": 1734900000.0, "by": "you", "origin": "user", "note": "Initial", "head": true, "stamp": "r01-abc"}
          ]
        }
        """
        let revs = try JSONDecoder().decode(ProjectRevisionsResponse.self, from: XCTUnwrap(revisionsJSON.data(using: .utf8)))
        XCTAssertEqual(revs.head, 1)
        XCTAssertEqual(revs.revisions.first?.n, 1)

        let jobJSON = """
        {"id": "f4634eeb53", "project": "vase", "state": "done", "started": 1.0, "finished": 1.4, "head": 1}
        """
        let job = try JSONDecoder().decode(RunJobStatus.self, from: XCTUnwrap(jobJSON.data(using: .utf8)))
        XCTAssertEqual(job.state, "done")
        XCTAssertNil(job.errorMessageText)

        let failedJobJSON = """
        {"id": "a1b2c3", "project": "vase", "state": "blocked", "error": {"message": "No printer selected.", "hint": "Pick one in Make."}}
        """
        let failedJob = try JSONDecoder().decode(RunJobStatus.self, from: XCTUnwrap(failedJobJSON.data(using: .utf8)))
        XCTAssertEqual(failedJob.state, "blocked")
        XCTAssertEqual(failedJob.errorMessageText, "No printer selected. Pick one in Make.")

        let recipeJSON = """
        {"id": "coupon", "title": "Fit coupon", "params": [{"name": "gap", "default": 0.2}], "features": ["base"]}
        """
        let recipe = try JSONDecoder().decode(RecipePublic.self, from: XCTUnwrap(recipeJSON.data(using: .utf8)))
        XCTAssertEqual(recipe.parameters?.count, 1)

        let approveJSON = """
        {"release": "r01-50fc6f", "manifest": {"schema": "form-release/1"}}
        """
        let approve = try JSONDecoder().decode(ApproveResult.self, from: XCTUnwrap(approveJSON.data(using: .utf8)))
        XCTAssertEqual(approve.release, "r01-50fc6f")
    }

    /// Regression test for build-10 `upload` failure:
    /// `GET /api/conversations/<id>` returns `events` as an integer count and `items` as the event array.
    func testDecodeConversationAttachAndDetail() throws {
        let attachJSON = """
        {
          "attachments": [
            {
              "id": "a1b2c3",
              "name": "coupon_r01.stl",
              "kind": "mesh",
              "size": 4884,
              "file": "a1b2c3-coupon_r01.stl",
              "placed": "written",
              "mesh": {"triangles": 96, "class": "small"}
            }
          ]
        }
        """
        let attach = try JSONDecoder().decode(UploadAttachmentResponse.self, from: XCTUnwrap(attachJSON.data(using: .utf8)))
        XCTAssertEqual(attach.attachments.count, 1)
        XCTAssertEqual(attach.attachments.first?.name, "coupon_r01.stl")

        let convDetailJSON = """
        {
          "id": "ba091f4c2fe7",
          "title": "New conversation",
          "project": "coupon",
          "agent": "claude",
          "model": "default",
          "effort": "",
          "created": 1734997581.0,
          "updated": 1734997581.0,
          "pinned": false,
          "messages": 0,
          "events": 2,
          "events_from": 0,
          "next": 2,
          "items": [
            {"t": "user", "text": "Check this mesh"},
            {"t": "text", "text": "Done"}
          ],
          "designs": [],
          "state": "idle",
          "live": null,
          "job": null,
          "seconds": null,
          "asking": null,
          "progress": null
        }
        """
        let conv = try JSONDecoder().decode(ConversationDetail.self, from: XCTUnwrap(convDetailJSON.data(using: .utf8)))
        XCTAssertEqual(conv.id, "ba091f4c2fe7")
        XCTAssertEqual(conv.events, 2)
        XCTAssertEqual(conv.items?.count, 2)
        XCTAssertEqual(conv.state, "idle")
    }

    func testDecodePurposeDescriptionModel() throws {
        let json = """
        {"purpose":"model","label":"Just a 3D model","process":"cnc"}
        """
        let purpose = try JSONDecoder().decode(
            PurposeDescription.self,
            from: XCTUnwrap(json.data(using: .utf8))
        )
        XCTAssertEqual(purpose.purpose, "model")
        XCTAssertNil(purpose.kind)
        XCTAssertEqual(purpose.effectiveKind, "model")
        XCTAssertEqual(purpose.label, "Just a 3D model")
        XCTAssertEqual(purpose.process, "cnc")
    }

    func testDecodeOverlayFieldPayload() throws {
        let json = """
        {
          "id": "fea.von_mises",
          "kind": "stress",
          "title": "Von Mises Stress",
          "unit": "MPa",
          "min": 0.0,
          "max": 1.0,
          "evidence_class": "computed",
          "vertex_count": 3,
          "triangle_count": 1,
          "values": "AAAAAAAAAD8AAIA/",
          "positions": "AAAAAAAAAAAAAAAAAACAPwAAAAAAAAAAAAAAAAAAgD8AAAAA",
          "indices": "AAAAAAEAAAACAAAA",
          "colors": "/wAA/wD/AP8AAP//",
          "legend": {
            "title": "Von Mises Stress",
            "unit": "MPa",
            "stops": [
              {"position": 0.0, "label": "0", "color": "#d8d3c8"},
              {"position": 1.0, "label": "1", "color": "#ffffff"}
            ]
          }
        }
        """
        let payload = try JSONDecoder().decode(
            OverlayFieldPayload.self,
            from: XCTUnwrap(json.data(using: .utf8))
        )
        XCTAssertEqual(payload.id, "fea.von_mises")
        XCTAssertEqual(payload.effectiveLegendStops.count, 2)

        let scalars = try payload.decodeScalars()
        XCTAssertEqual(scalars, [0.0, 0.5, 1.0])

        let positions = try payload.decodePositions()
        XCTAssertEqual(positions.count, 3)
        XCTAssertEqual(positions[0], SIMD3<Float>(0, 0, 0))
        XCTAssertEqual(positions[1], SIMD3<Float>(1, 0, 0))
        XCTAssertEqual(positions[2], SIMD3<Float>(0, 1, 0))

        let indices = try payload.decodeIndices()
        XCTAssertEqual(indices, [0, 1, 2])

        let colors = try XCTUnwrap(try payload.decodeColorBuffer())
        XCTAssertEqual(colors.count, 3)
        XCTAssertEqual(colors[0], SIMD4<Float>(1, 0, 0, 1))
        XCTAssertEqual(colors[1], SIMD4<Float>(0, 1, 0, 1))
        XCTAssertEqual(colors[2], SIMD4<Float>(0, 0, 1, 1))
    }

    func testDecodeBenchEntryWithRecursiveNextStep() throws {
        let json = """
        {
          "project": "bracket",
          "head": 2,
          "rule": "A run is a study of the head.",
          "entries": [
            {
              "id": "strength",
              "group": "study",
              "state": "unavailable",
              "next": {
                "kind": "setup",
                "label": "Set the material",
                "setup": "strength",
                "layers": false,
                "then": {
                  "kind": "install",
                  "module": "fea",
                  "label": "Install the Strength module"
                }
              }
            }
          ]
        }
        """
        let listing = try JSONDecoder().decode(
            BenchListing.self,
            from: try XCTUnwrap(json.data(using: .utf8))
        )
        XCTAssertEqual(listing.rule, "A run is a study of the head.")
        let entry = try XCTUnwrap(listing.entries?.first)
        XCTAssertEqual(entry.id, "strength")
        XCTAssertEqual(entry.next?.kind, "setup")
        XCTAssertEqual(entry.next?.then?.kind, "install")
        XCTAssertEqual(entry.next?.then?.module, "fea")
        XCTAssertNil(entry.next?.then?.then)

        let roundTripped = try JSONDecoder().decode(
            BenchListing.self,
            from: try JSONEncoder().encode(listing)
        )
        XCTAssertEqual(roundTripped, listing)
    }
}
