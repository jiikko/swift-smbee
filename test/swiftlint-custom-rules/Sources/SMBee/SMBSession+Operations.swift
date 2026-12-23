// Fixture for no_command_transaction_outside_commands (issue 0326): only one of the files of SMBSession is left out.
extension SMBSession {
    func flushAndCloseFixture() async throws {
        _ = try await commandTransaction("FLUSH") { _, _ in [] } // expect: no_command_transaction_outside_commands
    }
}
