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

struct OptionFixtures {
    @Option(name: .long, parsing: .upToNextOption, help: "x") var list: [String] = [] // expect: smbcli_option_takes_url
    let strategy: ArrayParsingStrategy = .upToNextOption // expect: smbcli_option_takes_url
    @Option(parsing: ArrayParsingStrategy.remaining) var rest: [String] = [] // expect: smbcli_option_takes_url
    @Option(
        name: .long,
        // expect-next: smbcli_option_takes_url
        parsing:
            .remaining
    )
    var wrapped: [String] = []
    @Option(
        name: .long,
        // expect-next: smbcli_option_takes_url
        defaultAsFlag:
            "smbcli.log"
    )
    var log: String?

    @Option(parsing: .unconditionalSingleValue) var dashed: [String] = [] // clean: smbcli_option_takes_url
    @Option(name: .long, defaultAsFlag: .auto, help: "x") var color: Color? // clean: smbcli_option_takes_url
    @Option(name: .long, defaultAsFlag: 3) var retries: Int? // clean: smbcli_option_takes_url
    @Argument(
        // Every URL that follows.
        parsing: .remaining, // clean: smbcli_option_takes_url
        help: "x"
    )
    var urls: [String] = []
    let left = Cursor(parsing: input.remaining) // clean: smbcli_option_takes_url
    let text = "parsing: .upToNextOption" // clean: smbcli_option_takes_url
    // Not `parsing: .remaining`, which takes the URL. // clean: smbcli_option_takes_url
    /// Not `.upToNextOption`, which takes the URL. // clean: smbcli_option_takes_url
}
