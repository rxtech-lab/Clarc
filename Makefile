# GUI-launched hooks can have a PATH that omits Homebrew.
SWIFTLINT ?= $(or $(shell command -v swiftlint),$(firstword $(wildcard /opt/homebrew/bin/swiftlint /usr/local/bin/swiftlint)),swiftlint)

.PHONY: lint lint-ci

lint:
	$(SWIFTLINT) lint --config .swiftlint.yml --quiet --no-cache

lint-ci:
	$(SWIFTLINT) lint --config .swiftlint.yml --reporter github-actions-logging --quiet --no-cache
