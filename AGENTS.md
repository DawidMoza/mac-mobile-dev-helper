# Repository instructions

## Project skills

- Create and update skills only in this repository's `.agents/skills/` directory.
- Never install or create skills in the user's personal folders, including `~/.codex/skills`, `~/.agents/skills`, or `~/.cursor/skills`.
- When asked to bump the version, use `.agents/skills/bump-version/SKILL.md`.

## Credentials and temporary work

- Before creating temporary files, cleaning files, or touching `.dev/`, read and follow [the credential-protection skill](.agents/skills/protect-dev-credentials/SKILL.md). `.dev/` is exclusively for credentials and their backups; disposable work belongs in ignored `temporary/`.
