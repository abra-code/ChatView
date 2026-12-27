package com.abracode.chatview

import com.abracode.chatview.ui.ChatDates
import com.abracode.chatview.ui.sessionEventLines
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.util.Locale

class ChatDatesTest {
    private val moment = Instant.parse("2026-08-17T22:42:00Z")
    private val london = ChatDates(Locale.UK, ZoneId.of("Europe/London"))

    @Test
    fun aTimeIsInTheZoneAndTheLanguage() {
        assertEquals("23:42", london.time(moment))
        val time = ChatDates(Locale.US, ZoneId.of("America/New_York")).time(moment)
        assertTrue(time, time.startsWith("6:42"))
    }

    @Test
    fun aDayIsInTheZone() {
        assertEquals("17 Aug 2026", london.day(moment))
        assertEquals("18 Aug 2026", london.copy(zone = ZoneId.of("Asia/Tokyo")).day(moment))
        assertEquals("Today", ChatDates().day(Instant.now()))
        assertEquals("Today", london.copy(today = LocalDate.of(2026, 8, 17)).day(moment))
        assertEquals("Yesterday", london.copy(today = LocalDate.of(2026, 8, 18)).day(moment))
    }

    @Test
    fun aSessionMarkerUsesThem() {
        val event = SessionEvent(id = "s", kind = SessionEvent.Kind.RESUMED, timestamp = moment.toString())
        assertEquals(london.dateAndTime(moment), sessionEventLines(event, dates = london).timestamp)
    }
}
