# x-workbuddy -- run several WorkBuddy accounts side by side in a browser.
#
# Common targets:
#   make build     build the container image
#   make start     start the default account
#   make list      show every account and its port
#   make stop      stop the default account
#   make check     syntax-check the shell scripts

IMAGE      ?= x-workbuddy:latest
ACCOUNT    ?= acct2
SHELL_BIN  ?= bash
SCRIPTS    := scripts/wbstart.sh scripts/workbuddy-web.sh

.PHONY: help build start stop list clip check logs shell clean

help:
	@sed -n '2,9p' Makefile | sed 's/^# \{0,1\}//'

build:
	docker build -t $(IMAGE) .

start:
	XWB_IMAGE=$(IMAGE) ./scripts/workbuddy-web.sh $(ACCOUNT)

stop:
	XWB_IMAGE=$(IMAGE) ./scripts/workbuddy-web.sh $(ACCOUNT) --stop

list:
	./scripts/workbuddy-web.sh --list

clip:
	./scripts/workbuddy-web.sh $(ACCOUNT) --clip

logs:
	docker logs -f xwb-$(ACCOUNT)

# Interactive shell inside a running container, useful when the browser shows
# a blank page and you need to see what the display actually contains.
shell:
	docker exec -it xwb-$(ACCOUNT) bash

check:
	@for f in $(SCRIPTS); do \
		printf '%-32s' "$$f"; \
		$(SHELL_BIN) -n "$$f" && echo ok; \
	done

# Removes the image only. Account data lives under ~/.x-workbuddy and is
# deliberately left alone.
clean:
	-docker rmi $(IMAGE)
