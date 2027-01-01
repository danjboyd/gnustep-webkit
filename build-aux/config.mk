# build-aux/config.mk - the one place the makefiles get their settings.
#
# Set GSWK_TOP (the checkout's top folder, relative or absolute) before
# including this.  If config.make is missing, build-aux/ensure-config.sh
# writes it first, once, with ./configure; a failing configure stops the
# build with its own message.

ifeq ($(wildcard $(GSWK_TOP)/config.make),)
  GSWK_CONFIGURE_STATUS := $(shell sh $(GSWK_TOP)/build-aux/ensure-config.sh >&2; echo $$?)
  ifneq ($(GSWK_CONFIGURE_STATUS),0)
    $(error configure failed (see above).  Fix that, or run ./configure with explicit options)
  endif
endif

include $(GSWK_TOP)/config.make

# A config.make from before the weak-reference mode is left as it is (it
# may hold options chosen on purpose); building stops until ./configure is
# run again.  clean and distclean still work.
ifeq ($(GS_WEBKIT_WEAK_MODE),)
  ifeq ($(filter clean distclean,$(MAKECMDGOALS)),)
    $(error $(GSWK_TOP)/config.make is from an older configure (no weak-reference mode): run ./configure again, with the options you used before)
  endif
endif

# Objects built in one weak-reference mode can't be mixed with the other.
# Each build folder records its mode; a different one needs a clean first.
ifeq ($(GSWK_NO_MODE_STAMP),)
ifneq ($(GNUSTEP_OBJ_DIR_NAME),)
  GSWK_MODE_STAMP := $(GNUSTEP_OBJ_DIR_NAME)/.gswk-weak-mode
  ifeq ($(filter clean distclean,$(MAKECMDGOALS)),)
    GSWK_BUILT_MODE := $(strip $(shell cat $(GSWK_MODE_STAMP) 2>/dev/null))
    ifneq ($(GSWK_BUILT_MODE),)
      ifneq ($(GSWK_BUILT_MODE),$(GS_WEBKIT_WEAK_MODE))
        $(error This folder was built with weak-reference mode $(GSWK_BUILT_MODE), but config.make now says $(GS_WEBKIT_WEAK_MODE): run make clean first)
      endif
    endif
    GSWK_STAMPED := $(shell mkdir -p $(GNUSTEP_OBJ_DIR_NAME) && echo $(GS_WEBKIT_WEAK_MODE) > $(GSWK_MODE_STAMP))
  endif
endif
endif
