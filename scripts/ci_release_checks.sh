#!/usr/bin/env bash
set -euo pipefail
set -euo pipefail
fail=0
for zip in dist/wse-*-${PSX_ARTIFACT}.zip dist/wse-*-${PSX_ARTIFACT}-lean.zip; do
  [[ -f "${zip}" ]] || continue
  echo "== ${zip}"
  list="$(unzip -Z1 "${zip}")"
  for req in \
    'psxrecomp/tools/compile_overlays.py' \
    'psxrecomp/runtime/include/overlay_api.h'
  do
    if ! grep -qxF "${req}" <<<"${list}"; then
      echo "   MISSING: ${req}" >&2
      fail=1
    fi
  done
  if ! grep -qE '^psxrecomp/recompiler/build/psxrecomp-game(\.exe)?$' <<<"${list}"; then
    echo "   MISSING: psxrecomp/recompiler/build/psxrecomp-game" >&2
    fail=1
  fi
  shards="$(grep -cE '^cache/.*\.so$|^cache/.*\.dll$' <<<"${list}" || true)"
  ranges="$(grep -cE '^cache/.*\.ranges$' <<<"${list}" || true)"
  echo "   shards=${shards} ranges=${ranges}"
  if [[ "${shards}" -gt 0 && "${shards}" -ne "${ranges}" ]]; then
    echo "   MISMATCH: every shard needs its .ranges sidecar" >&2
    fail=1
  fi
  # Build-time transients must never ship (stale locks confuse a
  # player install and waste bundle space).
  if grep -qE '\.pair-lock$|\.pair-txn\.json$' <<<"${list}"; then
    echo "   LEAKED build transients (.pair-lock/.pair-txn.json)" >&2
    fail=1
  fi
  # Generated/retained C is dev-box triage output, not a runtime input
  # (the loader reads .so + .ranges only). compile_overlays.py keeps a
  # failed fragment's C on audit failure deliberately, and one build
  # left 786 files / 326 MB in the cache â€” 10x the shards themselves.
  if grep -qE '^cache/.*\.c$' <<<"${list}"; then
    echo "   LEAKED generated C in cache/ ($(grep -cE '^cache/.*\.c$' <<<"${list}") files)" >&2
    fail=1
  fi
  if grep -qE '^cache/.*\.(lock|lock\.invocation)$' <<<"${list}"; then
    echo "   LEAKED build locks in cache/" >&2
    fail=1
  fi
  # Codegen-hash agreement. Presence is not enough: the overlay cache
  # path embeds a content hash of the emitter sources, so a cache (or
  # an emitter) built before the last emitter change is silently
  # unloadable â€” the loader scans a directory that does not exist,
  # registers nothing, and every mod-patched region interprets at the
  # documented 10-30x frame cost. That shipped once: bundles carried
  # cg10_79105b41 caches and a 79105b41-baked emitter against a
  # 7a17c3b1 runtime, measured at 13.1M interpreted dispatches over
  # 3,623 frames. Compare all three against the header the bundle
  # itself ships.
  tmp="$(mktemp -d)"
  unzip -qo "${zip}" 'psxrecomp/runtime/include/overlay_codegen_hash.h' \
                     'psxrecomp/recompiler/build/psxrecomp-game' -d "${tmp}" || true
  want="$(sed -nE 's/.*PSX_OVERLAY_CODEGEN_HASH[[:space:]]+0x([0-9a-fA-F]{8})u?.*/\1/p' \
          "${tmp}/psxrecomp/runtime/include/overlay_codegen_hash.h" 2>/dev/null | head -1)"
  if [[ -z "${want}" ]]; then
    echo "   UNREADABLE: overlay_codegen_hash.h (cannot verify cache tag)" >&2
    fail=1
  else
    echo "   runtime codegen hash=${want}"
    tags="$(grep -oE '^cache/[^/]+/(gcc|tcc)/[^/]+/cg[0-9]+_[0-9a-f]{8}_[^/]+' <<<"${list}" \
            | sed 's#.*/##' | sort -u || true)"
    for tag in ${tags}; do
      if [[ "${tag}" != *"_${want}_"* ]]; then
        echo "   ORPHANED CACHE: ${tag} cannot load (runtime wants ${want})" >&2
        fail=1
      fi
    done
    emit="${tmp}/psxrecomp/recompiler/build/psxrecomp-game"
    if [[ -x "${emit}" ]]; then
      baked="$("${emit}" --codegen-hash 2>/dev/null | head -1 | tr -d '[:space:]')"
      if [[ "${baked}" != "${want}" ]]; then
        echo "   STALE EMITTER: bakes ${baked:-<none>}, runtime wants ${want}" >&2
        echo "   (autocompile on an install would hard-fail its staleness guard)" >&2
        fail=1
      fi
    fi
  fi
  rm -rf "${tmp}"
done
[[ "${fail}" -eq 0 ]] || {
  echo "Bundle prerequisite check FAILED â€” overlay autocompile would be" >&2
  echo "impossible on an install and mod-patched code would stay interpreted." >&2
  exit 1
}
echo "bundle prerequisites OK"
