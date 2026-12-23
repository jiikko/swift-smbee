// Fixture for no_command_transaction_outside_commands (issue 0326): the functions of the commands are the ones that call it.
extension SMBSession {
    func flushFixture() async throws {
        _ = try await commandTransaction("FLUSH") { _, _ in [] } // clean: no_command_transaction_outside_commands
    }
}
