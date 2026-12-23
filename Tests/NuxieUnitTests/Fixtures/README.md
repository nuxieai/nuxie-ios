# Unit test fixtures

## `scripted-generic-commands/`

Signed release profile and content-addressed fixture derived from the
UNIV-1845 production-publisher generic-command proof. Its journey uses the
canonical publisher `[hostId: [ScreenScriptRef]]` shape. It contains one real
scripted screen whose press listener emits response, Journey, custom, and
deliberately malformed product commands in a fixed authored order. Its declared
purchase event has a real navigation handler used by the Journey presentation
runtime.

## Image decoder fixtures

See `decoder-neighbours.md` for the PNG and JPEG test payloads (`decoder-*.bin`)
used by unit tests (including live `registerImage` updates on empty surfaces).
