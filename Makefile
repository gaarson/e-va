CC = gcc
CFLAGS = -O3 -Wall -Wextra -fPIC -I/usr/include/lua5.4
LDFLAGS = -shared -lpthread

all: patcher_core.so ipc_mcp.so

patcher_core.so: patcher_core.c
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $<

ipc_mcp.so: ipc_mcp.c
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $<
# AUDIT A6: staleness gate. A .so older than its .c source means the shipped binary
# no longer matches the logic in the tree, and nothing in the runtime would report it.
# Exits non-zero when a binary is missing or stale so CI can fail loudly.
check:
	@stale=0; for pair in "patcher_core.so patcher_core.c" "ipc_mcp.so ipc_mcp.c"; do set -- $$pair; if [ ! -f "$$1" ]; then echo "[STALE] $$1 missing - run: make"; stale=1; elif [ "$$2" -nt "$$1" ]; then echo "[STALE] $$1 older than $$2 - run: make"; stale=1; fi; done; exit $$stale
clean:
	rm -f patcher_core.so ipc_mcp.so
