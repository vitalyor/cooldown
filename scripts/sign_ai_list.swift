// Signs an update of the traffic filter's AI list (additions to the built-in one).
//   swift scripts/sign_ai_list.swift <key file> <list.json> <out.json>
// The key is the relay list's Ed25519 seed (base64), kept in private/, never in the repo.
// The list: {"seq": 2, "kind": "cooldown-ai-list", "networks": {"anthropic": ["…/24"]},
//            "domains": {"openai": ["sora.com"]}, "shared": [], "fake": []}
// seq must grow (the app keeps the newest). Publish out.json as ai-list.json on main.
import CryptoKit
import Foundation

let args = CommandLine.arguments
guard args.count == 4 else { print("usage: sign_ai_list.swift <key file> <list.json> <out.json>"); exit(2) }
let seedText = try String(contentsOfFile: args[1], encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
guard let seed = Data(base64Encoded: seedText), let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else {
    print("bad key file"); exit(1)
}
let list = try Data(contentsOf: URL(fileURLWithPath: args[2]))
guard let check = try JSONSerialization.jsonObject(with: list) as? [String: Any],
      check["kind"] as? String == "cooldown-ai-list", (check["seq"] as? Int ?? 0) > 0,
      ["networks", "domains"].allSatisfy({ check[$0] is [String: [String]] }), ["shared", "fake"].allSatisfy({ check[$0] is [String] }) else {
    print("the list needs kind \"cooldown-ai-list\", seq > 0, networks, domains, shared and fake"); exit(1)
}
let out = try JSONSerialization.data(withJSONObject: ["payload": list.base64EncodedString(),
                                                      "sig": try key.signature(for: list).base64EncodedString()])
try out.write(to: URL(fileURLWithPath: args[3]))
print("signed seq \(check["seq"]!) → \(args[3])")
