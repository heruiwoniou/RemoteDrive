# Documentation

User-facing documents are available in English and Simplified Chinese:

- [README](../README.md) / [中文](../README.zh-CN.md)
- [CONTRIBUTING](../CONTRIBUTING.md) / [中文](../CONTRIBUTING.zh-CN.md)
- [Code of Conduct](../CODE_OF_CONDUCT.md) / [中文](../CODE_OF_CONDUCT.zh-CN.md)
- [Security policy](../SECURITY.md)
- [Privacy policy](../PRIVACY.md) / [中文](../PRIVACY.zh-CN.md)
- [Third-party notices](../THIRD_PARTY_NOTICES.md)

Engineering documents below are **English only** to avoid translation drift.
They describe the current invariants and the history of the pitfalls that
shaped them.

| Document | Read it when |
|---|---|
| [maintenance.md](maintenance.md) | Daily commands, invariants, troubleshooting, dependency upgrades — start here |
| [architecture.md](architecture.md) | How the sparsebundle, ControlMaster, sshfs and quit helper fit together |
| [release.md](release.md) | Cutting a version: version bump, VM checklist, DMG, tag, GitHub release |
| [phase-2-app.md](phase-2-app.md) | Menu-bar app status, feature table, and §5.x pitfall log |
| [phase-1-cli.md](phase-1-cli.md) | Core library + CLI validation and integration tests |
| [phase-0-findings.md](phase-0-findings.md) | Early FUSE-T/sparsebundle feasibility findings |
| [roadmap.md](roadmap.md) | Phase plan and what remains |

Repository conventions for automated agents (build commands and hard
constraints) live in [../CLAUDE.md](../CLAUDE.md).
