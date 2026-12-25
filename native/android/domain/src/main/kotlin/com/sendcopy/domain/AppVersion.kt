package com.sendcopy.domain

/** A version such as `1.4.2`. A tag can start with `v`. Tags of test versions, such as `1.5.0-beta`, are not versions. */
@ConsistentCopyVisibility
data class AppVersion private constructor(private val major: Int, private val minor: Int, private val patch: Int) : Comparable<AppVersion> {
    override fun compareTo(other: AppVersion) = compareValuesBy(this, other, { it.major }, { it.minor }, { it.patch })
    override fun toString() = "$major.$minor.$patch"

    companion object {
        private val FORM = Regex("""v?(\d{1,6})\.(\d{1,6})\.(\d{1,6})""")

        fun read(text: String): AppVersion? = FORM.matchEntire(text)?.destructured?.let { (major, minor, patch) -> AppVersion(major.toInt(), minor.toInt(), patch.toInt()) }
    }
}
