.PHONY: check test shellcheck install

check:
	bash -n incyTun2proxy
	bash -n tests/run.sh
	for f in lib/*.sh; do bash -n "$$f" || exit $$?; done

test: check
	bash tests/run.sh

shellcheck:
	shellcheck -x incyTun2proxy lib/*.sh tests/run.sh

install:
	sudo ./incyTun2proxy install
