// Fixture for bin/ci/test-swiftlint-custom-rules (issue 239).

import Foundation

func stderrFixtures(_ data: Data) {
    FileHandle.standardError.write(data) // expect: smbcli_stderr_through_shared_writer
    fputs("message\n", stderr) // expect: smbcli_stderr_through_shared_writer
    let handle = FileHandle(fileDescriptor: 2) // expect: smbcli_stderr_through_shared_writer
    let other = FileHandle(fileDescriptor: STDERR_FILENO) // expect: smbcli_stderr_through_shared_writer
    writeStandardError("message") // clean: smbcli_stderr_through_shared_writer
    let text = "FileHandle.standardError" // clean: smbcli_stderr_through_shared_writer
    _ = (handle, other, text)
}

func stdoutFixtures(_ data: Data, name: String) {
    print(name) // expect: smbcli_stdout_through_shared_writer
    print("x", terminator: "") // expect: smbcli_stdout_through_shared_writer
    Swift.print(name) // expect: smbcli_stdout_through_shared_writer
    output.print(name) // clean: smbcli_stdout_through_shared_writer
    FileHandle.standardOutput.write(data) // expect: smbcli_stdout_through_shared_writer
    let handle = FileHandle(fileDescriptor: 1) // expect: smbcli_stdout_through_shared_writer
    let other = FileHandle(fileDescriptor: STDOUT_FILENO) // expect: smbcli_stdout_through_shared_writer
    printLine(name) // clean: smbcli_stdout_through_shared_writer
    printJSON(name) // clean: smbcli_stdout_through_shared_writer
    debugPrint(name) // clean: smbcli_stdout_through_shared_writer
    let text = "print(name)" // clean: smbcli_stdout_through_shared_writer
    _ = (handle, other, text)
}
