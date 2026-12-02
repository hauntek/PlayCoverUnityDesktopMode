# Third-party notices

This project is distributed under the GNU General Public License v3.0 (see
[LICENSE](../LICENSE)). The components below are bundled or linked into the
build and keep their own licenses.

## Dobby

- Location: `src/vendor/dobby/`
- Upstream: https://github.com/jmpews/Dobby
- License: Apache License 2.0 (see `src/vendor/dobby/LICENSE`)
- Modification: the vendored copy is trimmed to the arm64 / Mach-O / Mac Catalyst
  files this project needs (arm, x86, x64, Windows, Linux, kernel-mode and unused
  plugins were removed). No source logic was changed.

## TINYSTL

- Location: `src/vendor/dobby/external/TINYSTL/`
- Upstream: https://github.com/mendsley/tinystl
- Author: Matthew Endsley (2012-2018)
- License: MIT, stated in the header of each file.

## Relationship to this project's license

Apache-2.0 and MIT components are combined with GPL-3.0 code; the combined work is
distributed under GPL-3.0, and the notices above are kept as required by those
licenses. Rebuilding or redistributing this project must preserve this file, the
GPL-3.0 LICENSE and the license texts under `src/vendor/dobby/`.
