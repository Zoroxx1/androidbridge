# AndroidBridge AI Handoff Folder (`docs/handoff/`)

This folder replaces manual copy-pasting between **Gemini** (local verifier/coordinator), **Guide AI** (GitHub architect/auditor), and **Antigravity** (local IDE builder).

## Convention (Zero-Clash)
- `docs/handoff/GEMINI_TO_GUIDE.md` — Written by Gemini on `main` (redacted dumps, lag reports, verification results, questions for Guide AI).
- `docs/handoff/GUIDE_TO_GEMINI.md` — Written by Guide AI on its working branch (architectural reviews, approvals, specs). Gemini fetches Guide AI's branch directly so the user only says "check Guide AI's file".
- `docs/handoff/ANTIGRAVITY_PROMPT.md` — Ready-to-execute local implementation brief for Antigravity once Guide AI signs off.

## Strict Privacy Rule
Never commit raw filenames, personal folder names, SSIDs, local IPs, device serials, or tokens. All dumps and reports must be redacted before commit.
