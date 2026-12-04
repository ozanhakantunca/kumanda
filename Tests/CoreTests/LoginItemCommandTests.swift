import Foundation
import Testing
@testable import KumandaCore

struct LoginItemCommandTests {
    @Test func parsesLoginItem() throws {
        #expect(try CLIParser.parse(["login-item"]).get() == .loginItem(enable: nil))
        #expect(try CLIParser.parse(["login-item", "on"]).get() == .loginItem(enable: true))
        #expect(try CLIParser.parse(["login-item", "off"]).get() == .loginItem(enable: false))
        #expect((try? CLIParser.parse(["login-item", "maybe"]).get()) == nil)
        #expect((try? CLIParser.parse(["login-item", "on", "off"]).get()) == nil)
    }

    @Test func requestValidation() throws {
        try ControlRequest(command: .loginItem, enable: true).validate()
        try ControlRequest(command: .loginItem).validate()
        #expect(throws: ControlRequest.Invalid.self) { try ControlRequest(command: .status, enable: true).validate() }
        #expect(throws: ControlRequest.Invalid.self) { try ControlRequest(command: .loginItem, port: 1).validate() }
        let data = try ControlProtocol.encode(ControlRequest(command: .loginItem, enable: false))
        #expect(String(decoding: data, as: UTF8.self).contains("\"command\":\"login-item\""))
    }
}
