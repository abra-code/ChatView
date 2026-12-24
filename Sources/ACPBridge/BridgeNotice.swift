// Sources/ACPBridge/BridgeNotice.swift
//
// What a client gets in place of a message over ACPBridgeProtocol.maximumMessageSize: the same message with a short
// text for its content. The short fields that the client acts on stay, so a tool call still completes and a client
// still knows its own prompt.

#if os(macOS)

import Foundation
import ChatViewACP

enum BridgeNotice {
    static let text = "This content is longer than \(ACPBridgeProtocol.maximumMessageText) and cannot be shown here."

    /// The longest field that is kept, in characters.
    private static let keptLength = 1000

    /// A notification of the session log.
    static func replacing(_ envelope: [String: Any]) -> [String: Any] {
        let params = (envelope["params"] as? [String: Any]) ?? [:]
        var short = kept(["seq", "turn", "echoKey", "stopReason", "reason", "requestKey", "outcome", "optionId"], of: params)
        short["sessionId"] = params["sessionId"]
        if let update = params["update"] as? [String: Any] {
            short["update"] = replacing(update: update)
        } else {
            short["content"] = [textBlock]
        }
        var result = envelope
        result["params"] = short
        return result
    }

    private static func replacing(update: [String: Any]) -> [String: Any] {
        let kind = update["sessionUpdate"] as? String
        switch kind {
        case "tool_call", "tool_call_update":
            return replacing(toolCall: update)
        case "user_message_chunk", "agent_thought_chunk":
            return ["sessionUpdate": kind ?? "", "content": textBlock]
        default:
            // The others, a plan for example, have no place for a text.
            return ["sessionUpdate": "agent_message_chunk", "content": textBlock]
        }
    }

    /// The parameters of a permission request, when they are over the limit; nil when they are not. A client that
    /// cannot take the request would never get to answer it.
    static func replacing(permission params: [String: Any], limit: Int = ACPBridgeProtocol.maximumMessageSize) -> [String: Any]? {
        // What the connection adds: the id, the method, the braces.
        let envelopeSize = 200
        guard let toolCall = params["toolCall"] as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: params), data.count + envelopeSize > limit else {
            return nil
        }
        var short = params
        short["toolCall"] = replacing(toolCall: toolCall)
        return short
    }

    private static func replacing(toolCall: [String: Any]) -> [String: Any] {
        var short = kept(["sessionUpdate", "toolCallId", "title", "kind", "status"], of: toolCall)
        short["content"] = [["type": "content", "content": textBlock] as [String: Any]]
        return short
    }

    private static var textBlock: [String: Any] {
        ["type": "text", "text": text]
    }

    private static func kept(_ keys: [String], of object: [String: Any]) -> [String: Any] {
        object.filter { key, value in
            keys.contains(key) && ((value as? String).map { $0.count <= keptLength } ?? (value is NSNumber))
        }
    }
}

#endif
