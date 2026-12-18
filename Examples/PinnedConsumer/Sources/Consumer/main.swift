import SMBee

// Link a public API without contacting a server or reading credentials.
let policy = SMBSecurityPolicy(requireEncryption: true, minimumDialect: .smb311)
print(policy.requireEncryption ? "Encryption required" : "Encryption optional")
