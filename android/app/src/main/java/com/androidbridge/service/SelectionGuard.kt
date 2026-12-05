package com.androidbridge.service

/** Pure, conservative rules for an on-demand My Files selection snapshot. */
internal object SelectionGuard {
    private const val MAX_COUNT = 1_000_000

    // Exactly one run of Unicode decimal digits; punctuation-separated numbers are ambiguous.
    fun parseCount(value: CharSequence?): Int? {
        val text = value?.toString()?.trim().orEmpty()
        if (text.isEmpty()) return null
        var count = 0
        var runs = 0
        var inDigits = false
        var offset = 0
        while (offset < text.length) {
            val cp = Character.codePointAt(text, offset)
            val digit = if (Character.getType(cp) == Character.DECIMAL_DIGIT_NUMBER.toInt()) Character.digit(cp, 10) else -1
            if (digit >= 0) {
                if (!inDigits) {
                    if (offset > 0 && (text[offset - 1] == '-' || text[offset - 1] == '−')) return null
                    runs++
                    if (runs > 1) return null
                    inDigits = true
                }
                if (count > (MAX_COUNT - digit) / 10) return null
                count = count * 10 + digit
            } else {
                inDigits = false
            }
            offset += Character.charCount(cp)
        }
        return count.takeIf { runs == 1 && it in 1..MAX_COUNT }
    }

    fun headerCount(text: CharSequence?, description: CharSequence?): Int? {
        val values = listOfNotNull(text, description).filter { it.toString().isNotBlank() }
        if (values.isEmpty()) return null
        val counts = values.map { parseCount(it) ?: return null }.distinct()
        return counts.singleOrNull()
    }

    const val MY_FILES = "com.sec.android.app.myfiles"
    const val ACTION_MODE = "$MY_FILES:id/action_mode_bar"
    const val TITLE = "$MY_FILES:id/title"
    const val RECYCLER = "$MY_FILES:id/recycler_view"
    const val ROW = "$MY_FILES:id/contents_container"
    const val CHECKBOX = "$MY_FILES:id/checkbox"

    fun isHeaderTitle(pkg: String?, id: String?, inHeader: Boolean): Boolean =
        pkg == MY_FILES && id == TITLE && inHeader

    fun isHeaderCheckbox(pkg: String?, id: String?, inHeader: Boolean): Boolean =
        pkg == MY_FILES && id == CHECKBOX && inHeader

    fun isEligibleRow(pkg: String?, inHeader: Boolean, inRow: Boolean): Boolean =
        pkg != MY_FILES || (inRow && !inHeader)

    enum class Decision { SINGLE_OR_NO_SELECTION, COMPLETE, PARTIAL, UNKNOWN }

    fun decide(reported: Int?, checkedGroups: Int, resolvedCount: Int, selectAll: Boolean, selectionHeaderPresent: Boolean = false): Decision {
        if (reported != null) {
            return if (resolvedCount < reported || checkedGroups < reported) Decision.PARTIAL
            else if (resolvedCount == reported && checkedGroups == reported) Decision.COMPLETE
            else Decision.UNKNOWN
        }
        return if (checkedGroups > 1 || selectAll || selectionHeaderPresent) Decision.UNKNOWN else Decision.SINGLE_OR_NO_SELECTION
    }
}
