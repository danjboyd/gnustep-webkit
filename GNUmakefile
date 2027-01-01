#
# Top-level GNUmakefile for gnustep-webkit
#
# This package builds the GNUstep WebKit framework: an Objective-C
# implementation of Apple's WebKit API (WKWebView and friends) on top
# of the WPE WebKit engine.  It is intended for eventual inclusion in
# the GNUstep project as an officially maintained framework.
#

ifeq ($(GNUSTEP_MAKEFILES),)
  GNUSTEP_MAKEFILES := $(shell gnustep-config --variable=GNUSTEP_MAKEFILES 2>/dev/null)
endif

ifeq ($(GNUSTEP_MAKEFILES),)
  $(error You need to set GNUSTEP_MAKEFILES before compiling!)
endif

include $(GNUSTEP_MAKEFILES)/common.make

# Write config.make once, before Source, Demo and the tests are entered.
GSWK_TOP := .
# Nothing is compiled here, so no mode stamp.
GSWK_NO_MODE_STAMP := yes
include $(GSWK_TOP)/build-aux/config.mk

PACKAGE_NAME = gnustep-webkit

SUBPROJECTS = \
	Source \
	Demo

include $(GNUSTEP_MAKEFILES)/aggregate.make
