# Changelog

All notable changes to `abr-pve-backup` are recorded here.

## Unreleased

### Added

- The run and result file formats, version 1, with their JSON schemas and
  examples, in `formats/`.
- `RunFile.pm`: reads the run file of a backup or restore and checks it
  against the schema's rules (owner and mode, format and version, expiry, the
  task's user and storage, and every value), returning untainted values, and
  replaces result files atomically.
- `abr-disk-tools` as a submodule, for `abr-nbd-tool` and `nbdkit-abr-plugin`.
