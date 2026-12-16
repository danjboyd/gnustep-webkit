# Environment for building against a gnustep-cli toolchain installed at
# $GNUSTEP_ROOT (CI's "Install GNUstep" step).  Source it from bash.
G="${GNUSTEP_ROOT:?GNUSTEP_ROOT is not set}"
export PATH="$G/bin:$G/Tools:$G/System/Tools:$PATH"
# This toolchain needs its config file named, or apps can't find
# gnustep-back at run time.
export GNUSTEP_CONFIG_FILE="$G/etc/GNUstep/GNUstep.conf"
set +u
. "$G/System/Library/Makefiles/GNUstep.sh"
export CC="${CC:-clang}" CXX="${CXX:-clang++}" OBJC="${OBJC:-clang}"
