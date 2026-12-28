Before any other `gilir` command, run `gilir --help`.

Your `gilir` writes are recorded under `agent:$OPENCODE_SESSION_ID` without a flag, so leave out `--actor`. The exception is a shell other than `sh`, `bash`, `zsh`, `dash`, `ash` or `ksh`: there, add `--actor "agent:<your session ID>"` to every write.
