// The former installer file is no longer exempt from no_direct_replace_item_at.

func invalidDirectReplacementOutsideInstaller(at destination: URL, with source: URL, fileManager: FileManager) throws {
    _ = try fileManager.replaceItemAt(destination, withItemAt: source) // expect: no_direct_replace_item_at
}
