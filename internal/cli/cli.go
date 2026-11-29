package cli

import (
	"context"
	"errors"
	"fmt"
	"io"
	"strings"
)

// ResultError reports a failed command that still has a result to show. A
// self-update refusal is the reason it exists: the outcome (and its hint) is
// meaningful, but the command did not do what was asked, so it exits non-zero.
type ResultError struct {
	Result any
	Err    error
}

func (e *ResultError) Error() string { return e.Err.Error() }

func (e *ResultError) Unwrap() error { return e.Err }

func Run(ctx context.Context, argv []string, stdout, stderr io.Writer, defaultActor string, execute func(context.Context, string, string, map[string]any) (any, error)) int {
	inv, err := parseArguments(argv)
	if err != nil {
		writeFailure(stderr, inv.json, err.Error())
		return 2
	}

	// --version is a global flag, but it names the local `version` command. A
	// leading token keeps the later checks (help, extra arguments, flags the
	// command does not accept) on the same path as `gilir version`.
	if inv.version {
		inv.positionals = append([]string{"version"}, inv.positionals...)
	}

	if inv.help {
		text := helpFor(inv.positionals)
		if inv.json {
			if err := writeJSON(stdout, helpOutput{Help: text}); err != nil {
				writeFailure(stderr, true, "encode help: "+err.Error())
				return 1
			}
			return 0
		}
		writeText(stdout, text)
		return 0
	}

	spec, positionals, err := resolveCommand(inv.positionals)
	if err != nil {
		writeFailure(stderr, inv.json, err.Error())
		return 2
	}
	if err := spec.validate(positionals, inv); err != nil {
		writeFailure(stderr, inv.json, err.Error())
		return 2
	}

	switch spec.kind {
	case skillCommand:
		if err := writeSkill(stdout, inv.json); err != nil {
			writeFailure(stderr, inv.json, "write skill: "+err.Error())
			return 1
		}
		return 0
	case versionCommand:
		if err := writeVersion(stdout, inv.json); err != nil {
			writeFailure(stderr, inv.json, "write version: "+err.Error())
			return 1
		}
		return 0
	}

	// An unusable default (unset or whitespace) falls back to "user". The
	// HTTP API rejects a blank actor on every command, including reads, so a
	// whitespace GILIR_ACTOR must not turn a working read into a failure.
	actor := strings.TrimSpace(defaultActor)
	if actor == "" {
		actor = "user"
	}
	if inv.actorSet {
		actor = inv.actor
	}

	args, err := spec.build(positionals, inv.flags)
	if err != nil {
		writeFailure(stderr, inv.json, fmt.Sprintf("%s: %s", spec.path, err))
		return 2
	}

	result, err := execute(ctx, spec.wire, actor, args)
	if err != nil {
		// A ResultError still carries a result: a refusal, such as a
		// self-update on a build that cannot replace itself, has the
		// documented result shape but did not do what was asked. JSON callers
		// get that shape on stdout and exit 1; a human gets the explanation on
		// stderr, so neither stream repeats the other.
		var refused *ResultError
		if errors.As(err, &refused) && !spec.silent && inv.json {
			if encodeErr := writeJSON(stdout, refused.Result); encodeErr != nil {
				writeFailure(stderr, true, "encode result: "+encodeErr.Error())
				return 1
			}
			// The result is still a failure: keep stderr machine-readable too,
			// so a caller that only reads stderr sees the reason.
			writeFailure(stderr, true, err.Error())
			return 1
		}
		writeFailure(stderr, inv.json, err.Error())
		return 1
	}

	if spec.silent {
		return 0
	}
	if inv.json {
		if err := writeJSON(stdout, result); err != nil {
			writeFailure(stderr, true, "encode result: "+err.Error())
			return 1
		}
		return 0
	}
	if spec.human != nil {
		if err := spec.human(stdout, result); err != nil {
			writeFailure(stderr, false, "format result: "+err.Error())
			return 1
		}
		return 0
	}
	writeHuman(stdout, result)
	return 0
}
