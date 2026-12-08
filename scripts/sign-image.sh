#!/usr/bin/env bash
# Sign a pushed image by digest with one key, attach the SLSA provenance and the SPDX SBOM as signed
# attestations, then verify all three with the matching public key. No transparency log is written.
#
#   sign-image.sh <sign key ref> <verify key ref> <repository@sha256:digest> <provenance.json> <sbom.spdx.json>
#
# Key refs are anything cosign accepts (awskms:///<key ARN> in the publishers, a local cosign.key/cosign.pub in
# tests). COSIGN names the cosign binary (default: cosign). The provenance must name the Git tree of the source
# (EXPECT_SOURCE_TREE) and, for Postiz, the source archive that the image labels carry (EXPECT_ARCHIVE_SHA256);
# the checks below read them back from the verified attestation, not from the input file.
set -Eeuo pipefail
[[ $# -eq 5 ]] || { echo 'usage: sign-image.sh <sign key> <verify key> <repository@sha256:digest> <provenance> <sbom>' >&2; exit 64; }
sign_key="$1" verify_key="$2" image="$3" provenance="$4" sbom="$5"
cosign="${COSIGN:-cosign}"
[[ "$image" =~ ^[a-z0-9.:-]+(/[a-z0-9._-]+)+@sha256:[0-9a-f]{64}$ ]] || { echo "image must be a repository@sha256 digest: $image" >&2; exit 64; }
digest="${image##*@}"
[[ "${EXPECT_SOURCE_TREE:-}" =~ ^[0-9a-f]{40}$ ]] || { echo 'EXPECT_SOURCE_TREE is required' >&2; exit 64; }
expect_archive="${EXPECT_ARCHIVE_SHA256:-}"
[[ -z "$expect_archive" || "$expect_archive" =~ ^[0-9a-f]{64}$ ]] || { echo 'EXPECT_ARCHIVE_SHA256 must be 64 hex digits' >&2; exit 64; }
for file in "$provenance" "$sbom"; do
  [[ -f "$file" && ! -L "$file" ]] || { echo "not a regular file: $file" >&2; exit 64; }
done

# cosign 3.1.6 accepts --tlog-upload=false only together with --use-signing-config=false (both flags are
# deprecated but supported): the bundle then carries the key hint and no log entry or timestamp.
no_tlog=(--use-signing-config=false --tlog-upload=false)
"$cosign" sign --key "$sign_key" "${no_tlog[@]}" --yes "$image"
"$cosign" attest --key "$sign_key" "${no_tlog[@]}" --yes --type slsaprovenance1 --predicate "$provenance" "$image"
"$cosign" attest --key "$sign_key" "${no_tlog[@]}" --yes --type spdxjson --predicate "$sbom" "$image"

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
"$cosign" verify --key "$verify_key" --insecure-ignore-tlog=true --output json "$image" > "$work/signature.json"
jq -e --arg digest "$digest" 'type == "array" and length >= 1 and
  all(.[]; .critical.image["docker-manifest-digest"] == $digest and .critical.type == "https://sigstore.dev/cosign/sign/v1")' \
  "$work/signature.json" >/dev/null || { echo 'signature does not bind the digest' >&2; jq -c . "$work/signature.json" >&2; exit 1; }

statements() { # verified DSSE envelopes (one JSON per line) -> in-toto statements
  jq -c 'select(.payloadType == "application/vnd.in-toto+json") | .payload | @base64d | fromjson'
}
"$cosign" verify-attestation --key "$verify_key" --insecure-ignore-tlog=true --type slsaprovenance1 "$image" \
  | statements > "$work/provenance.jsonl"
jq -e -s --arg digest "${digest#sha256:}" --arg archive "$expect_archive" --arg tree "$EXPECT_SOURCE_TREE" '
  length >= 1 and all(.[];
    .predicateType == "https://slsa.dev/provenance/v1" and
    any(.subject[]; .digest.sha256 == $digest) and
    any(.predicate.buildDefinition.resolvedDependencies[]; .annotations.gitTree == $tree) and
    ($archive == "" or
      ([.predicate.buildDefinition.resolvedDependencies[] | select(.name == "source-archive")] as $archives |
        ($archives | length) == 1 and $archives[0].digest.sha256 == $archive and $archives[0].annotations.gitTree == $tree)))
' "$work/provenance.jsonl" >/dev/null || { echo 'provenance does not name this source tree and archive' >&2; exit 1; }
"$cosign" verify-attestation --key "$verify_key" --insecure-ignore-tlog=true --type spdxjson "$image" \
  | statements > "$work/sbom.jsonl"
jq -e -s --arg digest "${digest#sha256:}" 'length >= 1 and all(.[];
  (.predicateType | startswith("https://spdx.dev/Document")) and any(.subject[]; .digest.sha256 == $digest) and
  (.predicate.spdxVersion | type == "string"))' "$work/sbom.jsonl" >/dev/null || { echo 'SBOM attestation does not bind the digest' >&2; exit 1; }
printf 'TOYBACO_IMAGE_SIGNATURE=PASS %s signature+provenance+sbom\n' "$digest"
