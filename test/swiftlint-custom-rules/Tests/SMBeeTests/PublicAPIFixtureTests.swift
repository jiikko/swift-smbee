// Fixture for bin/ci/test-swiftlint-custom-rules (issue 212). Not compiled: no target includes this directory.
// The file name carries "PublicAPI", so no_testable_import_in_public_contract_tests covers it.

@testable import SMBee // expect: no_testable_import_in_public_contract_tests
import SMBee // clean: no_testable_import_in_public_contract_tests
@_private(sourceFile: "SMBClient.swift") import SMBee // expect: no_testable_import_in_public_contract_tests
@testable // expect: no_testable_import_in_public_contract_tests
import struct SMBee.SMBError
// A comment that says @testable is not flagged. // clean: no_testable_import_in_public_contract_tests
let note = "@testable" // clean: no_testable_import_in_public_contract_tests
