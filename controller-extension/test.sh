#!/bin/bash
set -euo pipefail

cd -- "$(dirname -- "$0")"
bash build.sh

if [[ -n "${JAVA_HOME:-}" ]]; then
    export PATH="$JAVA_HOME/bin:$PATH"
fi
staging_dir=$(mktemp -d /tmp/bitwig-insertion-test.XXXXXX)
trap 'rm -rf -- "$staging_dir"' EXIT
cp build/DeviceLauncherInsertionTest.bwextension "$staging_dir/extension.jar"
classpath="build/extension-api-25.jar:$staging_dir/extension.jar"
javac --release 21 -Xlint:all -Werror -cp "$classpath" -d "$staging_dir" \
    src/test/java/dev/devicelauncher/*.java
java -cp "$classpath:$staging_dir" dev.devicelauncher.VerifiedInsertionTest
