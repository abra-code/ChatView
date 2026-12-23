package com.abracode.chatview

// On device: the arrow of an open row points down in both reading directions. The icon is mirrored in right-to-left
// text, so it has to turn the other way there.

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toPixelMap
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.captureToImage
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.unit.LayoutDirection
import com.abracode.chatview.ui.DisclosureChevron
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test

class DisclosureChevronInstrumentedTest {

    @get:Rule
    val rule = createComposeRule()

    /** Where the arrow points: its tip is the edge of the drawing where the ink is narrowest. */
    private fun direction(tag: String): String {
        val pixels = rule.onNodeWithTag(tag).captureToImage().toPixelMap()
        val ink = (0 until pixels.width).flatMap { x -> (0 until pixels.height).map { y -> x to y } }
            .filter { (x, y) -> pixels[x, y].red < 0.6f }
        val left = ink.minOf { it.first }
        val right = ink.maxOf { it.first }
        val top = ink.minOf { it.second }
        val bottom = ink.maxOf { it.second }
        fun spread(values: List<Int>) = values.max() - values.min()
        return if (right - left > bottom - top) {
            val above = spread(ink.filter { it.second == top }.map { it.first })
            val below = spread(ink.filter { it.second == bottom }.map { it.first })
            if (below < above) "down" else "up"
        } else {
            val atLeft = spread(ink.filter { it.first == left }.map { it.second })
            val atRight = spread(ink.filter { it.first == right }.map { it.second })
            if (atRight < atLeft) "right" else "left"
        }
    }

    @Test
    fun theArrowPointsDownWhenOpenInBothDirections() {
        rule.setContent {
            MaterialTheme {
                Box(Modifier.background(Color.White)) {
                    Column {
                        for (layout in LayoutDirection.entries) {
                            CompositionLocalProvider(LocalLayoutDirection provides layout) {
                                for (open in listOf(false, true)) {
                                    Box(Modifier.background(Color.White).testTag("$layout $open")) { DisclosureChevron(open) }
                                }
                            }
                        }
                    }
                }
            }
        }
        assertEquals("right", direction("Ltr false"))
        assertEquals("down", direction("Ltr true"))
        assertEquals("left", direction("Rtl false"))
        assertEquals("down", direction("Rtl true"))
    }
}
