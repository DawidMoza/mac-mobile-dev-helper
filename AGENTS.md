# Repository instructions

## Project skills

- Create and update skills only in this repository's `.agents/skills/` directory.
- Never install or create skills in the user's personal folders, including `~/.codex/skills`, `~/.agents/skills`, or `~/.cursor/skills`.
- When asked to bump the version, use `.agents/skills/bump-version/SKILL.md`.

## Storage Cleanup → Custom Paths

- The app and external editors share `~/Library/Application Support/Mac Mobile Dev Helper/custom-cleanup-paths.txt`. Edit this UTF-8 file directly when asked to change the list. Preserve existing entries and comments. Each line holds one absolute or `~/` path. Blank lines and lines beginning with `#` are ignored.
- Add only the requested targets. A listed directory includes its entire contents on confirmed cleanup. Use **Refresh** in Storage Cleanup after external edits, or **Reload Text File** if the in-app editor is open.

## Credentials and temporary work

- Before creating temporary files, cleaning files, or touching `.dev/`, read and follow [the credential-protection skill](.agents/skills/protect-dev-credentials/SKILL.md). `.dev/` is exclusively for credentials and their backups; disposable work belongs in ignored `temporary/`.
