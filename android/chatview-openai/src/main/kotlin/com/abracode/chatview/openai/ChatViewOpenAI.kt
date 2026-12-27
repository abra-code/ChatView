package com.abracode.chatview.openai

// Port of Sources/OpenAI/ChatViewOpenAI.swift.

import com.abracode.chatview.ChatTransportRegistry

/**
 * Registers the `openai-sse` transport, for any server with an OpenAI-compatible /v1/chat/completions. Call once at
 * launch, before any chat view is built:
 *
 * ```kotlin
 * ChatViewOpenAI.register()
 * ```
 *
 * A host then selects it through the injected config channel:
 * `{ "protocol": "openai-sse", "transport": { "baseURL": "https://api.example.com/v1", "apiKey": "...", "model": "auto" } }`.
 *
 * The app needs the INTERNET permission. Android refuses "http" addresses unless the app's network security
 * configuration allows them, also for a server on this device or in the same network.
 *
 * The key is HOST-INJECTED at runtime and never stored by the component; do not put it in a document.
 */
object ChatViewOpenAI {
    fun register() {
        ChatTransportRegistry.shared.register("openai-sse") { config, logger ->
            OpenAIChatTransport(config, logger)
        }
    }
}
