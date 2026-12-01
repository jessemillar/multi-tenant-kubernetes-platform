# Conventions

Rules this repo follows. Most exist because breaking them already caused a
bug here.

## Prefer the declarative mechanism

Before writing a script to make something true, check whether Kubernetes can
simply declare it.

The API server needed to resolve the OIDC issuer hostname. The first attempt
wrote `/etc/hosts` on every node after cluster creation, then restarted the
API server so kubelet would regenerate the pod's copy of that file, polling
for the old pod to terminate and the API to return. Roughly forty lines of
orchestration with a race in the middle.

`hostAliases` on the pod spec does the same thing as a declaration, applied at
creation, with no restart and nothing to race. It is a kubeadm static pod, so
the alias goes in `platform/kind/patches/` and kubeadm applies it.

A script reimplementing something the platform already declares is the wrong
tool. A script orchestrating CLI calls or generating an artifact is the right
one. `scripts/gen-kubeconfig.sh` stays a script because no Kubernetes resource
represents a tenant kubeconfig.

## The Makefile is an interface, not an implementation

Anything that drives the cluster moves into `scripts/` and is called from a
one-line target. `up`, `status`, `verify` and `keycloak` are each one line
for that reason.

Targets that only guard their arguments and write a file stay inline, which
is why `onboard` and `offboard` are the long ones. Both are a few guards and
a `printf`, and moving them would put the shape of a tenant file an
indirection away from the target that documents it.

`make help` is the discoverable entry point and every target carries a `##`
description.

## One source of truth, always

`platform/config.env` holds every pinned version and every value that more
than one file has to agree on. The Keycloak hostname appears in the API server
issuer URL, the certificate SANs, Keycloak's own configuration, and the static
pod patch. If those disagree by a single character, every login fails.

Never restate data that already exists somewhere. Two scripts once printed a
hardcoded list of realm users; the realm JSON is the source of truth, and
`jq` reads it.

YAML cannot source `config.env`. Where a value has to be duplicated into a
manifest, say so in a comment at both ends.

## Pin everything

Every chart and image carries an explicit version, and `platform/config.env`
holds the ones more than one file has to agree on.

The kind node image is pinned by digest rather than tag. It is the one version
most able to change behaviour underneath everything else, and left unset kind
boots whatever node image its own binary happens to ship, so the Kubernetes
version would track the reader's toolchain instead of this repo. The digest is
the OCI image index, not a per-architecture manifest: pinning the amd64
manifest would resolve here and fail on an arm64 machine.

A tag is enough elsewhere. Hand-maintaining digests across every image is
upkeep for its own sake, and the control that actually scales is tag
immutability enforced at the registry.

## Prove it, do not assert it

Claims about enforcement get tested.

kindnet accepts a NetworkPolicy, stores it, shows it in `kubectl get`, and
enforces nothing. A platform claiming tenant isolation on that CNI would be
lying while looking correct. Cilium was chosen because of that, and only after
a test confirmed traffic actually stopped.

Likewise, `localhost:8443` looked like the obvious way for the API server to
reach Keycloak. NodePorts are not reachable over `127.0.0.1` from the node
itself. That was found by testing it, not by reading about it.

`make status` asserts platform health. `make verify` asserts tenant isolation.

### A negative test needs a positive control

Most of these checks assert that something is impossible, and a check that
passes for the wrong reason is worse than no check, because it buys confidence
it has not earned. Both of the following happened here within an hour.

`kubectl auth can-i create pods/exec` reads `TYPE/NAME` as a resource and a
resource *name*, so it asks whether a pod called "exec" may be created.
Subresources need `--subresource=exec`.

A connection test to `127.0.0.1:1` inside a pod proved nothing, because
loopback is not governed by NetworkPolicy and nothing listens on port 1. It
could only ever pass.

So: prove the thing is blocked **and** prove the equivalent permitted thing
works. Traffic to another tenant must fail while traffic within the tenant
succeeds. Blocked traffic alone would also pass against a CNI that dropped
everything, which is a broken platform rather than a secure one.

When a check is written, make it fail on purpose once.

## Wait for conditions, never sleep

`sleep 10` is a guess that fails on a slow machine and wastes time on a fast
one. Poll for the actual condition with a bounded timeout and a clear error
when it is not met.

## Shell script conventions

- `set -euo pipefail`, with three exceptions that all use `set -uo pipefail`.
  `health-check.sh` and `verify.sh` are check harnesses where a non-zero exit
  is an expected result, so `-e` would abort on the first intentional denial.
  `watch.sh` is a different case: every section of it is expected to fail at
  some point during a normal bring-up, and a watch pane that exits on the
  first error is useless exactly when it is most wanted
- Source `scripts/common.sh` for `REPO_ROOT`, `CERT_DIR`, `CLUSTER`, `ISSUER`,
  and everything in `config.env`. `watch.sh` is the exception, because it
  shells out to `kubectl` and uses none of them
- Errors and usage go to stderr, `die` for anything fatal
- Scripts are idempotent and safe to re-run
- `common.sh` is sourced, not executed, so it is deliberately not executable

## Comments explain why

The surprising thing, the rejected alternative, the reason an obvious approach
does not work. Not a restatement of the line below.

## Decisions are recorded with their alternatives

`docs/design.md` records what was chosen, what was rejected, and why. A
decision without its discarded alternatives is not reviewable.

## Generated material never enters the repo

TLS keys, kubeconfigs, and scratch output go in `.local/`, which is
gitignored. The repository contains inputs, never generated secrets.
