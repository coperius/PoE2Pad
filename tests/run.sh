#!/bin/sh
set -eu
cd "$(dirname "$0")"
mkdir -p ../build/tests
"${CC:-cc}" -I../native -std=c11 -Wall -Wextra -Werror -O2 input_switch_test.c -o ../build/tests/input_switch_test
../build/tests/input_switch_test
