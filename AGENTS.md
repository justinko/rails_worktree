# Public repository

Railtree is an open-source project. Treat all published content as public.

- Never name, link to, or describe private repositories, applications, customers,
  infrastructure, or internal implementation details. This includes indirect
  references that could identify a private project.
- Use fictional, generic examples in documentation and tests.
- Keep commit messages, PR titles and descriptions, comments, and release notes
  focused on Railtree. Omit private context even when explaining scope or testing.
- Before pushing or publishing, review the full diff, commit messages, links,
  and accompanying text for private information. Remove anything private or
  uncertain before submitting. Check the published result as well.

## Context7

Use Context7 MCP for current library, framework, SDK, API, CLI, and cloud
service documentation. Prefer it over web search for setup, configuration,
API usage, upgrades, and library-specific debugging.

- Call `resolve-library-id` first unless the user supplied an exact Context7 ID.
  Prefer official sources and match the version in use when available.
- Call `query-docs` with the selected ID and one focused question per topic.
  Use the results to guide the answer or implementation.
- Keep queries public and generic. Omit credentials and private project details.

Skip lookups for general programming concepts, code review, refactoring,
standalone scripts, and debugging application logic.
