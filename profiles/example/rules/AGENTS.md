# Personal Assistant Profile Rules

These rules apply inside `orca-personal` (`jl-personal`) alongside or in place of `jl-agent-kit/AGENTS.md`.

- **Scope:** Treat this container as a dedicated personal-assistant environment backed by `~/jl-wiki` and local Taskwarrior sync.
- **Dedicated Google account:** Gmail and Calendar MCP tools connect to the isolated agent Google account only; never request personal passwords or host credentials.
- **Read before mutating:** Prefer read-only queries first and confirm with the user before sending emails, deleting messages, or modifying shared calendar events.
- **Secrets hygiene:** Never write OAuth tokens, client secrets, PINs, card numbers, or API keys into `~/jl-wiki`, Taskwarrior tasks, or git commits.
