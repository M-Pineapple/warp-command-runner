import XCTest
import Foundation
import MCP
@testable import WarpCommandRunner

/// Gemini's function-declaration validator rejects `type: array` without `items`.
/// Walk the same catalog `tools/list` returns.
final class ToolSchemaTests: XCTestCase {

    func testEveryArrayPropertyDeclaresItems() throws {
        let tools = registeredMCPTools()
        XCTAssertEqual(tools.count, 40)

        var missing: [String] = []
        for tool in tools {
            collectArraysMissingItems(tool.inputSchema, path: tool.name, into: &missing)
        }
        XCTAssertTrue(missing.isEmpty, "array schemas missing items: \(missing.joined(separator: ", "))")

        let pipeline = try XCTUnwrap(tools.first { $0.name == "execute_pipeline" })
        let steps = try XCTUnwrap(property(named: "steps", in: pipeline.inputSchema))
        XCTAssertEqual(steps.objectValue?["type"]?.stringValue, "array")
        let stepItems = try XCTUnwrap(steps.objectValue?["items"]?.objectValue)
        XCTAssertEqual(stepItems["type"]?.stringValue, "object")
        let stepProperties = try XCTUnwrap(stepItems["properties"]?.objectValue)
        XCTAssertEqual(stepProperties["command"]?.objectValue?["type"]?.stringValue, "string")
        XCTAssertEqual(stepProperties["on_fail"]?.objectValue?["type"]?.stringValue, "string")
        XCTAssertEqual(stepProperties["name"]?.objectValue?["type"]?.stringValue, "string")
        XCTAssertEqual(stepProperties["working_directory"]?.objectValue?["type"]?.stringValue, "string")
        XCTAssertEqual(stepItems["required"]?.arrayValue?.compactMap(\.stringValue), ["command"])

        let saveProfile = try XCTUnwrap(tools.first { $0.name == "save_workspace_profile" })
        let defaultCommands = try XCTUnwrap(property(named: "default_commands", in: saveProfile.inputSchema))
        XCTAssertEqual(defaultCommands.objectValue?["type"]?.stringValue, "array")
        XCTAssertEqual(defaultCommands.objectValue?["items"]?.objectValue?["type"]?.stringValue, "string")
    }

    private func property(named name: String, in schema: Value) -> Value? {
        schema.objectValue?["properties"]?.objectValue?[name]
    }

    private func collectArraysMissingItems(_ value: Value, path: String, into missing: inout [String]) {
        switch value {
        case .object(let object):
            if object["type"]?.stringValue == "array", object["items"] == nil {
                missing.append(path)
            }
            for (key, child) in object {
                collectArraysMissingItems(child, path: "\(path).\(key)", into: &missing)
            }
        case .array(let array):
            for (index, child) in array.enumerated() {
                collectArraysMissingItems(child, path: "\(path)[\(index)]", into: &missing)
            }
        default:
            break
        }
    }
}
