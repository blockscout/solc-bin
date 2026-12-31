#!/bin/bash
#
# Adds new bfsc (https://github.com/aaronp/bfsc) releases to the bfsc compiler lists:
# `bfsc.linux-amd64.list.json` and `bfsc.macosx-arm64.list.json`.
#
# As with Solar (solar/solar_fetch.sh), releases are `.tar.gz` archives, while a list must point
# at plain executables. So the executables are extracted and, with PUBLISH=true, uploaded
# unmodified as assets of a `bfsc-v<version>` release of this repository.
#
# `longVersion` is the version bfsc writes into contract metadata, such as
# `0.8.38+commit.996f7c44.bfsc.0.1.4`. It is read from the metadata of an empty contract, so the
# script has to run on one of the listed platforms.
#
# Usage: bfsc/bfsc_fetch.sh [<directory with the lists>]
#
# Environment:
#   PUBLISH   "true" to create the releases with `gh` (needs GH_TOKEN). Otherwise the
#             executables are only left in WORK_DIR.
#   GH_TOKEN  GitHub token. Optional without PUBLISH, where it only raises the API rate limit.
#   WORK_DIR  Where archives are downloaded and unpacked (default: bfsc-bin).

set -euo pipefail

UPSTREAM_REPOSITORY="aaronp/bfsc"
REPOSITORY="${GITHUB_REPOSITORY:-blockscout/solc-bin}"
# The first release that writes contract metadata, and is right on Intel processors.
MIN_VERSION="0.1.4"

lists_dir="${1:-.}"
work_dir="${WORK_DIR:-bfsc-bin}"

case "$(uname -s)-$(uname -m)" in
Linux-x86_64) host="linux-amd64" ;;
Darwin-arm64) host="macosx-arm64" ;;
*)
	echo "Unsupported host $(uname -s)-$(uname -m): cannot run bfsc to read its version" >&2
	exit 1
	;;
esac
# The host platform first: its executable tells the version of the release.
if [ "$host" = "linux-amd64" ]; then
	platforms="linux-amd64 macosx-arm64"
else
	platforms="macosx-arm64 linux-amd64"
fi

fail() {
	echo "$*" >&2
	return 1
}

list_file() {
	echo "$lists_dir/bfsc.$1.list.json"
}

# Downloads the archive of release $1 for platform $2, checks it against the digest GitHub
# reports, and unpacks it into $3
fetch() {
	local tag=$1 asset digest
	case "$2" in
	linux-amd64) asset="bfsc-linux-x64.tar.gz" ;;
	macosx-arm64) asset="bfsc-darwin-arm64.tar.gz" ;;
	esac
	digest=$(jq --raw-output --arg tag "$tag" --arg asset "$asset" \
		'.[] | select(.tag_name == $tag) | .assets[] | select(.name == $asset) | .digest // ""' <<<"$releases")
	[ -n "$digest" ] || fail "Release $tag has no $asset, or no digest for it" || return 1
	mkdir -p "$3" || return 1
	curl --fail --silent --show-error --location --output "$3/$asset" \
		"https://github.com/$UPSTREAM_REPOSITORY/releases/download/$tag/$asset" || return 1
	[ "sha256:$(sha256sum -b "$3/$asset" | cut -d " " -f1)" = "$digest" ] ||
		fail "$asset of release $tag does not match its digest $digest" || return 1
	tar -xzf "$3/$asset" -C "$3" bfsc LICENSE BLOOD-NOTICES.txt
}

# Every step returns on failure by itself: `set -e` is off inside a function called with `||`.
add_release() {
	local tag=$1 version=${1#v} platform list long_version="" commit
	local release="bfsc-v$version" dir="$work_dir/bfsc-v$version" missing=""

	for platform in $platforms; do
		jq --exit-status --arg suffix ".bfsc.$version" \
			'any(.builds[]; .longVersion | endswith($suffix))' "$(list_file "$platform")" >/dev/null ||
			missing="$missing $platform"
	done
	[ -n "$missing" ] || return 0
	echo "Adding bfsc $tag"

	for platform in $platforms; do
		fetch "$tag" "$platform" "$dir/$platform" || return 1
		cp "$dir/$platform/bfsc" "$dir/bfsc-$platform" || return 1
		if [ "$platform" = "$host" ]; then
			# bfsc gets no environment: it is a downloaded executable, and tokens are none of its business.
			long_version=$(echo '{"language":"Solidity","sources":{"a.sol":{"content":"contract A {}"}},"settings":{"outputSelection":{"*":{"*":["metadata"]}}}}' |
				env -i "$dir/bfsc-$platform" --standard-json |
				jq --raw-output '.contracts["a.sol"].A.metadata | fromjson | .compiler.version') || return 1
			[[ "$long_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+\+commit\.[0-9a-f]{8}\.bfsc\.${version//./\\.}$ ]] ||
				fail "Unexpected version of bfsc $tag: '$long_version'" || return 1
			commit=${long_version#*+commit.}
			commit=${commit%%.*}
		fi
		# An executable for another platform cannot be run here, but it holds the same build number.
		LC_ALL=C grep --binary-files=text --fixed-strings --quiet "$commit" "$dir/bfsc-$platform" ||
			fail "The $platform executable of release $tag is not build $commit" || return 1
	done

	if [ "${PUBLISH:-false}" = "true" ]; then
		if ! gh release view "$release" --repo "$REPOSITORY" >/dev/null 2>&1; then
			gh release create "$release" --repo "$REPOSITORY" --title "bfsc v$version" --latest=false --notes \
				"Unmodified \`bfsc\` executables from https://github.com/$UPSTREAM_REPOSITORY/releases/tag/$tag, extracted from the release archives, with their license files." || return 1
		fi
		gh release upload "$release" --repo "$REPOSITORY" --clobber \
			"$dir/bfsc-linux-amd64" "$dir/bfsc-macosx-arm64" "$dir/$host/LICENSE" "$dir/$host/BLOOD-NOTICES.txt" || return 1
	fi

	# The lists are updated last, so that they never point at assets that are not there.
	for platform in $missing; do
		list=$(list_file "$platform")
		jq --arg path "https://github.com/$REPOSITORY/releases/download/$release/bfsc-$platform" \
			--arg longVersion "$long_version" \
			--arg sha256 "$(sha256sum -b "$dir/bfsc-$platform" | cut -d " " -f1)" \
			--arg md5 "$(md5sum -b "$dir/bfsc-$platform" | cut -d " " -f1)" \
			'.builds = [{path: $path, version: ($longVersion | split("+")[0]), build: ($longVersion | split("+")[1]),
				longVersion: $longVersion, sha256: $sha256, md5: $md5}] + .builds' "$list" >"$dir/list.json" || return 1
		mv "$dir/list.json" "$list" || return 1
		echo "Added $long_version to $list"
	done
}

for platform in $platforms; do
	[ -f "$(list_file "$platform")" ] || echo '{"builds": []}' | jq . >"$(list_file "$platform")"
done

echo "Fetching bfsc releases..."
auth_header=()
[ -n "${GH_TOKEN:-}" ] && auth_header=(--header "Authorization: Bearer $GH_TOKEN")
releases=$(curl --fail --silent --show-error --user-agent "blockscout-solc-bin" \
	--header "Accept: application/vnd.github+json" ${auth_header[@]+"${auth_header[@]}"} \
	"https://api.github.com/repos/$UPSTREAM_REPOSITORY/releases?per_page=100")

# Full releases only, oldest first: new entries are put at the top of a list.
tags=$(jq --raw-output '.[] | select((.draft or .prerelease) | not) | .tag_name' <<<"$releases" |
	{ grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' || true; } | sort -V)

failed=0
for tag in $tags; do
	# `sort -V` puts the smaller version first
	[ "$(printf '%s\n%s\n' "$MIN_VERSION" "${tag#v}" | sort -V | head -n 1)" = "$MIN_VERSION" ] || continue
	# A release that cannot be added is tried again on the next run.
	add_release "$tag" || {
		echo "Failed to add bfsc $tag" >&2
		failed=1
	}
done

exit $failed
