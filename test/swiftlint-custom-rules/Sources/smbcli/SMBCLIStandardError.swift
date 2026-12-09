// Fixture for bin/ci/test-swiftlint-custom-rules (issue 239): the shared writer is the one place that touches stderr.

import Foundation

func writeStandardError(_ data: Data) {
    FileHandle.standardError.write(data) // clean: smbcli_stderr_through_shared_writer
}
