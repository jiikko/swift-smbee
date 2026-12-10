// Fixture for bin/ci/test-swiftlint-custom-rules (issue 239): the shared writer is the one place that touches stderr and stdout.

import Foundation

func writeStandardError(_ data: Data) {
    FileHandle.standardError.write(data) // clean: smbcli_stderr_through_shared_writer
}

func printLine(_ line: String) {
    print(line) // clean: smbcli_stdout_through_shared_writer
    FileHandle.standardOutput.write(Data(line.utf8)) // clean: smbcli_stdout_through_shared_writer
}
