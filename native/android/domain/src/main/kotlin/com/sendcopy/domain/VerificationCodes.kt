package com.sendcopy.domain

import java.time.Duration
import java.time.Instant

/** A notification of another app. SendCopy looks only for a verification code in it and never keeps its text. */
class PhoneNotice(
    /** Stays the same when the app changes its notification. */
    val key: String,
    /** The ID of the app that shows it. */
    val app: String,
    private val isOngoing: Boolean = false,
    private val isGroupSummary: Boolean = false,
    /** Reads what it says. Only for a notification that [counts], and only while the user wants that. */
    val read: () -> NoticeContent,
) {
    /** Whether it can be a message of one of these [apps]. A summary only repeats other notifications. */
    fun counts(apps: Set<String>) = app in apps && !isOngoing && !isGroupSummary
}

/** One message of a conversation. [sender] is null when the app does not tell it. */
class NoticeMessage(val text: String, val sender: String?)

/** What a notification says. */
class NoticeContent(
    title: String = "",
    text: String? = null,
    longText: String? = null,
    lines: List<String> = emptyList(),
    /** The newest one is the last. */
    messages: List<NoticeMessage> = emptyList(),
) {
    /** Who sent the message, for people. The title of a conversation can be anything, so it is no sender. */
    val source: String = if (messages.isEmpty()) title else messages.last().sender.orEmpty()

    /**
     * Where the code can be, the newest first. The text is what the app shows of a closed notification, and it adds new lines
     * below the old ones. The earlier messages of a conversation hold only old codes. The title is not here, because the
     * number of a sender can look like a code.
     */
    val texts: List<String> =
        (if (messages.isNotEmpty()) listOf(messages.last().text) else listOfNotNull(text, longText) + lines.asReversed()).filter { it.isNotBlank() }.distinct()
}

/** Knows which code came from which notification, because an app shows the same notification again and again. Only in the memory. */
class SeenCodes {
    private val seen = LinkedHashSet<Pair<String, String>>()

    /** The first of [codes] that this notification did not have before. The others are old from now on, also those that nobody sent. */
    fun newest(key: String, codes: List<String>): String? {
        val new = codes.filter { seen.add(key to it) }
        while (seen.size > LIMIT) seen.remove(seen.first())
        return new.firstOrNull()
    }

    private companion object {
        const val LIMIT = 50
    }
}

/** A verification code on its way to the chosen computers. Nobody needs it after a minute. */
class CodeOrder(val key: String, val code: String, val source: String, val app: String, receivers: Set<String>, now: Instant) {
    private val end = now + PATIENCE
    private val waiting = receivers.associateWith { Instant.MIN }.toMutableMap()
    private val running = mutableSetOf<String>()

    /** Android did not let the service run for it. The code can arrive nevertheless. */
    var isRefused = false

    /** A computer that should have the code did not get it. */
    val isLost get() = waiting.isNotEmpty()

    /** Nothing is left to do. A code that is being sent still gets its answer. */
    fun isOver(now: Instant) = running.isEmpty() && (waiting.isEmpty() || now >= end)

    /** The other computers do not get the code any more. */
    fun keep(receivers: Set<String>) {
        waiting.keys.retainAll(receivers)
    }

    /** Only a computer that got nothing is tried again. Without a receipt the code may be there, or the computer does not want it. */
    fun answered(receiver: String, gotNothing: Boolean, now: Instant) {
        running -= receiver
        if (!gotNothing) waiting -= receiver else if (receiver in waiting) waiting[receiver] = now + PAUSE
    }

    internal fun isFor(receiver: String, now: Instant) = receiver in running || (receiver in waiting && now < end)

    /** False while it is on its way, and shortly after a failure. */
    internal fun start(receiver: String, now: Instant) = receiver !in running && now >= waiting.getValue(receiver) && running.add(receiver)

    companion object {
        val PATIENCE: Duration = Duration.ofMinutes(1)
        val PAUSE: Duration = Duration.ofSeconds(3)
    }
}

/** A newer code of the same notification takes the place of one that did not arrive yet. */
fun List<CodeOrder>.adding(order: CodeOrder): List<CodeOrder> {
    for (old in this) if (old.key == order.key) old.keep(emptySet())
    // The service is not started again while another code needs it.
    order.isRefused = any { it.isRefused }
    return this + order
}

/**
 * What is sent now. Each order needs [CodeOrder.answered] afterwards. A computer gets one code after another, because the
 * last one stays on its clipboard.
 */
fun List<CodeOrder>.next(online: Set<String>, now: Instant): List<Pair<CodeOrder, String>> =
    online.mapNotNull { receiver -> find { it.isFor(receiver, now) }?.takeIf { it.start(receiver, now) }?.let { it to receiver } }
