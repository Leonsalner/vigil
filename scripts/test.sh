#!/usr/bin/env bash
set -euo pipefail

swift test -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks
