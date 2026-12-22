#!/bin/sh
# Liquid's engine at the version this app was made for, with the changes in patches/engine.patch.
set -e
cd "$(dirname "$0")/.."
rm -rf engine && git init -q engine && cd engine
git fetch -q --depth 1 https://github.com/Liquid4All/lfm3-metal 18ba8fc8eec73050854254702af37084de235d28
git checkout -q FETCH_HEAD
git apply ../patches/engine.patch
echo "engine ready"
