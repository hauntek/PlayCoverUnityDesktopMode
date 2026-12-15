# Third-party notices

This project is distributed under the GNU General Public License v3.0 (see
[LICENSE](../LICENSE)). The components below are bundled or linked into the
build and keep their own licenses.

## Dobby

- Location: `src/vendor/dobby/`
- Upstream: https://github.com/jmpews/Dobby (vendored copy derived from the
  Dobby v2 fork, `dobby-main`)
- License: Apache License 2.0 (see `src/vendor/dobby/LICENSE`)
- Modification: the vendored copy is trimmed to the ARM64 / Mach-O / macOS / iOS
  files this project needs (arm, x86, x64, Windows, Linux, Android-only and
  unused modules were removed). The hooker was rewritten for ARM64/Darwin:
  - `Hooker::Hook` rewrites the 16-byte function head to
    `ldr x16, #8 ; br x16 ; .quad target` and builds a trampoline.
  - `RelocateArm64` fully absolutizes every PC-relative instruction
    (B/BL, B.cond, CBZ/CBNZ, TBZ/TBNZ, ADR, ADRP, LDR literal, PRFM literal)
    so the trampoline can live anywhere.
  - Code pages are written with `vm_protect(..., VM_PROT_COPY)` because
    macOS/iOS reject `mprotect(PROT_WRITE)` on signed code pages.
  - `Hooker::Unhook` restores the saved original head.

## Relationship to this project's license

The Apache-2.0 Dobby code is combined with this project's GPL-3.0 code; the
combined work is distributed under GPL-3.0, and the notice above is kept as
required by the Apache-2.0 license. Rebuilding or redistributing this project
must preserve this file, the GPL-3.0 `LICENSE` and
`src/vendor/dobby/LICENSE`.
