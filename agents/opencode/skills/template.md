Call `tools.gilir.build_template({})` once to publish the configured Agent37
template. Report its name, revision and whether the build VM was deleted.

If login is missing, tell the user to run `opencode auth login` and select
Agent37. Never ask for an API key in chat. If cleanup fails, surface the VM
identifier and the risk of continuing charges.
