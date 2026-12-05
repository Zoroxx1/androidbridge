package com.androidbridge.service

/** Standalone JVM logic tests; no Android device, Gradle or third-party test library required. */
object SelectionGuardTest {
    @JvmStatic
    fun main(args: Array<String>) {
        fun count(expected: Int?, text: String?, description: String? = null) {
            check(SelectionGuard.headerCount(text, description) == expected) { "header parsing failed" }
        }
        count(494, "494 selected", "494 selected")
        count(70, "70 selected")
        count(70, "७० चयनित")
        count(70, "تم تحديد ٧٠")
        count(20, "２０")
        count(null, null)
        count(null, "selected")
        count(null, "0 selected")
        count(null, "-70 selected")
        count(null, "1,000 selected")
        count(null, "2 of 70 selected")
        count(null, "1000001 selected")
        count(null, "70 selected", "71 selected")
        count(null, "70 selected", "unknown")

        val pkg = SelectionGuard.MY_FILES
        check(SelectionGuard.isHeaderTitle(pkg, SelectionGuard.TITLE, true))
        check(!SelectionGuard.isHeaderTitle(pkg, SelectionGuard.TITLE, false)) // numeric file label is not the counter
        check(!SelectionGuard.isHeaderTitle("other.package", SelectionGuard.TITLE, true))
        check(SelectionGuard.isHeaderCheckbox(pkg, SelectionGuard.CHECKBOX, true))
        check(!SelectionGuard.isHeaderCheckbox(pkg, SelectionGuard.CHECKBOX, false))
        check(!SelectionGuard.isEligibleRow(pkg, inHeader = true, inRow = false))
        check(SelectionGuard.isEligibleRow(pkg, inHeader = false, inRow = true))
        check(!SelectionGuard.isEligibleRow(pkg, inHeader = false, inRow = false))
        check(SelectionGuard.isEligibleRow("other.package", inHeader = false, inRow = false))

        check(SelectionGuard.decide(494, 9, 9, true) == SelectionGuard.Decision.PARTIAL)
        check(SelectionGuard.decide(70, 27, 27, false) == SelectionGuard.Decision.PARTIAL)
        for (n in listOf(1, 10, 20)) check(SelectionGuard.decide(n, n, n, false) == SelectionGuard.Decision.COMPLETE)
        check(SelectionGuard.decide(20, 20, 19, false) == SelectionGuard.Decision.PARTIAL) // unresolved or duplicate path
        check(SelectionGuard.decide(70, 0, 0, false) == SelectionGuard.Decision.PARTIAL) // never cursor-fallback
        check(SelectionGuard.decide(20, 9, 20, true) == SelectionGuard.Decision.PARTIAL) // folder enumeration does not prove the set
        check(SelectionGuard.decide(null, 9, 9, true) == SelectionGuard.Decision.UNKNOWN) // failed/unknown Select All
        check(SelectionGuard.decide(null, 2, 2, false) == SelectionGuard.Decision.UNKNOWN)
        check(SelectionGuard.decide(null, 1, 1, false, selectionHeaderPresent = true) == SelectionGuard.Decision.UNKNOWN)
        check(SelectionGuard.decide(null, 0, 0, false, selectionHeaderPresent = true) == SelectionGuard.Decision.UNKNOWN)
        check(SelectionGuard.decide(null, 1, 1, false) == SelectionGuard.Decision.SINGLE_OR_NO_SELECTION)
        check(SelectionGuard.decide(null, 0, 0, false) == SelectionGuard.Decision.SINGLE_OR_NO_SELECTION)
        check(SelectionGuard.decide(10, 11, 11, false) == SelectionGuard.Decision.UNKNOWN)
        println("SelectionGuard logic tests passed")
    }
}
