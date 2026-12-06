#!/usr/bin/env bash
# Classify the changes between two git refs to decide whether an automatic
# patch release is allowed.
#
# Usage: classify-updates.sh <base-ref> [head-ref]
#        classify-updates.sh --self-test
#
# Watched (version-classified) in every Dockerfile-*:
#   - the "# syntax=" line, external FROM images (tag + digest)
#   - ARG *_VERSION="..." values that carry a "# renovate:" comment
#   - "ADD <url>.git#<tag>" references
# Everything else in the Dockerfiles and every change in the files copied into
# the image (see IMAGE_FILES) counts as "other". Other files (docs, workflows,
# docker-compose.yml, tests, FHEM svn checkout) do not change the image and are
# ignored.
#
# Output (stdout): one "<class>|<description>" line per change and a final
#   RESULT=none     nothing changed -> no release
#   RESULT=release  only patch/digest changes -> release
#   RESULT=skip     at least one minor/major/other change -> no release
# Classes: digest, patch, minor, major, other
set -euo pipefail

# Files (besides Dockerfile-*) that are copied into the image.
IMAGE_FILES=(
  cpanfile 3rdParty/cpanfile
  scripts/export-installed-modules.pl scripts/verify-cpan-requirements.pl scripts/cpm-install-with-retry.sh
  src/entry.sh src/health-check.sh src/ssh_known_hosts.txt src/FHEM/99_DockerImageInfo.pm
)

version_class() { # <old-tag> <new-tag>; prints class (digest if tags equal)
  local re='^v?([0-9]+)(\.([0-9]+))?(\.([0-9]+))?(.*)$' o n
  o="$1"; n="$2"
  [[ "$o" == "$n" ]] && { echo digest; return; }
  if [[ "$o" =~ $re ]]; then local o1=$((10#${BASH_REMATCH[1]})) o2=$((10#${BASH_REMATCH[3]:-0})) o3=$((10#${BASH_REMATCH[5]:-0})) os=${BASH_REMATCH[6]}; else echo other; return; fi
  if [[ "$n" =~ $re ]]; then local n1=$((10#${BASH_REMATCH[1]})) n2=$((10#${BASH_REMATCH[3]:-0})) n3=$((10#${BASH_REMATCH[5]:-0})) ns=${BASH_REMATCH[6]}; else echo other; return; fi
  if [[ "$os" != "$ns" ]]; then echo minor; return; fi   # e.g. bookworm -> trixie
  if (( n1 < o1 || (n1 == o1 && (n2 < o2 || (n2 == o2 && n3 < o3))) )); then echo other; return; fi # downgrade
  if (( n1 != o1 )); then echo major
  elif (( n2 != o2 )); then echo minor
  elif (( n3 != o3 )); then echo patch
  else echo digest; fi
}

# refs: "<key>|<ref>" per watched reference of a Dockerfile (stdin).
# Keys are stable across versions: syntax, from:<alias or index>, arg:<NAME>, add:<url>
refs() {
  awk '
    /^# syntax=/ { sub(/^# syntax=/, ""); print "syntax|" $0; next }
    /^FROM / {
      ref = $2; alias = ""
      for (i = 3; i < NF; i++) if (toupper($i) == "AS") alias = $(i + 1)
      n++
      if (ref ~ /[:@\/]/) print "from:" (alias != "" ? alias : n) "|" ref
      next
    }
    /^# renovate:/ { renovate = 1; next }
    /^ARG [A-Za-z0-9_]+_VERSION=/ && renovate {
      v = $0; sub(/^ARG /, "", v); name = v; sub(/=.*/, "", name)
      sub(/^[^=]*=/, "", v); gsub(/["]/, "", v); sub(/[ #].*/, "", v)
      print "arg:" name "|" v; renovate = 0; next
    }
    /^ADD https?:\/\/[^ ]+\.git#/ {
      split($2, p, "#"); print "add:" p[1] "|" p[2]; next
    }
    { renovate = 0 }
  '
}

# rest: Dockerfile with the watched references masked; must be identical.
rest() {
  awk '
    /^# syntax=/ { print "# syntax=<ref>"; next }
    /^FROM / {
      n++
      if ($2 ~ /[:@\/]/) { $2 = "<image>" }
      print; next
    }
    /^ARG [A-Za-z0-9_]+_VERSION=/ && renovate { sub(/=.*/, "=<value>"); print; renovate = 0; next }
    /^# renovate:/ { renovate = 1; print; next }
    /^ADD https?:\/\/[^ ]+\.git#/ { sub(/#[^ ]*/, "#<tag>", $2); print; next }
    { renovate = 0; print }
  '
}

ref_class() { # <key> <old> <new>
  local key="$1" old="$2" new="$3" oi ni ot nt
  case "$key" in
    syntax|from:*)
      local on="${old%%@*}" nn="${new%%@*}"
      oi="${on%%:*}"; ni="${nn%%:*}"
      ot="${on#*:}"; nt="${nn#*:}"; [[ "$on" == *:* ]] || ot=""; [[ "$nn" == *:* ]] || nt=""
      if [[ "$oi" != "$ni" ]]; then echo other; return; fi
      if [[ "$on" == "$nn" ]]; then echo digest; return; fi   # only the digest differs
      version_class "$ot" "$nt" ;;
    *) version_class "$old" "$new" ;;
  esac
}

run() {
  local base="$1" head="${2:-HEAD}"
  local lines=() l f
  emit() { lines+=("$1|$2"); }

  # Dockerfiles present in either ref
  local files
  files=$({ git ls-tree --name-only "$base"; git ls-tree --name-only "$head"; } | grep -E '^Dockerfile-' | sort -u)
  while read -r f; do
    [[ -z "$f" ]] && continue
    if ! git cat-file -e "$base:$f" 2>/dev/null; then emit other "$f added"; continue; fi
    if ! git cat-file -e "$head:$f" 2>/dev/null; then emit other "$f removed"; continue; fi
    local orefs nrefs key old new
    orefs=$(git show "$base:$f" | refs); nrefs=$(git show "$head:$f" | refs)
    if [[ "$orefs" != "$nrefs" ]]; then
      while IFS='|' read -r key new; do
        [[ -z "$key" ]] && continue
        old=$(awk -F'|' -v k="$key" '$1==k{sub(/^[^|]*\|/,""); print; exit}' <<<"$orefs")
        [[ "$old" == "$new" ]] && continue
        if [[ -z "$old" ]]; then emit other "$f: $key added ($new)"; continue; fi
        emit "$(ref_class "$key" "$old" "$new")" "$f: ${key#*:} ${old%%@*} -> ${new%%@*}$([[ "$(ref_class "$key" "$old" "$new")" == digest ]] && echo ' (digest)')"
      done <<<"$nrefs"
      while IFS='|' read -r key old; do
        [[ -z "$key" ]] && continue
        grep -q "^$key|" <<<"$nrefs" || emit other "$f: $key removed"
      done <<<"$orefs"
    fi
    if ! diff -q <(git show "$base:$f" | rest) <(git show "$head:$f" | rest) >/dev/null; then
      emit other "$f changed (other than watched versions/digests)"
    fi
  done <<<"$files"

  # Files copied into the image
  while read -r f; do
    [[ -z "$f" ]] && continue
    emit other "Changed file: $f"
  done < <(git diff --name-only "$base" "$head" -- "${IMAGE_FILES[@]}")

  local result=release
  if ((${#lines[@]} == 0)); then result=none
  else
    printf '%s\n' "${lines[@]}"
    for l in "${lines[@]}"; do case "${l%%|*}" in digest|patch) ;; *) result=skip ;; esac; done
  fi
  echo "RESULT=$result"
}

self_test() {
  local d fail=0; d=$(mktemp -d); trap 'rm -rf "$d"' RETURN
  git -C "$d" init -q; git -C "$d" config user.email t@t; git -C "$d" config user.name t
  mkdir -p "$d/src" "$d/scripts" "$d/3rdParty"
  mk() { # <perl-from> <node-from> <cpm> <bats> <syntax>
    cat > "$d/Dockerfile-bookworm" <<EOF
# syntax=$5
FROM $1 AS base
# renovate: datasource=github-releases depName=cpm packageName=skaji/cpm
ARG CPAN_CPM_VERSION=$3
FROM base AS next
FROM $2 AS nodejs-source
# renovate: datasource=github-tags depName=bats-core packageName=bats-core/bats-core
ADD https://github.com/bats-core/bats-core.git#$4 /tmp/bats
ADD https://github.com/bats-core/bats-file.git /opt/bats-file
RUN true
EOF
  }
  local D1=sha256:aaa D2=sha256:bbb
  local P="perl:5.40.5-slim-bookworm" N="node:22-bookworm-slim" S="docker/dockerfile:1"
  mk "$P@$D1" "$N@$D1" v1.1.7 v1.10.0 "$S@$D1"
  echo base > "$d/src/entry.sh"; echo doc > "$d/README.md"
  git -C "$d" add -A; git -C "$d" commit -qm base; git -C "$d" tag base
  check() { # <name> <expected> <perl> <node> <cpm> <bats> <syntax>
    mk "$3" "$4" "$5" "$6" "$7"; git -C "$d" commit -qam "$1" --allow-empty
    local got; got=$(cd "$d" && run base HEAD | tail -n1)
    if [[ "$got" == "RESULT=$2" ]]; then echo "ok   $1"; else echo "FAIL $1: expected $2, got $got"; fail=1; fi
    git -C "$d" reset -q --hard base
  }
  check2() { # <name> <expected> <shell snippet run in the repo>
    (cd "$d" && eval "$3") && git -C "$d" commit -qam "$1" --allow-empty
    local got; got=$(cd "$d" && run base HEAD | tail -n1)
    if [[ "$got" == "RESULT=$2" ]]; then echo "ok   $1"; else echo "FAIL $1: expected $2, got $got"; fail=1; fi
    git -C "$d" reset -q --hard base
  }
  check "no change"        none    "$P@$D1" "$N@$D1" v1.1.7 v1.10.0 "$S@$D1"
  check "perl digest"      release "$P@$D2" "$N@$D1" v1.1.7 v1.10.0 "$S@$D1"
  check "node digest"      release "$P@$D1" "$N@$D2" v1.1.7 v1.10.0 "$S@$D1"
  check "syntax digest"    release "$P@$D1" "$N@$D1" v1.1.7 v1.10.0 "$S@$D2"
  check "perl patch"       release "perl:5.40.6-slim-bookworm@$D2" "$N@$D1" v1.1.7 v1.10.0 "$S@$D1"
  check "cpm patch"        release "$P@$D1" "$N@$D1" v1.1.9 v1.10.0 "$S@$D1"
  check "bats patch"       release "$P@$D1" "$N@$D1" v1.1.7 v1.10.1 "$S@$D1"
  check "perl minor"       skip    "perl:5.42.0-slim-bookworm@$D2" "$N@$D1" v1.1.7 v1.10.0 "$S@$D1"
  check "debian bump"      skip    "perl:5.40.5-slim-trixie@$D2" "$N@$D1" v1.1.7 v1.10.0 "$S@$D1"
  check "node major"       skip    "$P@$D1" "node:24-bookworm-slim@$D2" v1.1.7 v1.10.0 "$S@$D1"
  check "cpm minor"        skip    "$P@$D1" "$N@$D1" v1.2.0 v1.10.0 "$S@$D1"
  check "perl downgrade"   skip    "perl:5.40.4-slim-bookworm@$D1" "$N@$D1" v1.1.7 v1.10.0 "$S@$D1"
  check "patch+minor mix"  skip    "perl:5.40.6-slim-bookworm@$D2" "$N@$D1" v1.2.0 v1.10.0 "$S@$D1"
  check "other image"      skip    "debian:5.40.5-slim-bookworm@$D1" "$N@$D1" v1.1.7 v1.10.0 "$S@$D1"
  check2 "other Dockerfile line" skip "sed -i 's/RUN true/RUN false/' Dockerfile-bookworm"
  check2 "extra FROM"       skip    "printf 'FROM alpine:3.20 AS extra\n' >> Dockerfile-bookworm"
  check2 "new Dockerfile"   skip    "cp Dockerfile-bookworm Dockerfile-trixie; git add -A"
  check2 "image file"       skip    "echo x >> src/entry.sh"
  check2 "docs only"        none    "echo x >> README.md"
  return $fail
}

if [[ "${1:-}" == "--self-test" ]]; then self_test; exit $?; fi
[[ $# -ge 1 ]] || { sed -n '2,22p' "$0"; exit 2; }
run "$@"
