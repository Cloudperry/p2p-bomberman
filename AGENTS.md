## Nim
Before writing, reviewing, or debugging Nim code, read and follow the matching
`nim-*` skill (`SKILL.md`) under `.agents/skills/planetis-m/` subfolders.

### Nim Language Server MCP (`nimlangserver`)
If the `nimlangserver` MCP tools (`nimFindSymbols`, `nimFindReferences`,
`nimListSymbols`, `nimFindTypeDefinition`, `nimCheckFile`, `nimCheckProject`)
are available in your environment and relevant to your task (symbol lookup,
references, type resolution, or Nim diagnostics), prefer them over grep or
manual file scanning, and follow `.agents/skills/nim-mcp-tools/SKILL.md`.
If the MCP server is not installed or unavailable in the current session, fall
back to standard search tools and `nimble build`.
