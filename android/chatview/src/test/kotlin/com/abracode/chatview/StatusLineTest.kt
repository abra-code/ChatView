package com.abracode.chatview

import com.abracode.chatview.ui.MIDDLE_DOT
import com.abracode.chatview.ui.usageText
import org.junit.Assert.assertEquals
import org.junit.Test
import java.util.Locale

class StatusLineTest {

    private fun text(used: Int, size: Int? = null, cost: Double? = null, currency: String? = null) =
        usageText(UsageInfo(used, size, cost, currency))

    @Test
    fun usageText_shortensLargeNumbers() {
        assertEquals("0 tokens", text(0))
        assertEquals("999 tokens", text(999))
        assertEquals("1.0k tokens", text(1000))
        assertEquals("2.4k / 200.0k tokens", text(2350, 200_000))
        assertEquals("half to even, as in Swift", "2.2k tokens", text(2250))
        assertEquals("a size of 0 is not known", "5 tokens", text(5, 0))
    }

    @Test
    fun usageText_showsACostWhenThereIsOne() {
        assertEquals("5 tokens", text(5, cost = 0.0, currency = "USD"))
        assertEquals("5 tokens", text(5, cost = Double.POSITIVE_INFINITY, currency = "USD"))
        assertEquals("5 tokens $MIDDLE_DOT $0.0123", text(5, cost = 0.01234, currency = "USD"))
        assertEquals("5 tokens $MIDDLE_DOT 1.5000 EUR", text(5, cost = 1.5, currency = "EUR"))
        assertEquals("5 tokens $MIDDLE_DOT 1.5000", text(5, cost = 1.5))
    }

    @Test
    fun usageText_isTheSameInEveryLanguage() {
        val before = Locale.getDefault()
        try {
            Locale.setDefault(Locale.GERMANY)
            assertEquals("2.4k tokens $MIDDLE_DOT $0.5000", text(2350, cost = 0.5, currency = "USD"))
        } finally {
            Locale.setDefault(before)
        }
    }
}
