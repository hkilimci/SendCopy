package com.sendcopy.presentation

import com.sendcopy.domain.ClipKind
import java.text.DecimalFormat
import java.time.Duration
import java.time.Instant
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.util.Locale

/** Short texts for values. */
object Texts {
    private const val KB = 1024.0

    fun size(bytes: Long): String = when {
        bytes == 1L -> "1 byte"
        bytes < KB -> "$bytes bytes"
        bytes < KB * KB -> "${DecimalFormat("0.#").format(bytes / KB)} KB"
        bytes < KB * KB * KB -> "${DecimalFormat("0.#").format(bytes / (KB * KB))} MB"
        else -> "${DecimalFormat("0.##").format(bytes / (KB * KB * KB))} GB"
    }

    /** The relay counts its days in UTC. */
    fun day(time: Instant): String = DateTimeFormatter.ofPattern("MMMM d", Locale.ENGLISH).withZone(ZoneOffset.UTC).format(time)

    /** Changes at most once a minute. */
    fun age(age: Duration): String = when {
        age.toMinutes() < 1 -> "now"
        age.toHours() < 1 -> "${age.toMinutes()} min"
        age.toDays() < 1 -> "${age.toHours()} hr"
        age.toDays() < 2 -> "1 day"
        else -> "${age.toDays()} days"
    }

    fun kind(kind: ClipKind) = if (kind == ClipKind.RichText) "Rich text" else kind.name

    fun platform(platform: String) = when (platform.lowercase()) {
        "windows" -> "Windows"
        "macos" -> "macOS"
        "ios" -> "iOS"
        "android" -> "Android"
        "linux" -> "Linux"
        "" -> "Device"
        else -> platform
    }

    fun keepDays(days: Int) = if (days == 0) "No time limit" else count(days, "day")

    fun count(count: Int, noun: String) = if (count == 1) "1 $noun" else "$count ${noun}s"
}
