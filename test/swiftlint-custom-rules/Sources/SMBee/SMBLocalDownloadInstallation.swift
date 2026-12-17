// The dedicated installer is the only file exempt from no_direct_replace_item_at.

func smbReplaceItem(at destination: URL, with source: URL, fileManager: FileManager) throws {
    _ = try fileManager.replaceItemAt(destination, withItemAt: source) // clean: no_direct_replace_item_at
}
