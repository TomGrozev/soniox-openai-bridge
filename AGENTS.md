# soniox-openai-bridge

## Agent skills

### Issue tracker

Issues live in GitHub Issues for this repo (`TomGrozev/soniox-openai-bridge`), read and written with the `gh` CLI. See `docs/agents/issue-tracker.md`.

### Triage labels

The five canonical roles use these labels: `needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`. See `docs/agents/triage-labels.md`.

### Domain docs

This repo has one context. Domain terms live in `GLOSSARY.md` and decisions in `docs/adr/`. See `docs/agents/domain.md`.

## Stack

elixir (stack pack: rule://stack-elixir)

## Checks

Run `mix precommit` before every commit. It runs:

- `mix hex.audit`
- `mix deps.audit`
- `mix compile --warnings-as-errors`
- `mix deps.unlock --unused`
- `mix format --check-formatted`
- `mix credo --strict`
- `mix xref graph --format cycles --fail-above 0`
- `mix test`
