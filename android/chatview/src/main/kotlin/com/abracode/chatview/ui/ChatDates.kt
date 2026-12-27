package com.abracode.chatview.ui

import android.content.Context
import androidx.compose.runtime.Composable
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.LifecycleStartEffect
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.Locale

/**
 * Dates and times as the user has them: the language, the time zone, and the choice between 12 and 24 hours, which
 * DateTimeFormatter does not know about. Equal ones write the same.
 *
 * @param uses24Hours Null leaves it to the language.
 * @param today Is part of it, so that "Today" does not stay on a message when the app comes back on another day.
 */
internal data class ChatDates(
    val locale: Locale = Locale.getDefault(),
    val zone: ZoneId = ZoneId.systemDefault(),
    val uses24Hours: Boolean? = null,
    val today: LocalDate = LocalDate.now(zone),
) {
    private val date by lazy { DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM).withLocale(locale) }

    private val time by lazy {
        when (uses24Hours) {
            null -> DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT).withLocale(locale)
            else -> best(if (uses24Hours) "Hm" else "hm")
        }
    }

    private val dateAndTime by lazy {
        when (uses24Hours) {
            null -> DateTimeFormatter.ofLocalizedDateTime(FormatStyle.MEDIUM, FormatStyle.SHORT).withLocale(locale)
            else -> best(if (uses24Hours) "yMMMdHm" else "yMMMdhm")
        }
    }

    private fun best(skeleton: String): DateTimeFormatter =
        DateTimeFormatter.ofPattern(android.text.format.DateFormat.getBestDateTimePattern(locale, skeleton), locale)

    /** A short clock time, such as "3:04 PM". */
    fun time(instant: Instant): String = time.format(instant.atZone(zone))

    fun dateAndTime(instant: Instant): String = dateAndTime.format(instant.atZone(zone))

    /** "Today", "Yesterday" or a date. */
    fun day(instant: Instant): String {
        val day = instant.atZone(zone).toLocalDate()
        return when (day) {
            today -> "Today"
            today.minusDays(1) -> "Yesterday"
            else -> date.format(day)
        }
    }
}

/** Those of the chat around. */
internal val LocalChatDates = compositionLocalOf { ChatDates() }

/** Read again when the app comes back to the screen, as the user may have been in the settings, or the day may be another. */
@Composable
internal fun rememberChatDates(): ChatDates {
    val context = LocalContext.current
    val configuration = LocalConfiguration.current
    var dates by remember(configuration) { mutableStateOf(chatDates(context, configuration.locales[0])) }
    LifecycleStartEffect(configuration) {
        dates = chatDates(context, configuration.locales[0])
        onStopOrDispose { }
    }
    return dates
}

private fun chatDates(context: Context, locale: Locale) =
    ChatDates(locale, ZoneId.systemDefault(), android.text.format.DateFormat.is24HourFormat(context))
