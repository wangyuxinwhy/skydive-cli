SWIFTC ?= swiftc
PREFIX ?= $(HOME)/.local
BINDIR ?= $(PREFIX)/bin
SOURCES := Errors.swift Models.swift UI.swift TaskStore.swift Launcher.swift Reply.swift Coordinator.swift main.swift
FLAGS := -warnings-as-errors -lsqlite3

.PHONY: all build test install uninstall clean

all: build

build: skydive

skydive: $(SOURCES)
	$(SWIFTC) $(FLAGS) $(SOURCES) -o skydive

test: $(SOURCES) Tests.swift
	$(SWIFTC) $(FLAGS) -D TESTS $(SOURCES) Tests.swift -o .skydive-tests
	./.skydive-tests
	rm -f .skydive-tests

install: build
	mkdir -p "$(BINDIR)"
	ln -sf "$(CURDIR)/skydive" "$(BINDIR)/skydive"

uninstall:
	rm -f "$(BINDIR)/skydive"

clean:
	rm -f skydive .skydive-tests
