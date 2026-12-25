#!/usr/bin/env bash
# Load package + grovel (runs cffi-grovel) and copy processed Lisp into grovel/<os>-<arch>/.
# Usage: ./scripts/stage-grovel.sh cl-stack-icu
# Client tree: $CL_REPOSITORY_DEST (setup-lisp / setup-client), else .cl-repository/
# beside this repo (optional for local-dev — Quicklisp cffi-grovel is enough).
# The whole tree: the client needs its bundled deps (ironclad).
# CL_REPOSITORY_CLIENT_DIR is only the cl-oci dir in client 0.27.77+.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SYS="${1:?system name}"

if [[ -z "${CL_STACK_ICU_INCLUDE:-}" && -f "$ROOT/build/cl-stack-icu-include" ]]; then
  export CL_STACK_ICU_INCLUDE="$(cat "$ROOT/build/cl-stack-icu-include")"
fi

# MinGW treats \ as escape in -I flags; normalize to forward slashes.
if [[ -n "${CL_STACK_ICU_INCLUDE:-}" ]]; then
  if command -v cygpath >/dev/null 2>&1; then
    export CL_STACK_ICU_INCLUDE="$(cygpath -m "$CL_STACK_ICU_INCLUDE")"
  fi
  export CL_STACK_ICU_INCLUDE="${CL_STACK_ICU_INCLUDE//\\//}"
fi

uname_s="$(uname -s)"
uname_m="$(uname -m)"
case "$uname_s" in
  Linux) os=linux ;;
  Darwin) os=darwin ;;
  MINGW*|MSYS*|CYGWIN*) os=windows ;;
  *) echo "unsupported OS: $uname_s" >&2; exit 1 ;;
esac
case "$uname_m" in
  x86_64|amd64) arch=amd64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) echo "unsupported arch: $uname_m" >&2; exit 1 ;;
esac

DEST="$ROOT/grovel/${os}-${arch}"
mkdir -p "$DEST"

export HOMEBREW_PREFIX="${HOMEBREW_PREFIX:-}"
if [[ -z "${HOMEBREW_PREFIX}" && -d /opt/homebrew ]]; then
  export HOMEBREW_PREFIX=/opt/homebrew
fi

lisp_path() {
  local p="$1"
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -m "$p"
  else
    printf '%s' "$p"
  fi
}
msys_path() {
  local p="$1"
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -u "$p"
  else
    printf '%s' "$p"
  fi
}
LISP_ROOT="$(lisp_path "$ROOT")"
CLIENT_TREE="${CL_REPOSITORY_DEST:-$ROOT/.cl-repository}"
case "$CLIENT_TREE" in
  [A-Za-z]:*|/*) ;;
  *) CLIENT_TREE="$ROOT/$CLIENT_TREE" ;;
esac

# ASDF splits CL_SOURCE_REGISTRY on ';' on Windows (':' would split D:).
# Prefer setup-client's GITHUB_ENV registry when present.
if command -v cygpath >/dev/null 2>&1; then
  if [[ -z "${CL_SOURCE_REGISTRY:-}" ]]; then
    export CL_SOURCE_REGISTRY="$(lisp_path "$ROOT")//;$(lisp_path "$CLIENT_TREE")//;"
  fi
else
  export CL_SOURCE_REGISTRY="$(msys_path "$ROOT")//:$(msys_path "$CLIENT_TREE")//:${CL_SOURCE_REGISTRY:-}"
fi

STAGE_LISP="$(mktemp "${TMPDIR:-/tmp}/stage-grovel.XXXXXX")"
cleanup_stage_lisp() { rm -f "$STAGE_LISP"; }
trap cleanup_stage_lisp EXIT
cat >"$STAGE_LISP" <<EOF
(setf *debugger-hook*
      (lambda (c h)
        (declare (ignore h))
        (format *error-output* "~&UNHANDLED: ~A~%" c)
        (uiop:quit 1)))
(setf asdf:*compile-file-failure-behaviour* :warn)
(asdf:load-system "cl-repository-client")
(cl-repo:add-registry "https://ghcr.io" :namespace "egao1980/cl-systems"
                      :priority :prepend)
(handler-case
    (cl-repo:load-system "cffi"
                         :sources '(("babel" :ql)
                                    ("trivial-features" :ql)
                                    ("cl-unicode" :ql)))
  (error ()
    (ql:quickload "cffi" :silent t)))
(unless (asdf:find-system "cffi-grovel" nil)
  (ql:quickload "cffi-grovel" :silent t))
(asdf:load-system "cffi-grovel")
;; The checkout's .asd wins over any other copy ASDF can find (the cl-repo
;; store holds the published version after the CI install phase).
(push (lambda (name)
        (when (string= (asdf:primary-system-name name) "${SYS}")
          #p"${LISP_ROOT}/${SYS}.asd"))
      asdf:*system-definition-search-functions*)
(asdf:load-asd #p"${LISP_ROOT}/${SYS}.asd")
(let* ((sys (asdf:find-system "${SYS}" nil))
       (pkg (and sys (asdf:find-component sys "package")))
       (grovel (and sys (or (asdf:find-component sys "grovel")
                            (asdf:find-component sys "grovel-cached")))))
  (unless (and pkg grovel)
    (error "missing package/grovel components in ~A" "${SYS}"))
  ;; A copy elsewhere (the cl-repo store) has its own grovel-cache/:
  ;; nothing would be grovelled (cl-stack-icu#23).
  (unless (uiop:subpathp (asdf:system-source-directory sys)
                         (uiop:ensure-directory-pathname #p"${LISP_ROOT}/"))
    (error "~A found at ~A, not in the checkout ${LISP_ROOT}"
           "${SYS}" (asdf:system-source-directory sys)))
  (asdf:operate 'asdf:load-op pkg)
  (asdf:operate 'asdf:load-op grovel))
(format t "GROVEL-STAGED~%")
EOF
LISP_STAGE="$(lisp_path "$STAGE_LISP")"

run_lisp() {
  local load_form="(load #p\"${LISP_STAGE}\")"
  if command -v ros >/dev/null 2>&1; then
    ros -e "$load_form" -q
  else
    sbcl --non-interactive --load "$STAGE_LISP"
  fi
}

HIDDEN="$ROOT/.grovel-cache.staging-hidden"
if [[ -d "$HIDDEN" ]]; then
  if [[ -d "$HIDDEN/grovel-cache" ]]; then
    rm -rf "$ROOT/grovel-cache"
    mv "$HIDDEN/grovel-cache" "$ROOT/grovel-cache"
    rm -rf "$HIDDEN"
  elif [[ ! -d "$ROOT/grovel-cache" ]]; then
    mv "$HIDDEN" "$ROOT/grovel-cache"
  else
    rm -rf "$HIDDEN"
  fi
fi

if [[ -d "$ROOT/grovel-cache" ]]; then
  mv "$ROOT/grovel-cache" "$ROOT/.grovel-cache.staging-hidden"
  restore_grovel_cache() {
    cleanup_stage_lisp
    if [[ -d "$ROOT/.grovel-cache.staging-hidden" ]]; then
      mv "$ROOT/.grovel-cache.staging-hidden" "$ROOT/grovel-cache"
    fi
  }
  trap restore_grovel_cache EXIT
fi

LOG="$(mktemp)"
find_processed() {
  local root="$1"
  [[ -d "$root" ]] || return 0
  find "$root" -path "*${SYS}*/grovel.processed-grovel-file" -print0 2>/dev/null | {
    newest=""
    while IFS= read -r -d '' f; do
      [[ -z "$newest" || "$f" -nt "$newest" ]] && newest="$f"
    done
    printf '%s' "$newest"
  } || true
}

run_lisp >"$LOG" 2>&1 || {
  echo "stage-grovel lisp failed; full log:" >&2
  cat "$LOG" >&2
  exit 1
}

CACHE_CANDIDATES=(
  "${XDG_CACHE_HOME:-$HOME/.cache}/common-lisp"
)
if [[ -n "${LOCALAPPDATA:-}" ]]; then
  CACHE_CANDIDATES+=(
    "$(msys_path "$LOCALAPPDATA/cache/common-lisp")"
    "$(msys_path "$LOCALAPPDATA/common-lisp")"
  )
fi

PROCESSED=""
for cache in "${CACHE_CANDIDATES[@]}"; do
  PROCESSED="$(find_processed "$cache")"
  if [[ -n "$PROCESSED" && -f "$PROCESSED" ]]; then
    break
  fi
done

if [[ -z "$PROCESSED" || ! -f "$PROCESSED" ]]; then
  echo "could not locate grovel.processed-grovel-file; searched:" >&2
  printf '  %s\n' "${CACHE_CANDIDATES[@]}" >&2
  echo "full log:" >&2
  cat "$LOG" >&2
  exit 1
fi

cp -f "$PROCESSED" "$DEST/grovel.cffi.lisp"
echo "staged $DEST/grovel.cffi.lisp from $PROCESSED"
