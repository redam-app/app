#!/bin/bash -e

scriptName="${0##*/}"

usage()
{
cat >&2 << EOF

usage: ${scriptName} [major|minor|patch] [message] [--yes] [--no-watch]

Starts the GitHub Actions workflow "Release" (.github/workflows/release.yml) for the current branch. It raises the
version in config/app.php and build/linux/debian/DEBIAN/control, builds the Phar, the binaries and the Debian package
with "composer build", commits the result, tags the version, pushes the branch and the tag and creates a GitHub
release. The workflow only sees pushed commits, so the branch has to be committed and pushed first. Afterwards this
script waits for the run and pulls the release commit.

ARGUMENTS:
  major|minor|patch  Part of the version to increase (default: patch)
  message            Commit message and release title
                     (default: subject of the last commit)

OPTIONS:
  --yes              Do not ask for confirmation
  --no-watch         Do not wait for the workflow run and do not pull afterwards

Example: ${scriptName} "Fix phar handling"
Example: ${scriptName} minor "Added plain OpenSSH implementation"
EOF
}

bump="patch"
message=
confirmed=0
watch=1

while [[ "$#" -gt 0 ]]; do
  case "${1}" in
    -h|--help|-\?) usage; exit 0;;
    --yes|-y) confirmed=1;;
    --no-watch) watch=0;;
    major|minor|patch) bump="${1}";;
    -*) >&2 echo "Unknown option: ${1}"; usage; exit 1;;
    *)
      if [[ -n "${message}" ]]; then
        >&2 echo "Message already defined, quote it if it contains spaces"
        usage
        exit 1
      fi
      message="${1}"
      ;;
  esac
  shift
done

for requiredCommand in git gh; do
  if [[ -z "$(command -v "${requiredCommand}")" ]]; then
    >&2 echo "Please install required package: ${requiredCommand}"
    exit 1
  fi
done

releasePath=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "${releasePath}"

branch=$(git rev-parse --abbrev-ref HEAD)
if [[ "${branch}" != "master" ]] && [[ ! "${branch}" =~ ^version/ ]]; then
  >&2 echo "Releases are only created from master or a version/* branch, current branch: ${branch}"
  exit 1
fi

if [[ -n "$(git status --porcelain)" ]]; then
  >&2 echo "There are uncommitted changes, please commit and push them first"
  exit 1
fi

echo "Fetching remote state"
git fetch --quiet --tags origin

if [[ "$(git rev-parse HEAD)" != "$(git rev-parse "origin/${branch}" 2>/dev/null)" ]]; then
  >&2 echo "Local ${branch} differs from origin/${branch}, please push or pull first"
  exit 1
fi

lastVersion=$(git tag -l --merged HEAD | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1 || true)
if [[ -n "${lastVersion}" ]] && [[ $(git rev-list -n 1 "${lastVersion}") == $(git rev-parse HEAD) ]]; then
  >&2 echo "Nothing to release, HEAD is already tagged as: ${lastVersion}"
  exit 1
fi

echo ""
echo "Branch: ${branch}"
echo "Last version: ${lastVersion:-none}, increase: ${bump}"
echo "Message: ${message:-$(git log -1 --format=%s)}"
if [[ -n "${lastVersion}" ]]; then
  echo "Commits to release:"
  git log --oneline "${lastVersion}..HEAD"
fi
echo ""

if [[ "${confirmed}" == 0 ]]; then
  read -r -p "Start the release workflow? [y/N] " answer < /dev/tty
  if [[ "${answer}" != "y" ]] && [[ "${answer}" != "Y" ]]; then
    echo "Release aborted"
    exit 1
  fi
fi

startTime=$(date -u +%Y-%m-%dT%H:%M:%SZ)
gh workflow run release.yml --ref "${branch}" -f bump="${bump}" -f message="${message}"
echo "Started release workflow for branch: ${branch}"

if [[ "${watch}" == 0 ]]; then
  echo "Follow it with: gh run watch"
  exit 0
fi

runId=
for _ in $(seq 1 30); do
  sleep 2
  runId=$(gh run list --workflow release.yml --branch "${branch}" --event workflow_dispatch --created ">=${startTime}" \
    --limit 1 --json databaseId --jq '.[0].databaseId // empty')
  if [[ -n "${runId}" ]]; then
    break
  fi
done

if [[ -z "${runId}" ]]; then
  >&2 echo "Could not find the workflow run, follow it with: gh run watch"
  exit 1
fi

if ! gh run watch "${runId}" --exit-status; then
  >&2 echo "Release workflow failed, see: gh run view ${runId} --log-failed"
  exit 1
fi

git pull --quiet --ff-only origin "${branch}"
git fetch --quiet --tags origin
echo "Successfully released: $(git describe --tags --exact-match 2>/dev/null || git log -1 --format='%h %s')" | \
  sed $'s,.*,\e[0;32m&\e[m,'
