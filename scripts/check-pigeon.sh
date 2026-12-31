#!/usr/bin/env bash
set -euo pipefail
(cd quick_blue && dart run pigeon --input pigeons/messages.dart)
(cd quick_blue_darwin && dart run pigeon --input pigeons/messages.dart)
(cd quick_blue_windows && dart run pigeon --input pigeons/messages.dart)

git diff --exit-code -- \
  quick_blue/lib/src/messages.g.dart \
  quick_blue/android/src/main/kotlin/com/example/quick_blue/Messages.g.kt \
  quick_blue_darwin/lib/src/messages.g.dart \
  quick_blue_darwin/darwin/quick_blue_darwin/Sources/quick_blue_darwin/Messages.g.swift \
  quick_blue_windows/lib/src/messages.g.dart \
  quick_blue_windows/windows/messages.g.cpp \
  quick_blue_windows/windows/messages.g.h
