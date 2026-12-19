# Triage labels

Issue labels map to five canonical roles:

| Role | Label |
|---|---|
| needs-triage | `needs-triage` |
| needs-info | `needs-info` |
| afk | `ready-for-agent` |
| hitl | `ready-for-human` |
| wontfix | `wontfix` |

`to-tickets` maps `afk` tickets to `ready-for-agent` and `hitl` tickets to `ready-for-human`. The label `ready-for-human` includes hitl tickets an agent builds with review gates; `triage` forms raw issues into tickets and does not relabel hitl tickets.
