import Foundation
import Security

// Private stdin/stdout bridge used only by the Python backend. Secrets never enter argv/files.
let input = FileHandle.standardInput.readDataToEndOfFile()
var response: [String: Any]
do {
    guard let args = try JSONSerialization.jsonObject(with: input) as? [String: Any],
          let command = args["command"] as? String else { throw NSError(domain: "TokenVault", code: 1) }
    let namespace = args["namespace"] as? String ?? "google"
    guard ["google", "feeds"].contains(namespace) else { throw NSError(domain: "TokenVault", code: 3) }
    let service = namespace == "feeds" ? "local.meetingnotes.calendar.feeds" : "local.meetingnotes.google.accounts"
    let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service, kSecAttrAccount as String: "oauth"]
    if command == "get" {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne]) { _, value in value } as CFDictionary, &result)
        if status == errSecItemNotFound { response = ["ok": true, "value": [:]] }
        else if status == errSecSuccess, let data = result as? Data {
            response = ["ok": true, "value": try JSONSerialization.jsonObject(with: data)]
        } else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    } else if command == "set", let value = args["value"] as? [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: value)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging([kSecValueData as String: data,
                kSecAttrLabel as String: namespace == "feeds" ? "Meeting Notes · private calendar links" : "Meeting Notes · Google Calendar accounts"]) { _, value in value } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        response = ["ok": true]
    } else { throw NSError(domain: "TokenVault", code: 2) }
} catch {
    response = ["ok": false, "error": "macOS Keychain access failed (\((error as NSError).code)). Allow the Meeting Notes token helper to access its Google credentials, then retry."]
}
let data = try JSONSerialization.data(withJSONObject: response)
FileHandle.standardOutput.write(data)
FileHandle.standardOutput.write(Data([10]))
