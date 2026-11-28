#!/bin/bash
set -euo pipefail

cd -- "$(dirname -- "$0")"

api_version=25
api_jar="build/extension-api-$api_version.jar"
extension="DeviceLauncherInsertionTest.bwextension"

mkdir -p build
staging_dir=$(mktemp -d "${TMPDIR:-/tmp}/bitwig-device-launcher.XXXXXX")
trap 'rm -rf -- "$staging_dir"' EXIT

if [[ ! -f "$api_jar" ]]; then
    curl --fail --silent --show-error --location \
        "https://maven.bitwig.com/com/bitwig/extension-api/$api_version/extension-api-$api_version.jar" \
        --output "$staging_dir/extension-api.jar"
    mv -- "$staging_dir/extension-api.jar" "$api_jar"
fi

jdk_bin=${JAVA_HOME:+$JAVA_HOME/bin/}
mkdir -p "$staging_dir/classes"
"${jdk_bin}javac" --release 21 -Xlint:all -Werror -classpath "$api_jar" \
    -d "$staging_dir/classes" src/main/java/dev/devicelauncher/*.java
"${jdk_bin}jar" --create --file "$staging_dir/$extension" \
    -C "$staging_dir/classes" . -C src/main/resources .
mv -- "$staging_dir/$extension" "build/$extension"
printf '%s\n' "$PWD/build/$extension"
