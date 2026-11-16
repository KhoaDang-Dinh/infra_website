# Phase 0 sign-off checklist

- [x] AI feature branch exists independently of mainline.
- [x] Phase 0 infrastructure contract recorded; no infra changes deployed.
- [ ] App /api/config fail-closed flags and associated tests committed on matching app AI branch.
- [ ] GitHub checks green for the app AI branch.
- [ ] GitHub checks green for the infra AI branch.
- [ ] User signs off initial model region/guest budget/privacy retention (needed before enabling inference, **not** before mocked UI).
- [ ] Stage 1 mock UI PR scoped and reviewed.

Planned later infrastructure work: no Bedrock IAM before Stage 2; no MCP routes/OAuth before Stage 5; no vector/SQS until RAG/agent stages. Separate dev/prod and keep flags off by default.
