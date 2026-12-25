# cl-stack-icu

ICU4C **native overlays** + **CFFI** (+ **MF2 C++ shim**) for cl-stack unicode / i18n / l10n backends.

| Piece | Role |
|-------|------|
| Natives | `libicudata` + `libicuuc` + `libicui18n` + `libcl_stack_icu_mf2` |
| Grovel | `cffi-grovel` at overlay build — consumers load `grovel-cache/` (no CC) |
| Bindings | unicode + locale/ures + collation + number/date + plurals + lists + locale case |
| MF2 | C ABI shim over ICU `message2::MessageFormatter` (not MF1/`umsg`) |
| Not shipped | `libicuio` |
| Platforms | `linux/amd64`, `linux/arm64`, `darwin/arm64`, `windows/amd64` |

Package version tracks upstream ICU (`79.1` → `79.1.0`, tag `v79.1.0`). The third component is wrapper-only.

## Consumers

```lisp
(asdf:load-system "cl-stack-icu")
(cl-stack-icu:icu-version-string) ; => "79.1" — natives already loaded
(cl-stack-icu:mf2-format-message "Hello {$name}!" '(("name" . "Ada")))
```

No `load-icu` / `ensure-*` — libs load at ASDF load time.

Call helpers for backends (79.1.4+):

```lisp
(cl-stack-icu:with-uchars (src n "ŽLUŤ")          ; Lisp string → temporary UChar*
  (cl-stack-icu:call-with-uchar-output            ; size, allocate, fill, check
   (lambda (dest capacity err)
     (cl-stack-icu:u-str-to-lower dest capacity src n "" err))
   "u-str-to-lower"                               ; => "žluť"
   (1+ n)))                                       ; optional size guess: one ICU call
(cl-stack-icu:foreign-uchars "text")              ; => pointer, count (FOREIGN-FREE it)
(cl-stack-icu:with-icu-error (err "ucol-open")    ; zeroed UErrorCode*, checked after
  (cl-stack-icu:ucol-open "cs" err))
```

UTF-16 goes in as written from the characters (79.1.5+): NUL and lone surrogates reach ICU unchanged.

`uidna-error` (cenum) names the `UIDNA_ERROR_*` bits of `UIDNAInfo.errors`.

With [cl-repository](https://github.com/egao1980/cl-repository) overlays, natives + grovel cache install without a C toolchain. Local-dev:

```bash
./scripts/build-icu.sh          # ICU + MF2 shim (or build-icu.ps1 on Windows)
./scripts/stage-grovel.sh cl-stack-icu
```

Env:

| Variable | Purpose |
|----------|---------|
| `CL_STACK_ICU_INCLUDE` | Header root for grovel / shim (`…/include`) |
| `CL_STACK_ICU_NATIVE` | Extra dir for `cffi:*foreign-library-directories*` |
| `ICU_VERSION` | Upstream pin (default `79.1`) |

## License

MIT (Lisp + shim). Bundled ICU4C: Unicode License V3 — see `NOTICE`.
