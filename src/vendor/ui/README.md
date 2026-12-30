# Vendored `pkg/ui` headers

These 11 files are an unmodified, byte-for-byte snapshot of the native headers
from `anomalyco/blood` (`7168f53d3e3d4a2ac3490bd14e2731b6888d8518`,
MIT license) under `pkg/ui/`.

They are vendored here so `bloodshot` can be fetched and compiled as a
standalone `blood pkg` dependency without reaching outside the package root into
a workspace `pkg/ui/` checkout. Do not edit them by hand; keep them in sync with
`scripts/BLOOD_SHA` (verified by `./scripts/bloodshot static` whenever `pkg/ui/`
is present).

Remove this directory once Blood exports C include directories from FFI
dependencies.
