# Issue tracker: GitHub Issues

Issues live in GitHub Issues for `TomGrozev/soniox-openai-bridge`. Use the `gh` CLI.

## Operations

- List ready tickets: `gh issue list --state open --label ready-for-agent`
- Read a ticket with comments: `gh issue view <number> --comments`
- Create a ticket: `gh issue create --title "<title>" --body-file <file> --label <label>`
- Comment: `gh issue comment <number> --body "<text>"`
- Add or remove labels: `gh issue edit <number> --add-label <label> --remove-label <label>`
- Close: `gh issue close <number>`
- Search: `gh issue list --state all --search "<query>"`

Triage labels are defined in `docs/agents/triage-labels.md`.
