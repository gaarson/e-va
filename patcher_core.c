#include <lua.h>
#include <lauxlib.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <signal.h>
#include <time.h>
#include <unistd.h>
#include <pthread.h>
#include <termios.h>
#include <fcntl.h>
#include <sys/ioctl.h>

#if LUA_VERSION_NUM < 502

#define lua_rawlen lua_objlen
#define luaL_newlib(L, l) (lua_newtable(L), luaL_register(L, NULL, l))
#endif

typedef struct {
    const char *str;
    size_t len;
} StringRef;

/* Pre-strip whitespace bounds and compare. Returns 1 if equal ignoring leading/trailing whitespace. */
static int fuzzy_streq(const char *s1, size_t len1, const char *s2, size_t len2) {
    /* Quick length heuristic: if one string is more than 2x the other, skip fuzzy comparison */
    if (len1 > 0 && len2 > 0) {
        if (len1 > len2 * 2 || len2 > len1 * 2) return 0;
    }
    /* Pre-strip leading whitespace */
    size_t s1_start = 0, s2_start = 0;
    while (s1_start < len1 && isspace((unsigned char)s1[s1_start])) s1_start++;
    while (s2_start < len2 && isspace((unsigned char)s2[s2_start])) s2_start++;
    /* Pre-strip trailing whitespace */
    size_t s1_end = len1, s2_end = len2;
    while (s1_end > s1_start && isspace((unsigned char)s1[s1_end - 1])) s1_end--;
    while (s2_end > s2_start && isspace((unsigned char)s2[s2_end - 1])) s2_end--;
    size_t s1_core = s1_end - s1_start;
    size_t s2_core = s2_end - s2_start;
    /* Both empty after stripping */
    if (s1_core == 0 && s2_core == 0) return 1;
    /* Different core lengths */
    if (s1_core != s2_core) return 0;
    /* Compare core content character-by-character */
    for (size_t k = 0; k < s1_core; k++) {
        if (s1[s1_start + k] != s2[s2_start + k]) return 0;
    }
    return 1;
}

static StringRef* extract_string_array(lua_State *L, int index, size_t *count) {
    *count = lua_rawlen(L, index);
    if (*count == 0) return NULL;

    StringRef *arr = (StringRef*)malloc(*count * sizeof(StringRef));
    if (!arr) return NULL;

    for (size_t i = 0; i < *count; i++) {
        lua_rawgeti(L, index, i + 1); /* Lua arrays are 1-indexed */
        arr[i].str = lua_tolstring(L, -1, &arr[i].len);
        lua_pop(L, 1);
    }
    return arr;
}

static int l_find_unique_fuzzy_block(lua_State *L) {
    luaL_checktype(L, 1, LUA_TTABLE);
    luaL_checktype(L, 2, LUA_TTABLE);

    size_t content_count = 0, search_count = 0;

    StringRef *content = extract_string_array(L, 1, &content_count);
    StringRef *search = extract_string_array(L, 2, &search_count);

    if (!content || !search || search_count == 0) {
        if (content) free(content);
        if (search) free(search);
        lua_pushnil(L);
        lua_pushnil(L);
        lua_pushstring(L, "Empty search block");
        return 3;
    }

    if (content_count < search_count) {
        if (content) free(content);
        free(search);
        lua_pushnil(L);
        lua_pushnil(L);
        lua_pushstring(L, "File shorter than search block");
        return 3;
    }

    size_t match_start = 0;
    int match_count = 0;
    size_t comparisons = 0;
    size_t max_comparisons = 1000000; // 1 million safety limit (reduced from 10M)
    for (size_t i = 0; i <= content_count - search_count; i++) {
        /* Early termination: if search block is larger than remaining content, stop */
        if (i + search_count > content_count) break;
        if (comparisons > max_comparisons) {
            free(content);
            free(search);
            lua_pushnil(L);
            lua_pushnil(L);
            lua_pushstring(L, "TIMEOUT: Search exceeded maximum comparisons");
            return 3;
        }
        int is_match = 1;
        for (size_t j = 0; j < search_count; j++) {
            comparisons++;
            if (!fuzzy_streq(content[i + j].str, content[i + j].len,
                             search[j].str, search[j].len)) {
                is_match = 0;
                break;
            }
        }
        if (is_match) {
            match_start = i;
            match_count++;
        }
    }

    free(content);
    free(search);

    if (match_count == 0) {
        lua_pushnil(L);
        lua_pushnil(L);
        lua_pushstring(L, "Block not found");
        return 3;
    } else if (match_count > 1) {
        lua_pushnil(L);
        lua_pushnil(L);
        lua_pushstring(L, "AMBIGUOUS MATCH: Found multiple occurrences of this block.");
        return 3;
    }

    lua_pushinteger(L, match_start + 1);
    lua_pushinteger(L, match_start + search_count);
    return 2;
}

/* --- POSIX SIGNAL HANDLING --- */
static volatile sig_atomic_t sigint_flag = 0;
static volatile sig_atomic_t last_sigint_ms = 0;

static void handle_sigint(int sig) {
    (void)sig;
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    sig_atomic_t now_ms = (sig_atomic_t)(now.tv_sec * 1000 + now.tv_nsec / 1000000);
    if (last_sigint_ms != 0) {
        long diff_ms = (long)(now_ms - last_sigint_ms);
        if (diff_ms < 500) {
            _exit(1);
        }
    }
    last_sigint_ms = now_ms;
    sigint_flag = 1;
}

static int l_setup_sigint(lua_State *L) {
    (void)L;
    struct sigaction sa;
    sa.sa_handler = handle_sigint;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0; 
    sigaction(SIGINT, &sa, NULL);
    return 0;
}

static int l_consume_sigint(lua_State *L) {
    lua_pushboolean(L, sigint_flag);
    sigint_flag = 0; 
    return 1;
}

/* --- ESC KEY MONITOR THREAD --- */
static volatile sig_atomic_t esc_flag = 0;
static pthread_t esc_thread_id;
static volatile int esc_monitor_active = 0;
static int esc_thread_created = 0;
static int esc_tty_fd = -1;
static struct termios original_termios;
static int termios_saved = 0;
/* Pipe-based wakeup: write end used by teardown to unblock select() in monitor thread */
static int wakeup_pipe[2] = {-1, -1};

/* --- CONFIGURABLE STREAM-TIME INTERRUPT TRIGGER ---
 * Default spec is "esc", which reproduces the historical behaviour exactly:
 * a single 0x1B byte fires the interrupt. Users may override it through
 * config.KEYBINDINGS.stream.trigger (e.g. "ctrl+c", "f12", "ctrl+d ctrl+d").
 * A multi-token spec is matched as an ordered byte sequence whose partial
 * state is discarded after esc_trigger_timeout_ms of silence, so arrow-key
 * escape sequences can never leave stale bytes that mis-fire later. */
#define ESC_TRIGGER_MAX_TOKENS 8
#define ESC_TRIGGER_TIMEOUT_MS_DEFAULT 400

static char esc_trigger_spec[64] = "esc";
static char esc_trigger_name[64] = "esc";
static unsigned char esc_trigger_bytes[ESC_TRIGGER_MAX_TOKENS] = { 0x1B };
static size_t esc_trigger_len = 1;
static volatile long esc_trigger_timeout_ms = ESC_TRIGGER_TIMEOUT_MS_DEFAULT;
static volatile sig_atomic_t esc_key_hit = 0;

static long mono_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (long)(now.tv_sec * 1000LL + now.tv_nsec / 1000000LL);
}

static void lower_tok(char *dst, size_t dst_sz, const char *src, size_t src_sz) {
    size_t i;
    if (dst_sz == 0) return;
    for (i = 0; i < src_sz && i + 1 < dst_sz; i++) {
        dst[i] = (char)tolower((unsigned char)src[i]);
    }
    dst[i] = '\0';
}

/* Map one symbolic token ("esc", "ctrl+c", "f12", "a", "5") to a raw byte.
 * Returns 0 when the token is not understood. */
static unsigned char token_to_byte(const char *tok, size_t len) {
    char low[16];
    lower_tok(low, sizeof(low), tok, len);
    if (strcmp(low, "esc") == 0 || strcmp(low, "escape") == 0) return 0x1B;
    if (strcmp(low, "enter") == 0 || strcmp(low, "return") == 0 || strcmp(low, "cr") == 0) return 0x0D;
    if (strcmp(low, "tab") == 0) return 0x09;
    if (strcmp(low, "space") == 0) return 0x20;
    if (strcmp(low, "bs") == 0 || strcmp(low, "backspace") == 0) return 0x7F;
    if (len == 6 && strncmp(low, "ctrl+.", 5) == 0) {
        char c = low[5];
        if (c >= 'a' && c <= 'z') return (unsigned char)(c - 'a' + 1);
        if (c == '[') return 0x1B;
        if (c == '\\') return 0x1C;
        if (c == ']') return 0x1D;
        if (c == '^') return 0x1E;
        if (c == '_') return 0x1F;
        return 0;
    }
    if (len == 1) {
        char c = low[0];
        if (c >= 'a' && c <= 'z') return (unsigned char)c;
        if (c >= '0' && c <= '9') return (unsigned char)c;
    }
    /* Function keys are emitted by terminals as ESC sequences; not supported
     * as a single-byte trigger, so they fall back to the default. */
    return 0;
}

/* Parse a spec string into esc_trigger_bytes/esc_trigger_len/esc_trigger_name.
 * On any error the previous (or default) spec is left untouched. */
static void parse_trigger_spec(const char *spec) {
    unsigned char bytes[ESC_TRIGGER_MAX_TOKENS];
    size_t count = 0;
    const char *p = spec;
    if (!spec) return;
    while (*p && count < ESC_TRIGGER_MAX_TOKENS) {
        const char *start;
        size_t len;
        unsigned char b;
        while (*p == ' ' || *p == '\t') p++;
        start = p;
        while (*p && *p != ' ' && *p != '\t') p++;
        len = (size_t)(p - start);
        if (len == 0) break;
        b = token_to_byte(start, len);
        if (b == 0) return; /* unknown token: reject whole spec */
        bytes[count++] = b;
    }
    if (count == 0) return;
    memcpy(esc_trigger_bytes, bytes, count);
    esc_trigger_len = count;
    strncpy(esc_trigger_name, spec, sizeof(esc_trigger_name) - 1);
    esc_trigger_name[sizeof(esc_trigger_name) - 1] = '\0';
    strncpy(esc_trigger_spec, spec, sizeof(esc_trigger_spec) - 1);
    esc_trigger_spec[sizeof(esc_trigger_spec) - 1] = '\0';
}

static void *esc_monitor_routine(void *arg) {
    (void)arg;
    size_t match_idx = 0;
    long match_last_ms = mono_ms();
    /* Open /dev/tty for direct terminal access, fallback to stdin */
    esc_tty_fd = open("/dev/tty", O_RDONLY);
    if (esc_tty_fd < 0) {
        esc_tty_fd = dup(STDIN_FILENO);
    }
    if (esc_tty_fd < 0 || !isatty(esc_tty_fd)) {
        /* Not a terminal, nothing to monitor */
        if (esc_tty_fd >= 0) close(esc_tty_fd);
        esc_tty_fd = -1;
        return NULL;
    }
    /* Save original termios settings and switch to raw mode */
    if (tcgetattr(esc_tty_fd, &original_termios) == 0) {
        termios_saved = 1;
        struct termios raw = original_termios;
        raw.c_lflag &= ~(ICANON | ECHO);
        raw.c_cc[VMIN] = 0;
        raw.c_cc[VTIME] = 0;
        tcsetattr(esc_tty_fd, TCSANOW, &raw);
    }
    /* Set non-blocking mode via fcntl */
    int flags = fcntl(esc_tty_fd, F_GETFL, 0);
    fcntl(esc_tty_fd, F_SETFL, flags | O_NONBLOCK);
    /* Monitor loop: poll with select() on both tty and wakeup pipe */
    while (esc_monitor_active) {
        fd_set rfds;
        struct timeval tv;
        FD_ZERO(&rfds);
        FD_SET(esc_tty_fd, &rfds);
        int max_fd = esc_tty_fd;
        if (wakeup_pipe[0] >= 0) {
            FD_SET(wakeup_pipe[0], &rfds);
            if (wakeup_pipe[0] > max_fd) max_fd = wakeup_pipe[0];
        }
        tv.tv_sec = 0;
        tv.tv_usec = 100000; // poll every 100ms
        int ret = select(max_fd + 1, &rfds, NULL, NULL, &tv);
        if (ret > 0) {
            /* Check if wakeup pipe signaled (teardown requested) */
            if (wakeup_pipe[0] >= 0 && FD_ISSET(wakeup_pipe[0], &rfds)) {
                /* Drain the wakeup byte */
                char dummy;
                (void)read(wakeup_pipe[0], &dummy, 1);
                break;
            }
            /* Check tty for the configured interrupt trigger */
            if (FD_ISSET(esc_tty_fd, &rfds)) {
                unsigned char buf[16];
                ssize_t n = read(esc_tty_fd, buf, sizeof(buf));
                for (ssize_t i = 0; i < n; i++) {
                    long t = mono_ms();
                    /* Stale partial match (e.g. an arrow-key ESC sequence that
                     * did not complete): drop it instead of letting it linger. */
                    if (match_idx > 0 && (t - match_last_ms) > esc_trigger_timeout_ms) {
                        match_idx = 0;
                    }
                    match_last_ms = t;
                    if (buf[i] == esc_trigger_bytes[match_idx]) {
                        match_idx++;
                        if (match_idx >= esc_trigger_len) {
                            esc_flag = 1;
                            esc_key_hit = 1;
                            goto done;
                        }
                    } else {
                        match_idx = 0;
                        if (buf[i] == esc_trigger_bytes[0]) match_idx = 1;
                    }
                }
            }
        }
    }
done:
    /* Restore original termios BEFORE closing the fd */
    if (termios_saved && esc_tty_fd >= 0) {
        tcsetattr(esc_tty_fd, TCSANOW, &original_termios);
    }
    if (esc_tty_fd >= 0) {
        close(esc_tty_fd);
        esc_tty_fd = -1;
    }
    return NULL;
}
static int l_setup_esc_monitor(lua_State *L) {
    /* Prevent double setup */
    if (esc_monitor_active) {
        lua_pushboolean(L, 0);
        return 1;
    }
    /* Create wakeup pipe for reliable thread teardown */
    if (pipe(wakeup_pipe) != 0) {
        lua_pushboolean(L, 0);
        return 1;
    }
    /* Set both ends non-blocking */
    int fl = fcntl(wakeup_pipe[0], F_GETFL, 0);
    fcntl(wakeup_pipe[0], F_SETFL, fl | O_NONBLOCK);
    fl = fcntl(wakeup_pipe[1], F_GETFL, 0);
    fcntl(wakeup_pipe[1], F_SETFL, fl | O_NONBLOCK);
    /* Start the ESC monitor thread */
    esc_flag = 0;
    esc_key_hit = 0;
    esc_monitor_active = 1;
    int rc = pthread_create(&esc_thread_id, NULL, esc_monitor_routine, NULL);
    if (rc != 0) {
        esc_monitor_active = 0;
        close(wakeup_pipe[0]);
        close(wakeup_pipe[1]);
        wakeup_pipe[0] = -1;
        wakeup_pipe[1] = -1;
        lua_pushboolean(L, 0);
        return 1;
    }
    esc_thread_created = 1;
    lua_pushboolean(L, 1);
    return 1;
}
static int l_consume_esc(lua_State *L) {
    lua_pushboolean(L, esc_flag);
    esc_flag = 0;
    return 1;
}
/* Override the stream-time interrupt trigger. Only accepted while the monitor
 * is inactive, otherwise the running thread would see a half-updated spec.
 * Optional second argument: partial-match timeout window in milliseconds. */
static int l_set_esc_trigger(lua_State *L) {
    const char *spec = luaL_optstring(L, 1, NULL);
    long timeout = (long)luaL_optinteger(L, 2, esc_trigger_timeout_ms);
    if (esc_monitor_active) {
        lua_pushboolean(L, 0);
        return 1;
    }
    if (spec) parse_trigger_spec(spec);
    if (timeout > 0) esc_trigger_timeout_ms = timeout;
    lua_pushboolean(L, 1);
    return 1;
}
/* Like consume_esc but returns the NAME of the trigger that fired (or nil). */
static int l_consume_key(lua_State *L) {
    int hit = esc_key_hit;
    esc_key_hit = 0;
    esc_flag = 0;
    if (hit) {
        lua_pushstring(L, esc_trigger_name);
    } else {
        lua_pushnil(L);
    }
    return 1;
}
static int l_teardown_esc_monitor(lua_State *L) {
    (void)L;
    esc_monitor_active = 0;
    if (!esc_thread_created) {
        return 0;
    }
    /* Write a byte to the wakeup pipe to unblock select() in the monitor thread */
    if (wakeup_pipe[1] >= 0) {
        char c = 1;
        (void)write(wakeup_pipe[1], &c, 1);
    }
    /* Wait for thread to finish */
    pthread_join(esc_thread_id, NULL);
    esc_thread_created = 0;
    /* Clean up pipe fds */
    if (wakeup_pipe[0] >= 0) { close(wakeup_pipe[0]); wakeup_pipe[0] = -1; }
    if (wakeup_pipe[1] >= 0) { close(wakeup_pipe[1]); wakeup_pipe[1] = -1; }
    return 0;
}

static const struct luaL_Reg patcher_core_funcs[] = {
    {"find_unique_fuzzy_block", l_find_unique_fuzzy_block},
    {"setup_sigint", l_setup_sigint},
    {"consume_sigint", l_consume_sigint},
    {"setup_esc_monitor", l_setup_esc_monitor},
    {"consume_esc", l_consume_esc},
    {"set_esc_trigger", l_set_esc_trigger},
    {"consume_key", l_consume_key},
    {"teardown_esc_monitor", l_teardown_esc_monitor},
    {NULL, NULL}
};

int luaopen_patcher_core(lua_State *L) {
    luaL_newlib(L, patcher_core_funcs);
    return 1;
}