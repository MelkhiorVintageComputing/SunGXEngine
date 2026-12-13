# SPDX-License-Identifier: CERN-OHL-S-2.0
# Source this: . scripts/env.sh
# Host is shared: stay within 4 cores / 16 GiB.
export MAKEFLAGS="-j4"
# A Python with LiteX, migen and LiteDRAM, for make litex-probe (RD5480's).
if [ -z "${LITEX_PYTHON:-}" ] && [ -x "$HOME/RD5480Blitter/work/litex/venv/bin/python3" ]; then
    export LITEX_PYTHON="$HOME/RD5480Blitter/work/litex/venv/bin/python3"
fi
