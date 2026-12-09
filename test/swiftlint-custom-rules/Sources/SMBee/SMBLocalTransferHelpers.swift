// Fixture for bin/ci/test-swiftlint-custom-rules (issue 239): the helper is the one place that calls replaceItemAt.

func smbReplaceItem(at destination: URL, with source: URL, fileManager: FileManager) throws {
    _ = try fileManager.replaceItemAt(destination, withItemAt: source) // clean: no_direct_replace_item_at
}
