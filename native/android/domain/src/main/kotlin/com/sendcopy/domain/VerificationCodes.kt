package com.sendcopy.domain

import java.time.Duration
import java.time.Instant

/** A notification of another app. SendCopy looks only for a verification code in it and never keeps its text. */
class PhoneNotice(
    /** Stays the same when the app changes its notification. */
    val key: String,
    /** The ID of the app that shows it. */
    val app: String,
    /** The sender of the message. It is no place for a code, because the number of a sender can look like one. */
    val title: String = "",
    private val text: String? = null,
    private val longText: String? = null,
    private val lines: List<String> = emptyList(),
    /** The messages of a conversation, the newest one last. */
    private val messages: List<String> = emptyList(),
    private val isOngoing: Boolean = false,
    private val isGroupSummary: Boolean = false,
) {
    /** Whether it can be a message of one of these [apps]. A summary only repeats other notifications. */
    fun counts(apps: Set<String>) = app in apps && !isOngoing && !isGroupSummary

    /** Where the code can be, in this order. The earlier messages of a conversation hold only old codes. */
    val texts: List<String>
        get() = (if (messages.isNotEmpty()) listOf(messages.last()) else listOfNotNull(text, longText) + lines).filter { it.isNotBlank() }.distinct()
}

/** Knows which code came from which notification, because an app shows the same notification again and again. Only in the memory. */
class SeenCodes {
    private val codes = LinkedHashSet<Pair<String, String>>()

    /** False for a code that this notification had before. */
    fun isNew(key: String, code: String): Boolean {
        if (!codes.add(key to code)) return false
        if (codes.size > LIMIT) codes.remove(codes.first())
        return true
    }

    private companion object {
        const val LIMIT = 50
    }
}

/** A verification code on its way to the chosen computers. Nobody needs it after a minute. */
class CodeOrder(val code: String, val source: String, val app: String, receivers: Set<String>, now: Instant) {
    private val end = now + PATIENCE
    private val waiting = receivers.associateWith { Instant.MIN }.toMutableMap()
    private val running = mutableSetOf<String>()

    /** Nothing is left to do. A code that is being sent still gets its answer. */
    fun isOver(now: Instant) = running.isEmpty() && (waiting.isEmpty() || now >= end)

    /** The computers of [online] that get the code now. Each needs [answered] afterwards. */
    fun next(online: Set<String>, now: Instant): List<String> {
        if (now >= end) return emptyList()
        return waiting.filter { (id, start) -> id in online && id !in running && now >= start }.keys.toList().also(running::addAll)
    }

    /** Only a computer that got nothing is tried again. Without a receipt the code may be there, or the computer does not want it. */
    fun answered(receiver: String, gotNothing: Boolean, now: Instant) {
        running -= receiver
        if (gotNothing) waiting[receiver] = now + PAUSE else waiting -= receiver
    }

    companion object {
        val PATIENCE: Duration = Duration.ofMinutes(1)
        val PAUSE: Duration = Duration.ofSeconds(3)
    }
}
