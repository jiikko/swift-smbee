// Fixture for bin/ci/test-swiftlint-custom-rules (issue 239): the rule's own excluded file may split on "/".

func separatorHome(_ path: String) -> [Substring] {
    path.split(separator: "/") // clean: no_character_based_smb_path_separator
}
