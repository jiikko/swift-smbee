// Fixture for bin/ci/test-swiftlint-custom-rules (issue 239): the factory is the one place that builds sessions directly.

func buildSession() -> SMBSession {
    SMBSession(transport: transport) // clean: no_direct_smb_session_init
}
