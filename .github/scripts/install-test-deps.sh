#!/usr/bin/env bash
# Prepare an isolated Linux x86-64 runner. Never install into the user's Emacs.
set -euo pipefail
ghostel=$1
core=$2
ref=
sha=
cd "${RUNNER_TEMP:?}"
download() { curl -fsSL --retry 3 --proto '=https' "$1" -o "$2"; }
verify() {
  [[ "$1" =~ ^[0-9a-f]{64}$ ]]
  echo "$1  $2" | sha256sum -c -
}
source_tree() {
  mkdir "$1"
  download "https://codeload.github.com/$2/tar.gz/$3" "$1.tar.gz"
  tar -xzf "$1.tar.gz" --strip-components=1 -C "$1"
}
source_tree compat emacs-compat/compat 90880f81419577e1d3f68424d2a3adf31e6d663e
source_tree evil emacs-evil/evil 008a6cdb12f15e748979a7d1c2f26c34c84dedbf

asset=ghostel-module-x86_64-linux.so
api=https://api.github.com/repos/dakra/ghostel/releases
case "$ghostel" in
  v0.65.0)
    ref=9fd6310a71d1eb8a863767452e2fac30f76801fb
    sha=d592a06ffc52e8de75686d1ffca291c914746ab5eadfc5acba4b8f38f7af85b7 ;;
  v0.68.0)
    ref=5e84f96b8c157d407b4dde0e0d53cefd50af9675
    sha=702105178762519de6ff8dab178b9b131610dd9ee0d44626bd0197f121d96536 ;;
  latest)
    download "$api/latest" release.json
    ref=$(jq -er '.tag_name' release.json)
    [[ "$ref" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
    ghostel=$ref ;;
  melpa)
    # Test the published package, including MELPA's flat directory layout.
    download https://melpa.org/packages/archive-contents archive-contents
    version=$(sed -nE 's/^ *\(ghostel \. \[\(([0-9]+) ([0-9]+)\).*/\1.\2/p' archive-contents)
    [[ "$version" =~ ^[0-9]{8}\.[0-9]+$ ]]
    ghostel="MELPA $version"
    echo "Testing $ghostel"
    download "https://melpa.org/packages/ghostel-$version.tar" ghostel.tar
    tar -xf ghostel.tar "ghostel-$version"
    mv "ghostel-$version" ghostel
    # Ghostel's own installer selects a module by this version, not by date.
    module=$(sed -nE 's/^\(defconst ghostel--minimum-module-version "([0-9.]+)".*/\1/p' ghostel/ghostel-module-install.el)
    [[ "$module" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
    download "$api/tags/v$module" release.json ;;
  *) exit 1 ;;
esac
if [[ -n ${ref:-} ]]; then
  source_tree ghostel dakra/ghostel "$ref"
  module=${ghostel#v}
  lisp=ghostel/lisp
else
  lisp=ghostel
fi
if [[ -z ${sha:-} ]]; then
  sha=$(jq -er --arg asset "$asset" '.assets[] | select(.name == $asset) |
    .digest | sub("^sha256:"; "")' release.json)
fi
echo "Ghostel $ghostel / module $module"
download "https://github.com/dakra/ghostel/releases/download/v$module/$asset" ghostel/ghostel-module.so
verify "$sha" ghostel/ghostel-module.so
echo "$module" > ghostel/ghostel-module.version
echo "GHOSTEL_LISP=$RUNNER_TEMP/$lisp" >> "$GITHUB_ENV"

case "$core" in
  0.1.23) sha=c2779a183d8dae5183e08a3492b7fcb24e95d5da26386428365a884a9c02066d ;;
  latest)
    download https://releases.herdr.dev/core/latest.json core.json
    core=$(jq -er '.version' core.json)
    [[ "$core" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
    sha=$(jq -er '.targets["linux-x86_64"].sha256' core.json) ;;
  *) exit 1 ;;
esac
echo "Ghostel $ghostel / module $module / Core $core" | tee -a "$GITHUB_STEP_SUMMARY"
download "https://releases.herdr.dev/core/$core/herdr-core-linux-x86_64.tar.gz" hc.tar.gz
verify "$sha" hc.tar.gz
mkdir bin
tar -xzf hc.tar.gz -C bin herdr-core
ln -s herdr-core bin/hc
echo "$RUNNER_TEMP/bin" >> "$GITHUB_PATH"
