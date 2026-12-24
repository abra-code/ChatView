package com.abracode.chatview.ui

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberUpdatedState

/**
 * What ChatView's `enabled` says, for every control below it. With false nothing can be pressed or written, and no
 * link opens; one can still scroll and select. SwiftUI does the same with `.disabled(true)` around the Swift view.
 */
internal val LocalChatEnabled = compositionLocalOf { true }

/**
 * Calls [close] when the chat becomes disabled, for a menu that is open then. The menu does not come back by itself when
 * the chat is enabled again. The web version closes its menus in the same way.
 */
@Composable
internal fun CloseWhenDisabled(close: () -> Unit) {
    val isEnabled = LocalChatEnabled.current
    val latestClose by rememberUpdatedState(close)
    LaunchedEffect(isEnabled) { if (!isEnabled) latestClose() }
}
